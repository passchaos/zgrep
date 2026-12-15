#!/usr/bin/env python3
"""Compare ordered pattern sources and stdin dispatch with ripgrep 16.

All subprocesses receive finite stdin bytes. Fixtures, argv and stdin are saved
losslessly; matching and JSON validation reuse the existing differential tools.
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import math
from pathlib import Path
import sys
import tempfile
from dataclasses import dataclass

from differential import (Case, case_environment, describe_result, emit, executable,
                          file_sha256, finish_metadata, isolated_environment,
                          output_comparison, run, utc_now, write)
from parallel_differential import validation_description


RG16 = "/home/passchaos/Work/ripgrep/target/release/rg"
COMMON_ARGS = ["--color=never", "--no-heading", "--threads=1", "--sort=path"]
BYTE_ARGS = ("-a", "-E", "none")


@dataclass(frozen=True)
class Expectation:
    returncode: int
    stdout: bytes | None = None
    stderr_contains: bytes | None = None


def corpus(root: Path) -> tuple[list[Case], dict[str, Expectation]]:
    patterns = {
        "abc": b"abc\n", "a": b"a\n", "ab": b"ab\n",
        "ordered": b"abc\nab\na\n", "reverse": b"a\nab\nabc\n",
        "duplicates": b"a\nabc\na\nab\nabc\n",
        "captures": b"(foo)\n(bar)\n(foo)\n",
        "named-duplicates": b"(?P<first>foo)\n(?P<second>bar)\n(?P<first>foo)\n",
        "empty": b"", "lf-only": b"\n", "lf": b"foo\nbar\n",
        "no-final-lf": b"foo\nbar", "blank-lines": b"foo\n\nbar\n",
        "crlf": b"foo\r\nbar\r\n", "double-cr": b"foo\r\r\n",
        "no-final-lf-cr": b"foo\r", "internal-cr": b"foo\rbar\n",
        "bom": b"\xef\xbb\xbffoo\nbar\n", "bom-only": b"\xef\xbb\xbf",
        "bom-second": b"foo\n\xef\xbb\xbfbar\n",
        "unicode": "猫\ncafé\n".encode(), "replacement": b"\xef\xbf\xbd\n",
        "invalid-first": b"foo\xff\n", "invalid-second": b"foo\nab\xfftail\n",
        "invalid-crlf": b"foo\r\nab\xff\r\n",
        "incomplete": b"foo\n\xe7\x8c", "utf16-bom": b"\xff\xfef\0o\0o\0\n\0",
        "invalid-regex": b"[\n", "foo": b"foo\n", "bar": b"bar\n",
    }
    for name, data in patterns.items():
        write(root, f"patterns/{name}", data)
    write(root, "corpus/order.txt", b"abc\nfoo\n")
    write(root, "corpus/captures.txt", b"foo bar abc\nfoo-12 bar-7\n")
    write(root, "corpus/normal.txt", b"foo\nbar\nfoo\r\nfoo\r\r\nfoo\rbar\n"
          + "猫\ncafé\n".encode()
          + b"\xef\xbb\xbffoo\n\xef\xbb\xbfbar\n\xef\xbb\xbf\n\xef\xbf\xbd\n")
    write(root, "implicit/alpha.txt", b"bar\nfoo\n")
    write(root, "implicit/nested/child.txt", b"foo\n")
    write(root, "positional/foo", b"bar\nfoo\n")
    write(root, "positional/other", b"bar\n")
    cases, expectations = [], {}

    def add(name: str, *args: str, status: int = 0, stdout: bytes | None = None,
            stdin: bytes = b"", cwd: str = "corpus", category: str = "order",
            comparison: str = "bytes", stderr_contains: bytes | None = None,
            note: str | None = None) -> None:
        cases.append(Case(name, tuple(args), category, input=stdin, cwd=cwd,
                          comparison=comparison, note=note))
        expectations[name] = Expectation(status, stdout, stderr_contains)

    # These exact outputs distinguish grouping -e and -f from argv order.
    for name, sources, stdin, expected in (
        ("file-e-stdin", ("-f", "../patterns/abc", "-e", "ab", "-f", "-"), b"a\n", b"abc\n"),
        ("stdin-e-file", ("-f", "-", "-e", "ab", "-f", "../patterns/abc"), b"a\n", b"a\n"),
        ("e-file-stdin", ("-e", "ab", "-f", "../patterns/abc", "-f", "-"), b"a\n", b"ab\n"),
        ("file-lines", ("-f", "../patterns/ordered"), b"", b"abc\n"),
        ("file-lines-reverse", ("-f", "../patterns/reverse"), b"", b"a\n"),
        ("duplicates-first", ("-f", "../patterns/duplicates", "-e", "abc"), b"", b"a\n"),
        ("duplicates-e-first", ("-e", "abc", "-f", "../patterns/duplicates"), b"", b"abc\n"),
        ("three-files", ("-f", "../patterns/ab", "-f", "../patterns/a", "-f", "../patterns/abc"), b"", b"ab\n"),
        ("long-options", ("--file=../patterns/abc", "--regexp=ab", "--file=-"), b"a\n", b"abc\n"),
        ("short-attached", ("-f../patterns/abc", "-eab", "-f-"), b"a\n", b"abc\n"),
    ):
        add(f"order-{name}", *BYTE_ARGS, "-o", *sources, "order.txt", stdin=stdin, stdout=expected)
        add(f"order-{name}-json", *BYTE_ARGS, "--json", *sources, "order.txt",
            stdin=stdin, comparison="json")

    for name, sources in (
        ("numbered", ("-f", "../patterns/captures")),
        ("cross-file", ("-e", "(foo)", "-f", "../patterns/captures", "-e", "(abc)")),
        ("file-first", ("-f", "../patterns/captures", "-e", "(abc)", "-e", "(foo)")),
        ("named", ("-f", "../patterns/named-duplicates")),
        ("named-cross-source", ("-e", "(?P<first>foo)", "-f", "../patterns/named-duplicates")),
    ):
        replacement = "${first}/${second}" if name.startswith("named") else "$0/$1/$2/$3"
        add(f"deduplicate-{name}", *BYTE_ARGS, "-o", "-r", replacement, *sources, "captures.txt")
        add(f"deduplicate-{name}-json", *BYTE_ARGS, "--json", "-r", replacement,
            *sources, "captures.txt", comparison="json")
    add("deduplicate-empty-first", *BYTE_ARGS, "-o", "-e", "", "-e", "a", "-e", "", "order.txt")
    add("deduplicate-empty-last", *BYTE_ARGS, "-o", "-e", "a", "-e", "", "-e", "a", "order.txt")

    normalized = ("lf-only", "lf", "no-final-lf", "blank-lines", "crlf", "double-cr",
                  "no-final-lf-cr", "internal-cr", "bom", "bom-only", "bom-second", "unicode", "replacement")
    for name in normalized:
        for source in ("file", "stdin"):
            file = "-" if source == "stdin" else f"../patterns/{name}"
            data = patterns[name] if source == "stdin" else b""
            for mode, flags in (("whole", ("-F", "-x", "-n")),
                                ("only", ("-F", "-o", "-b", "--column")),
                                ("json", ("-F", "-x", "--json"))):
                add(f"normalization-{name}-{source}-{mode}", *BYTE_ARGS, *flags, "-f", file,
                    "normal.txt", stdin=data, comparison="json" if mode == "json" else "bytes",
                    status=1 if name == "lf-only" and mode != "only" else 0,
                    category="normalization")
    # LF terminates a line and removes only ONE preceding CR. EOF removes none.
    for name in ("double-cr", "no-final-lf-cr"):
        add(f"normalization-{name}-exact", *BYTE_ARGS, "-F", "-x", "-f", f"../patterns/{name}",
            "normal.txt", stdout=b"foo\r\n", category="normalization")
    add("normalization-bom-literal-exact", *BYTE_ARGS, "-F", "-x", "-f", "../patterns/bom-only",
        "normal.txt", stdout=b"\xef\xbb\xbf\n", category="normalization")

    for source, data in (("empty-file", b""), ("empty-stdin", b"")):
        path = "-" if source == "empty-stdin" else "../patterns/empty"
        add(f"zero-patterns-{source}", "-f", path, "order.txt", stdin=data,
            status=1, stdout=b"", category="stdin")
        add(f"zero-patterns-{source}-invert", "-v", "-f", path, "order.txt", stdin=data,
            stdout=b"abc\nfoo\n", category="stdin")
        add(f"zero-patterns-{source}-invert-json", "--json", "-v", "-f", path, "order.txt",
            stdin=data, comparison="json", category="stdin")
        add(f"zero-patterns-{source}-with-e", "-e", "foo", "-f", path, "order.txt", stdin=data,
            stdout=b"foo\n", category="stdin")

    for name in ("invalid-first", "invalid-second", "invalid-crlf", "incomplete", "utf16-bom"):
        for source in ("file", "stdin"):
            path = "-" if source == "stdin" else f"../patterns/{name}"
            data = patterns[name] if source == "stdin" else b""
            for label, flags in (("regex", ()), ("fixed", ("-F",)),
                                 ("no-unicode", ("--no-unicode",)), ("m0", ("-m0",))):
                add(f"utf8-{name}-{source}-{label}", *flags, "-f", path, "order.txt",
                    stdin=data, status=2, stdout=b"", category="utf8",
                    stderr_contains=b"invalid UTF-8")

    implicit_foo = b"alpha.txt:foo\nnested/child.txt:foo\n"
    implicit_all = b"alpha.txt:bar\nalpha.txt:foo\nnested/child.txt:foo\n"
    add("stdin-consumed-implicit-cwd", "-f", "-", stdin=b"foo\n", cwd="implicit",
        stdout=implicit_foo, category="stdin")
    add("stdin-consumed-explicit-cwd", "-f", "-", ".", stdin=b"foo\n", cwd="implicit",
        stdout=b"./alpha.txt:foo\n./nested/child.txt:foo\n", category="stdin")
    add("stdin-consumed-implicit-cwd-json", "--json", "-f", "-", stdin=b"foo\n", cwd="implicit",
        comparison="json", category="stdin")
    add("stdin-empty-consumed-implicit-cwd", "-v", "-f", "-", stdin=b"", cwd="implicit",
        stdout=implicit_all, category="stdin")
    add("stdin-empty-consumed-implicit-cwd-json", "--json", "-v", "-f", "-", stdin=b"", cwd="implicit",
        comparison="json", category="stdin")
    add("stdin-empty-consumed-with-e", "-e", "bar", "-f", "-", stdin=b"", cwd="implicit",
        stdout=b"alpha.txt:bar\n", category="stdin")
    add("stdin-empty-zero-patterns-implicit", "-f", "-", stdin=b"", cwd="implicit",
        status=1, stdout=b"", category="stdin")
    add("stdin-search-with-file-patterns", "-f", "../patterns/foo", "-", stdin=b"foo\nbar\n",
        stdout=b"foo\n", category="stdin")

    for empty, data in (("nonempty", b"foo\n"), ("empty", b"")):
        for m0, prefix in (("search", ()), ("m0", ("-m0",))):
            for suffix, paths in (("alone", ("-",)), ("with-file", ("-", "order.txt"))):
                add(f"stdin-conflict-{empty}-{m0}-{suffix}", *prefix, "-f", "-", *paths,
                    stdin=data, status=2, stdout=b"", category="stdin",
                    stderr_contains=b"while also searching stdin")
            add(f"stdin-repeated-{empty}-{m0}", *prefix, "-f", "-", "-f", "-", "order.txt",
                stdin=data, status=2, stdout=b"", category="stdin",
                stderr_contains=b"stdin has already been consumed")
        add(f"stdin-repeated-separated-{empty}", "-f", "-", "-e", "bar", "-f",
            "../patterns/foo", "-f", "-", "order.txt", stdin=data, status=2,
            stdout=b"", category="stdin", stderr_contains=b"stdin has already been consumed")

    for label, args, data in (
        ("regexp", ("-e", "[", "order.txt"), b""),
        ("pattern-file", ("-f", "../patterns/invalid-regex", "order.txt"), b""),
        ("stdin-regexp", ("-f", "-", "order.txt"), b"[\n"),
        ("missing-search-path", ("-e", "foo", "missing-search-path"), b""),
        ("implicit-consumed-stdin", ("-f", "-"), b"foo\n"),
        ("json-regexp", ("--json", "-e", "[", "order.txt"), b""),
    ):
        add(f"m0-skips-compile-{label}", "-m0", *args, stdin=data, status=1, stdout=b"",
            category="dispatch", note="early exit has no JSON records, including with --json")
    for label, args in (("missing", ("-f", "../patterns/missing", "order.txt")),
                        ("directory", ("-f", "../patterns", "order.txt")),
                        ("regexp-then-missing", ("-e", "[", "-f", "../patterns/missing", "order.txt"))):
        add(f"source-read-error-{label}", *args, status=2, stdout=b"", category="dispatch")
        add(f"m0-source-read-error-{label}", "-m0", *args, status=2, stdout=b"", category="dispatch")

    file_listing = b"alpha.txt\nnested/child.txt\n"
    for label, sources, data in (
        ("missing", ("-f", "../patterns/missing"), b""),
        ("directory", ("-f", "../patterns"), b""),
        ("invalid-utf8", ("-f", "../patterns/invalid-second"), b""),
        ("invalid-regex", ("-e", "["), b""),
        ("invalid-file-regex", ("-f", "../patterns/invalid-regex"), b""),
        ("invalid-stdin", ("-f", "-"), b"\xff\n"),
        ("repeated-stdin", ("-f", "-", "-f", "-"), b"\xff\n"),
        ("mixed", ("-e", "[", "-f", "../patterns/missing", "-f", "-"), b"\xff\n"),
    ):
        for label_mode, mode in (("files-first", ("--files", *sources)),
                                 ("files-last", (*sources, "--files")),
                                 ("files-m0", ("-m0", "--files", *sources))):
            add(f"files-skips-{label}-{label_mode}", *mode, stdin=data, cwd="implicit",
                stdout=file_listing, category="dispatch")
    for label, sources in (("stdin", ("-f", "-")),
                           ("repeated", ("-f", "-", "-f", "-")),
                           ("missing", ("-f", "../patterns/missing"))):
        add(f"files-explicit-stdin-{label}", "--files", *sources, "-", stdin=b"\xff\n",
            stdout=b"<stdin>\n", category="dispatch")
    add("files-explicit-stdin-and-file", "--files", "-f", "-", "-", "order.txt", stdin=b"foo\n",
        stdout=b"<stdin>\norder.txt\n", category="dispatch")

    for label, args, data in (
        ("late-e", ("foo", "-e", "bar"), b""),
        ("late-e-long", ("foo", "--regexp=bar"), b""),
        ("late-file", ("foo", "-f", "../patterns/bar"), b""),
        ("late-file-long", ("foo", "--file=../patterns/bar"), b""),
        ("late-stdin", ("foo", "-f", "-"), b"bar\n"),
    ):
        add(f"positional-{label}", *args, stdin=data, cwd="positional", stdout=b"bar\n",
            category="positional")
        add(f"positional-{label}-two-paths", "other", *args, stdin=data, cwd="positional",
            stdout=b"other:bar\nfoo:bar\n", category="positional")
    add("positional-late-e-missing-first", "missing", "-e", "bar", "other", cwd="positional",
        status=2, stdout=b"other:bar\n", category="positional")
    add("positional-late-e-before-double-dash", "foo", "-e", "bar", "--", "other", cwd="positional",
        stdout=b"foo:bar\nother:bar\n", category="positional")
    add("positional-no-explicit-source", "bar", "foo", cwd="positional", stdout=b"bar\n", category="positional")
    for label, args in (("first", ("--files", "foo")), ("last", ("foo", "--files")),
                        ("late-missing-file", ("foo", "--files", "-f", "../patterns/missing")),
                        ("late-invalid-e", ("foo", "--files", "-e", "["))):
        add(f"positional-files-{label}", *args, cwd="positional", stdout=b"foo\n", category="positional")
    if sys.platform != "win32":
        # Unix argv may contain arbitrary bytes. Flag value conversion happens
        # before mode dispatch, so --files does not bypass this -e parse error.
        for label, args in (("e", ("-e", "\udcff", "order.txt")),
                            ("m0-e", ("-m0", "-e", "\udcff", "order.txt")),
                            ("files-e", ("--files", "-e", "\udcff", "order.txt")),
                            ("m0-positional", ("-m0", "\udcff", "order.txt"))):
            add(f"utf8-argv-{label}", *args, status=2, stdout=b"", category="utf8",
                stderr_contains=b"not valid UTF-8")
    assert len({case.name for case in cases}) == len(cases)
    assert all(isinstance(case.input, bytes) for case in cases)
    return cases, expectations


def byte_description(data: bytes) -> dict:
    return {"bytes": len(data), "sha256": hashlib.sha256(data).hexdigest(),
            "base64": base64.b64encode(data).decode("ascii"), "hex": data.hex()}


def result_description(result: dict, detailed: bool) -> dict:
    value = describe_result(result, include_bytes=detailed)
    value.update(stderr_bytes=len(result["stderr"]), stderr_sha256=hashlib.sha256(result["stderr"]).hexdigest())
    if detailed:
        value["stderr_base64"] = base64.b64encode(result["stderr"]).decode("ascii")
    return value


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--zgrep", default="zig-out/bin/zgrep")
    parser.add_argument("--rg", default=RG16, help="ripgrep 16 oracle")
    parser.add_argument("--self-test", action="store_true", help="independently invoke --rg on both sides")
    parser.add_argument("--case", action="append", default=[], help="case-name substring; repeatable OR filter")
    parser.add_argument("--timeout", type=float, default=15.0, help="seconds per subprocess")
    parser.add_argument("--output", help="also write the complete JSON report to this file")
    args = parser.parse_args()
    if not math.isfinite(args.timeout) or args.timeout <= 0:
        parser.error("--timeout must be finite and positive")
    report = {"schema_version": 1, "suite_version": 1, "kind": "zgrep-pattern-differential",
              "started_at_utc": utc_now(), "self_test": args.self_test, "common_args": COMMON_ARGS,
              "case_filters": args.case, "cases": [],
              "methodology": {"reference": "ripgrep 16; two independent invocations in --self-test",
                              "comparison": "exact exit status and stdout bytes; JSON removes only durations",
                              "assertions": "every reference exit status; selected stdout and diagnostic markers",
                              "configuration": "isolated HOME/XDG/Git; RIPGREP_CONFIG_PATH/RIPGREP_THREADS unset",
                              "stdin": "finite explicit bytes in every subprocess, including empty stdin",
                              "lossless_inputs": "all fixtures, stdin and argv bytes saved, including successful cases",
                              "failure_bytes": "stdout and stderr base64 on both sides",
                              "integrity": "binary and comparator hashes at start/end; no build provenance claim"}}
    status, tooling_start = 0, None
    try:
        rg = executable(args.rg)
        zgrep = rg if args.self_test else executable(args.zgrep)
        report["executables"] = {"rg": {"path": rg}, "zgrep": {"path": zgrep}}
        for item in report["executables"].values():
            item["sha256_start"] = file_sha256(item["path"])
        tool_paths = [Path(__file__).resolve(), Path(__file__).with_name("differential.py").resolve(),
                      Path(__file__).with_name("parallel_differential.py").resolve()]
        tooling_start = {str(path): file_sha256(str(path)) for path in tool_paths}
        report["tooling_start"] = tooling_start
        with tempfile.TemporaryDirectory(prefix="zgrep-pattern-differential-") as temporary:
            root = Path(temporary)
            environment = isolated_environment(root)
            environment.pop("RIPGREP_THREADS", None)
            report["environment"] = {"python": sys.version.split()[0], "platform": sys.platform,
                                     "RIPGREP_CONFIG_PATH": "unset", "RIPGREP_THREADS": "unset"}
            report["versions"] = {}
            for name, path in (("rg", rg), ("zgrep", zgrep)):
                version = run([path, "--version"], root, args.timeout, b"", environment)
                report["versions"][name] = result_description(version, True)
                if version["timed_out"] or version["returncode"] != 0:
                    raise ValueError(f"{name} --version failed")
                if name == "rg" and not version["stdout"].startswith(b"ripgrep 16."):
                    raise ValueError("--rg must be ripgrep 16; see versions.rg.stdout")
            cases, expectations = corpus(root)
            report["fixtures"] = [{"path": str(path.relative_to(root)),
                                   "path_base64": base64.b64encode(bytes(path.relative_to(root))).decode("ascii"),
                                   **byte_description(path.read_bytes())}
                                  for directory in ("patterns", "corpus", "implicit", "positional")
                                  for path in sorted((root / directory).rglob("*")) if path.is_file()]
            report["generated_cases"] = len(cases)
            if args.case:
                cases = [case for case in cases if any(value in case.name for value in args.case)]
                if not cases:
                    raise ValueError("no case names match --case")
            for case in cases:
                selected_environment = case_environment(environment, case.env)
                command_args = [*COMMON_ARGS, *case.args]
                working = root / case.cwd
                reference = run([rg, *command_args], working, args.timeout, case.input, selected_environment)
                actual = run([zgrep, *command_args], working, args.timeout, case.input, selected_environment)
                expected = output_comparison(reference, case.comparison)
                observed = output_comparison(actual, case.comparison)
                assertion = expectations[case.name]
                reference_checks = {"returncode": reference["returncode"] == assertion.returncode}
                if assertion.stdout is not None:
                    reference_checks["stdout"] = reference["stdout"] == assertion.stdout
                if assertion.stderr_contains is not None:
                    reference_checks["stderr_marker"] = assertion.stderr_contains in reference["stderr"]
                passed = (all(reference_checks.values()) and not reference["timed_out"] and not actual["timed_out"]
                          and reference["returncode"] == actual["returncode"]
                          and expected["valid"] and observed["valid"] and expected["kind"] == observed["kind"]
                          and expected["canonical"] == observed["canonical"])
                expectation = {"returncode": assertion.returncode}
                if assertion.stdout is not None:
                    expectation["stdout"] = byte_description(assertion.stdout)
                if assertion.stderr_contains is not None:
                    expectation["stderr_contains"] = byte_description(assertion.stderr_contains)
                report["cases"].append({"name": case.name, "category": case.category, "args": list(case.args),
                                        "args_base64": [base64.b64encode(arg.encode("utf-8", "surrogateescape")).decode("ascii")
                                                        for arg in case.args],
                                        "cwd": case.cwd, "env": case.env, "note": case.note,
                                        "stdin": byte_description(case.input), "expectation": expectation,
                                        "reference_checks": reference_checks, "passed": passed,
                                        "comparison": {"requested": case.comparison,
                                                       "rg": validation_description(expected, not passed),
                                                       "zgrep": validation_description(observed, not passed)},
                                        "rg": result_description(reference, not passed),
                                        "zgrep": result_description(actual, not passed)})
                if not passed:
                    status = 1
    except (OSError, ValueError) as exc:
        report["error"], status = str(exc), 2
    integrity_errors = finish_metadata(report)
    if integrity_errors:
        report["binary_integrity_errors"], status = integrity_errors, 2
    if tooling_start is not None:
        try:
            report["tooling_end"] = {path: file_sha256(path) for path in tooling_start}
            report["tooling_integrity_verified"] = report["tooling_end"] == tooling_start
            if not report["tooling_integrity_verified"]:
                report["tooling_integrity_changes"] = [path for path in tooling_start
                                                       if tooling_start[path] != report["tooling_end"][path]]
                status = 2
        except OSError as exc:
            report["tooling_integrity_verified"], report["tooling_integrity_error"], status = False, str(exc), 2
    failures = [case["name"] for case in report["cases"] if not case["passed"]]
    categories = sorted({case["category"] for case in report["cases"]})
    report.update(summary={"total": len(report["cases"]), "passed": len(report["cases"]) - len(failures),
                           "failed": len(failures),
                           "categories": {category: sum(case["category"] == category for case in report["cases"])
                                          for category in categories}},
                  failures=failures, success=status == 0)
    emit(report, args.output)
    return status


if __name__ == "__main__":
    raise SystemExit(main())
