#!/usr/bin/env python3
"""Compare Rust regex semantics and arbitrary subject bytes with ripgrep 16.

Reuse the existing process, environment, JSON schema and counter validators.
No Python regex engine decides the expected matches or pattern validity.
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import math
from pathlib import Path
import random
import sys
import tempfile

from differential import (Case, case_environment, describe_result, emit, executable,
                          file_sha256, finish_metadata, isolated_environment,
                          output_comparison, run, utc_now, write)
from parallel_differential import validation_description


RG16 = "/home/passchaos/Work/ripgrep/target/release/rg"
REPOSITORY = Path(__file__).resolve().parent.parent
COMMON_ARGS = ["--color=never", "--no-heading", "--threads=1", "--sort=path"]
BYTE_ARGS = ("-a", "-E", "none")
PREFIX_ARGS = ("-o", "-n", "-b", "--column")


def deterministic_cases(root: Path) -> list[Case]:
    subjects = {
        "ascii": b"head\nfoo foofoo _foo foo_ -foo foo-\nFOO foo bar ab a abc\n-2 2-\n\nlast foo",
        "unicode": ("head\nfoo éfoo fooé 猫foo foo猫 αfoo fooα\n"
                    "\u0301foo foo\u0301 \u203ffoo foo\u203f \u200cfoo foo\u200d\n"
                    "\ue000foo foo\ue000 \U000f0000foo foo\U000f0000\n"
                    "猫 é α 😀 \ue000 \U000f0000\nélan ÉLAN İ ı ſ K\n\nfoo").encode(),
        "invalid": (b"head\n\xfffoo foo\xff \x80foo foo\x80\n"
                    b"\xc0\xaf foo \xed\xa0\x80foo foo\xf4\x90\x80\x80\n"
                    b"\xc3\xa9foo foo\xc3\xa9 \xe7\x8c\xabfoo foo\xe7\x8c\xab\n"
                    b"\xee\x80\x80foo foo\xee\x80\x80 \xf3\xb0\x80\x80foo\n"
                    b"\xc3foo foo\xe1\x80 \xf0\x9ffoo foo\xf0\x9f\x98\x80\n\xff"),
        "all-bytes": bytes(range(256)) + b"\nfoo\x80foo\xff\n" + bytes(range(255, -1, -1)),
        "empty": b"",
        "newline": b"\n",
        "eof": "foo\néfoo\n\ue000foo\nfoo".encode() + b"\x80",
        "crlf": b"head\r\nfoo\r\nfoo foo\r\n\r\nbar\r\nfoo\r",
        "nul": "head\0foo\0éfoo\0foo\ue000\0foo\0\0last foo".encode(),
        "multiline": "head\nfoo\nbar\n\ue000foo\nbar\ntail\nfoo\nbar".encode(),
        "captures": "foo-12 bar-7 ab a abc\né-2 猫-34\nfoo-9 bar\nfoo bar\n".encode(),
    }
    for name, data in subjects.items():
        write(root, f"subjects/{name}.dat", data)
    cases = []

    def add(name: str, patterns: tuple[str, ...], subject: str, flags: tuple[str, ...] = (),
            *, valid: bool = True, stdin: bool = False, category: str = "deterministic") -> None:
        arguments = [*BYTE_ARGS, *flags]
        for pattern in patterns:
            arguments.extend(("-e", pattern))
        arguments.append("-" if stdin else f"subjects/{subject}.dat")
        mode = "json" if "--json" in flags else "stats" if "--stats" in flags else "bytes"
        cases.append(Case(name, tuple(arguments), category,
                          input=subjects[subject] if stdin else None,
                          comparison=mode, note="valid Rust regex" if valid else "invalid Rust regex"))

    # A byte atom can begin inside a valid scalar. The outer -w still uses
    # Unicode half boundaries; a scoped -u does not change that CLI option.
    scoped = (
        ("literal", r"(?-u:foo)"),
        ("ascii-word", r"(?-u:\w+)"),
        ("ascii-boundary", r"(?-u:\bfoo\b)"),
        ("unicode-boundary", r"\b(?-u:foo)\b"),
        ("invalid-byte", r"(?-u:\xFF)"),
        ("continuation", r"(?-u:[\x80-\xBF])"),
        ("continuation-repeat", r"(?-u:\x80+)"),
        ("latin-tail", r"(?-u:\xA9)"),
        ("dot", r"(?-u:.)"),
        ("negated", r"(?-u:[^a-z])"),
        ("restored-unicode", r"(?-u:(?u:\w+))"),
        ("mixed", r"(?-u:[\x80-\xFF])(?u:\w*)"),
        ("alternation", r"(?-u:foo|\xFF|[\x80-\xBF])"),
        ("empty", r"(?-u:)"),
        ("optional", r"(?-u:(foo)?)"),
        ("natural-pua", r"(?u:[\x{E000}\x{F0000}])(?-u:foo)?"),
    )
    for label, pattern in scoped:
        for subject in ("ascii", "unicode", "invalid", "all-bytes"):
            for mode, flags in (("only", PREFIX_ARGS), ("word", ("-w", *PREFIX_ARGS)),
                                ("word-json", ("-w", "--json")),
                                ("word-count", ("-w", "--count-matches"))):
                add(f"scope-{label}-{subject}-{mode}", (pattern,), subject, flags)

    for label, pattern in (("unicode", r"\w+"), ("ascii", r"(?-u:\w+)"),
                           ("pua", r"\p{Co}"), ("greek", r"[\p{L}&&\p{Greek}]"),
                           ("class-difference", r"[\w--[a-z]]+"), ("nonword", r"\W+"),
                           ("insensitive", r"(?i:élan|i|s|k)")):
        add(f"unicode-{label}", (pattern,), "unicode", PREFIX_ARGS)
        add(f"unicode-{label}-no-unicode", (f"(?u:{pattern})",), "unicode",
            ("--no-unicode", "-w", *PREFIX_ARGS))

    for subject in ("empty", "newline", "eof", "invalid"):
        for label, pattern in (("empty", ""), ("byte-empty", r"(?-u:)"),
                               ("eof", r"\z"), ("anchors", r"\A|\z"),
                               ("nullable", r"(?-u:foo)?"), ("after-match", r"foo|$")):
            add(f"empty-{label}-{subject}", (pattern,), subject, PREFIX_ARGS)
            add(f"empty-{label}-{subject}-word", (pattern,), subject, ("-w", "--json"))
            add(f"empty-{label}-{subject}-count", (pattern,), subject, ("--count-matches",))

    ordered = (
        ("short-first", ("a", "ab"), "$0:$1:$2"),
        ("long-first", ("ab", "a"), "$0:$1:$2"),
        ("empty-first", ("", "foo"), "[$0]"),
        ("empty-last", ("foo", ""), "[$0]"),
        ("captures", (r"(foo)-([0-9]+)", r"(bar)-([0-9]+)"), "$0/$1/$2/$3/$4"),
        ("named", (r"(?P<left>foo)-(?P<num>[0-9]+)", r"(?P<right>bar)"),
         "${left}/${num}/${right}/$0"),
        ("optional", (r"(foo)?(bar)", r"(ab)(c)?"), "$0/$1/$2/$3/$4"),
        ("mixed-byte", (r"(?-u:(\x80|foo))", r"(?u:(é|\x{F0000}))"), "$0/$1/$2"),
    )
    for label, patterns, replacement in ordered:
        subject = "invalid" if label == "mixed-byte" else "captures"
        for mode, flags in (("only", PREFIX_ARGS), ("word", ("-w", *PREFIX_ARGS)),
                            ("replace", ("-r", replacement)),
                            ("replace-only", (*PREFIX_ARGS, "-r", replacement)),
                            ("replace-json", ("--json", "-r", replacement)),
                            ("count-lines", ("-c",)), ("count-matches", ("--count-matches",)),
                            ("stats", ("--stats",)), ("context", ("-C", "1", "-n"))):
            add(f"ordered-{label}-{mode}", patterns, subject, flags)

    for subject, terminator in (("ascii", ()), ("crlf", ("--crlf",)),
                                ("nul", ("--null-data",))):
        for label, pattern in (("foo", r"(?-u:foo)"), ("empty", r"(?-u:)"),
                               ("any", r"(?-u:.*)"), ("anchored", r"(?m:^foo$)"),
                               ("rust-crlf-flag", r"(?Rm:^foo$)")):
            for mode, flags in (("line", ("-x", *PREFIX_ARGS)),
                                ("line-word", ("-x", "-w", "--json")),
                                ("word", ("-w", *PREFIX_ARGS)),
                                ("word-count", ("-w", "--count-matches")),
                                ("context", ("-C", "1", "-n", "-b", "--column")),
                                ("count", ("--count-matches",))):
                add(f"terminator-{subject}-{label}-{mode}", (pattern,), subject, (*terminator, *flags))
    for label, pattern in (("newline", r"(?-u:(foo)\n(bar))"),
                           ("dotall", r"(?s-u:foo.bar)"),
                           ("anchors", r"\A(?s-u:.*)\z"),
                           ("nullable", r"(?-u:foo\nbar)?")):
        for mode, flags in (("only", PREFIX_ARGS), ("word", ("-w", *PREFIX_ARGS)),
                            ("json", ("--json", "-C", "1")),
                            ("count", ("--count-matches",)),
                            ("replace", (*PREFIX_ARGS, "-r", "<$0>/$1/$2\nTAIL"))):
            add(f"multiline-{label}-{mode}", (pattern,), "multiline", ("-U", *flags))
    add("stdin-byte-word-json", (r"(?-u:foo|[\x80-\xFF])",), "invalid", ("-w", "--json"), stdin=True)
    add("stdin-byte-word-stats", (r"(?-u:foo|[\x80-\xFF])",), "invalid", ("-w", "--stats"), stdin=True)

    # PCRE extensions are negative Rust cases, including in mixed byte scopes.
    invalid = (
        ("unclosed-group", "("), ("unclosed-class", "[a"), ("descending-class", "[z-a]"),
        ("descending-repeat", "a{3,2}"), ("unknown-escape", r"\q"),
        ("short-hex", r"\xG0"), ("surrogate", r"\x{D800}"),
        ("too-large-scalar", r"\x{110000}"), ("unknown-flag", "(?y:a)"),
        ("unknown-property", r"\p{NotAUnicodeProperty}"),
        ("byte-unicode-property", r"(?-u:\p{L})"),
        ("duplicate-name", r"(?P<x>a)(?P<x>b)"),
        ("lookahead", r"(?=foo)foo"), ("lookbehind", r"(?<=a)foo"),
        ("backreference", r"(foo)\1"), ("atomic", r"(?>foo)"),
        ("branch-reset", r"(?|(a)|(b))"), ("conditional", r"(a)?(?(1)b|c)"),
        ("recursion", r"(?0)"), ("reset-start", r"foo\Kbar"),
        ("quoted", r"\Qfoo\E"), ("comment-group", r"(?#comment)foo"),
        ("scoped-lookahead", r"(?-u:(?=foo)foo)"),
    )
    for label, pattern in invalid:
        for mode, flags in (("plain", ()), ("word", ("-w",)), ("json", ("--json",))):
            add(f"invalid-{label}-{mode}", (pattern,), "ascii", flags, valid=False, category="invalid")
    add("invalid-duplicate-name-across-patterns", (r"(?P<x>foo)", r"(?P<x>bar)"),
        "captures", ("-r", "$x"), valid=False, category="invalid")
    return cases


def expression(rng: random.Random, depth: int, unicode: bool = True) -> str:
    """A small valid Rust grammar; Unicode properties stay in Unicode scopes."""
    atoms = ["a", "foo", "ab", "-2", "_", ".", r"\w", r"\W", r"\d", r"\s",
             "[a-z]", "[A-Z0-9_]", "[^a-z]", "[[:alpha:]]", r"\x61"]
    atoms += (["é", "猫", r"\p{L}", r"\p{M}", r"\p{Co}", r"\x{F0000}", "[éα猫]"]
              if unicode else [r"\xFF", r"[\x80-\xBF]", r"[\x00-\xFF]"])
    if depth == 0 or rng.randrange(5) == 0:
        return rng.choice(atoms)
    choice = rng.randrange(7)
    if choice == 0:
        return expression(rng, depth - 1, unicode) + expression(rng, depth - 1, unicode)
    if choice == 1:
        return f"(?:{expression(rng, depth - 1, unicode)}|{expression(rng, depth - 1, unicode)})"
    if choice == 2:
        quantifier = rng.choice(("?", "*", "+", "{0,2}", "{1,3}", "??", "*?", "+?"))
        return f"(?:{expression(rng, depth - 1, unicode)}){quantifier}"
    if choice == 3:
        return f"({expression(rng, depth - 1, unicode)})"
    if choice == 4:
        flag, active = rng.choice((("-u", False), ("u", True), ("i-u", False),
                                   ("u-i", True), ("i", unicode), ("s", unicode), ("m", unicode)))
        return f"(?{flag}:{expression(rng, depth - 1, active)})"
    if choice == 5:
        return rng.choice(("^", r"\A", r"\b")) + expression(rng, depth - 1, unicode)
    return expression(rng, depth - 1, unicode) + rng.choice(("$", r"\z", r"\b"))


def arbitrary_subject(rng: random.Random, index: int) -> bytes:
    fragments = [b"foo", b"ab", b"a", b"-2", b"_", b" ", b"\n", b"\r\n", b"\0",
                 "é猫α\u0301\u203f\u200c😀\ue000\U000f0000".encode(),
                 b"\xff", b"\x80", b"\xc0\xaf", b"\xed\xa0\x80", b"\xf0\x9f"]
    kind = index % 6
    if kind == 0:
        return bytes(rng.randrange(256) for _ in range(rng.randrange(385)))
    if kind == 1:
        return b"".join(rng.choice(fragments) for _ in range(rng.randrange(1, 45)))
    if kind == 2:
        scalar = rng.choice(("é", "猫", "\ue000", "\U000f0000", "😀")).encode()
        return b"\xff" + scalar + b"foo " + b"foo" + scalar + b"\x80\nfoo\xff"
    if kind == 3:
        offset = rng.randrange(256)
        return bytes((offset + item) % 256 for item in range(256)) + b"\nfoo ab -2\n"
    if kind == 4:
        return rng.choice((b"", b"\n", b"\r\n", b"\0", b"foo", b"foo\x80", "éfoo".encode()))
    separator = rng.choice((b"\n", b"\r\n", b"\0"))
    return separator.join(rng.choice(fragments) for _ in range(rng.randrange(1, 30)))


def randomized_cases(root: Path, seed: int, count: int) -> list[Case]:
    rng = random.Random(seed)
    cases = []
    modes = (("only", PREFIX_ARGS), ("word", ("-w", *PREFIX_ARGS)), ("json", ("--json",)),
             ("word-json", ("-w", "--json")), ("line", ("-x", *PREFIX_ARGS)),
             ("count", ("--count-matches",)), ("context", ("-C", "1", "-n")),
             ("replace", (*PREFIX_ARGS, "-r", "[$0][$1][$2][$3]")),
             ("replace-json", ("--json", "-r", "[$0][$1][$2][$3]")),
             ("stats", ("--stats",)))
    for index in range(count):
        patterns = [expression(rng, 3) for _ in range(1 + (rng.randrange(4) == 0))]
        # Include a local byte scope in every third case and stress its outer -w.
        if index % 3 == 0:
            patterns[0] = f"(?-u:{expression(rng, 2, False)})"
        mode, flags = modes[index % len(modes)]
        arguments = [*BYTE_ARGS, *flags]
        if index % 3 == 0 and "-w" not in arguments:
            arguments.append("-w")
        if index % 7 == 0:
            arguments.append("-U")
        if index % 11 == 0:
            arguments.append("--null-data")
        elif index % 5 == 0:
            arguments.append("--crlf")
        for pattern in patterns:
            arguments.extend(("-e", pattern))
        data = arbitrary_subject(rng, index)
        path = f"random/{index:05d}.dat"
        write(root, path, data)
        stdin = index % 13 == 0
        arguments.append("-" if stdin else path)
        comparison = "json" if "--json" in flags else "stats" if "--stats" in flags else "bytes"
        cases.append(Case(f"random-{index:05d}-{mode}", tuple(arguments), "randomized",
                          input=data if stdin else None, comparison=comparison, note="valid Rust regex"))
    return cases


def source_snapshot(roots: dict[str, Path]) -> dict[str, dict]:
    snapshots = {}
    for name, root in roots.items():
        if not root.is_dir():
            raise ValueError(f"source root does not exist: {root}")
        files = {path for directory in ("src", "crates") for path in (root / directory).rglob("*")
                 if path.is_file() and path.suffix in (".zig", ".rs", ".toml")}
        files.update(path for path in (root / "build.zig", root / "build.zig.zon", root / "Cargo.toml",
                                       root / "Cargo.lock", root / "build.rs") if path.is_file())
        if name == "zgrep":
            files.update(root / "tools" / filename for filename in
                         ("differential.py", "parallel_differential.py", "regex_differential.py"))
        if not files:
            raise ValueError(f"source root has no source files: {root}")
        manifest = {str(path.relative_to(root)): file_sha256(str(path)) for path in sorted(files)}
        digest = hashlib.sha256()
        for path, checksum in manifest.items():
            digest.update(path.encode("utf-8") + b"\0" + checksum.encode("ascii") + b"\n")
        snapshots[name] = {"root": str(root), "files": len(manifest), "sha256": digest.hexdigest(),
                           "manifest": manifest}
    return snapshots


def source_description(snapshot: dict) -> dict:
    return {name: {key: value for key, value in item.items() if key != "manifest"}
            for name, item in snapshot.items()}


def input_description(root: Path, case: Case, detailed: bool) -> dict:
    data = case.input if case.input is not None else (root / case.args[-1]).read_bytes()
    value = {"kind": "stdin" if case.input is not None else "file", "path": case.args[-1],
             "bytes": len(data), "sha256": hashlib.sha256(data).hexdigest()}
    if detailed:
        value.update(base64=base64.b64encode(data).decode("ascii"), hex=data.hex())
    return value


def result_description(result: dict, detailed: bool) -> dict:
    value = describe_result(result, detailed)
    if detailed:
        value["stderr_base64"] = base64.b64encode(result["stderr"]).decode("ascii")
    return value


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--zgrep", default="zig-out/bin/zgrep")
    parser.add_argument("--rg", default=RG16, help="Rust-engine ripgrep 16 oracle")
    parser.add_argument("--self-test", action="store_true", help="invoke --rg independently on both sides")
    parser.add_argument("--random-cases", type=int, default=300)
    parser.add_argument("--seed", type=int, default=20261215)
    parser.add_argument("--timeout", type=float, default=15.0, help="seconds per process")
    parser.add_argument("--case", action="append", default=[], help="case-name substring; repeatable, OR matching")
    parser.add_argument("--zgrep-source-root", default=str(REPOSITORY))
    parser.add_argument("--rg-source-root", default="/home/passchaos/Work/ripgrep")
    parser.add_argument("--output", help="also save the JSON report at this path")
    args = parser.parse_args()
    if args.random_cases < 0 or not math.isfinite(args.timeout) or args.timeout <= 0:
        parser.error("--random-cases must be nonnegative and --timeout must be positive")
    report = {"schema_version": 1, "suite_version": 1, "kind": "zgrep-regex-differential",
              "started_at_utc": utc_now(), "seed": args.seed, "self_test": args.self_test,
              "common_args": COMMON_ARGS, "cases": [],
              "methodology": {"reference": "ripgrep 16 Rust engine; no PCRE or Python matching oracle",
                              "comparison": "exact exit status and stdout bytes; JSON/stats remove only durations",
                              "invalid": "reference must reject invalid Rust patterns with exit status 2",
                              "configuration": "isolated HOME/XDG/Git; RIPGREP_CONFIG_PATH/RIPGREP_THREADS removed",
                              "failure_bytes": "input base64/hex and stdout/stderr base64 are lossless",
                              "source_integrity": "unchanged source manifests; no binary-build provenance claim"}}
    status, before, source_roots = 0, None, None
    try:
        rg = executable(args.rg)
        zgrep = rg if args.self_test else executable(args.zgrep)
        report["executables"] = {"zgrep": {"path": zgrep}, "rg": {"path": rg}}
        for binary in report["executables"].values():
            binary["sha256_start"] = file_sha256(binary["path"])
        zgrep_source = Path(args.zgrep_source_root).expanduser().resolve()
        source_roots = {"zgrep": zgrep_source, "regexz": zgrep_source.parent / "regexz",
                        "icuz": zgrep_source.parent / "icuz",
                        "ripgrep": Path(args.rg_source_root).expanduser().resolve()}
        before = source_snapshot(source_roots)
        report["sources_start"] = source_description(before)
        with tempfile.TemporaryDirectory(prefix="zgrep-regex-differential-") as temporary:
            root = Path(temporary)
            environment = isolated_environment(root)
            environment.pop("RIPGREP_THREADS", None)
            report["environment"] = {"python": sys.version.split()[0], "platform": sys.platform,
                                     "RIPGREP_THREADS": "unset", "RIPGREP_CONFIG_PATH": "unset"}
            report["versions"] = {}
            for name, path in (("rg", rg), ("zgrep", zgrep)):
                version = run([path, "--version"], root, args.timeout, environment=environment)
                report["versions"][name] = result_description(version, True)
                if version["timed_out"] or version["returncode"] != 0:
                    raise ValueError(f"{name} --version failed")
                if name == "rg" and not version["stdout"].startswith(b"ripgrep 16."):
                    raise ValueError("--rg must be ripgrep 16; see versions.rg.stdout")
            cases = deterministic_cases(root) + randomized_cases(root, args.seed, args.random_cases)
            report["generated_cases"] = len(cases)
            if args.case:
                cases = [case for case in cases if any(value in case.name for value in args.case)]
                if not cases:
                    raise ValueError("no case names match --case")
            report["case_filters"] = args.case
            for case in cases:
                selected_environment = case_environment(environment, case.env)
                command_args = [*COMMON_ARGS, *case.args]
                reference = run([rg, *command_args], root, args.timeout, case.input, selected_environment)
                actual = run([zgrep, *command_args], root, args.timeout, case.input, selected_environment)
                expected = output_comparison(reference, case.comparison)
                observed = output_comparison(actual, case.comparison)
                invalid = case.category == "invalid"
                reference_status_valid = reference["returncode"] == 2 if invalid else reference["returncode"] in (0, 1)
                passed = (reference_status_valid and not reference["timed_out"] and not actual["timed_out"]
                          and reference["returncode"] == actual["returncode"]
                          and expected["valid"] and observed["valid"] and expected["kind"] == observed["kind"]
                          and expected["canonical"] == observed["canonical"])
                record = {"name": case.name, "category": case.category, "args": list(case.args),
                          "passed": passed, "reference_status_valid": reference_status_valid,
                          "pattern_validity": "invalid" if invalid else "valid",
                          "input": input_description(root, case, not passed),
                          "comparison": {"requested": case.comparison,
                                         "rg": validation_description(expected, not passed),
                                         "zgrep": validation_description(observed, not passed)},
                          "rg": result_description(reference, not passed),
                          "zgrep": result_description(actual, not passed)}
                report["cases"].append(record)
                if not passed:
                    status = 1
    except (OSError, ValueError) as exc:
        report["error"], status = str(exc), 2
    integrity_errors = finish_metadata(report)
    if integrity_errors:
        report["binary_integrity_errors"], status = integrity_errors, 2
    if before is not None:
        try:
            after = source_snapshot(source_roots)
            report["sources_end"] = source_description(after)
            changed = []
            for name in before:
                left, right = before[name]["manifest"], after[name]["manifest"]
                changed.extend({"source": name, "path": path, "sha256_start": left.get(path), "sha256_end": right.get(path)}
                               for path in sorted(left.keys() | right.keys()) if left.get(path) != right.get(path))
            report["source_integrity_verified"] = not changed
            if changed:
                report["source_integrity_changes"], status = changed, 2
        except (OSError, ValueError) as exc:
            report["source_integrity_verified"], report["source_integrity_error"], status = False, str(exc), 2
    records = report["cases"]
    failures = [record["name"] for record in records if not record["passed"]]
    report.update(summary={"total": len(records), "passed": len(records) - len(failures), "failed": len(failures),
                           "deterministic": sum(record["category"] == "deterministic" for record in records),
                           "invalid": sum(record["category"] == "invalid" for record in records),
                           "randomized": sum(record["category"] == "randomized" for record in records)},
                  failures=failures, success=status == 0)
    emit(report, args.output)
    return status


if __name__ == "__main__":
    raise SystemExit(main())
