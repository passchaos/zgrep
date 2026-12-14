#!/usr/bin/env python3
"""Compare directory discovery and search semantics against ripgrep.

Whole file blocks may move in unsorted output; their contents and every counter
remain exact. This is a correctness gate, with no benchmark measurements. CLI
parity cannot establish that discovery overlaps search or uses bounded storage.
"""

from __future__ import annotations

import argparse
import base64
from dataclasses import dataclass
import hashlib
import json
import os
from pathlib import Path
import tempfile

from differential import (case_environment, describe_result, emit, executable,
                          file_sha256, filter_cases, finish_metadata,
                          isolated_environment, run, utc_now, write)
from parallel_differential import (ParallelCase, canonical_counts, normalize,
                                   validation_description)


@dataclass(frozen=True)
class DynamicCase(ParallelCase):
    cwd: str = "."
    expected_counts: dict[str, int] | None = None
    expected_status: int | None = None
    diagnostic: bool = False


def count_key(path: str) -> str:
    return base64.b64encode(os.fsencode(path)).decode("ascii")


def fixtures(root: Path) -> tuple[list[DynamicCase], dict]:
    # Keep the established filter corpus and its rules/configuration together.
    # Type-table listing is independent of directory discovery and stays in the
    # original gate. Invalid filter selections are retained here.
    cases = [DynamicCase(case.name, case.args,
                         mode="list" if "--files" in case.args else "plain",
                         input=case.input, env=case.env, cwd=case.cwd)
             for case in filter_cases(root) if "--type-list" not in case.args]
    inherited_cases = len(cases)
    line_counts, match_counts = {}, {}

    def forest_file(name: str, data: bytes) -> None:
        write(root, name, data)
        lines = sum(b"needle" in line for line in data.split(b"\n"))
        matches = data.count(b"needle")
        if lines:
            line_counts[count_key(name)] = lines
            match_counts[count_key(name)] = matches

    for branch in range(12):
        forest_file(f"forest/branch-{branch:02d}/head.txt", b"needle head\nend\n")
        for ring in range(4):
            base = f"forest/branch-{branch:02d}/ring-{ring}"
            forest_file(f"{base}/middle.txt", b"middle needle needle\nend\n")
            for layer in range(3):
                for index in range(6):
                    tag = f"B{branch:02d}R{ring}L{layer}F{index}"
                    name = f"{base}/layer-{layer}/file-{index}.txt"
                    data = (f"{tag} pre\n{tag} needle first\n{tag} between\n"
                            f"{tag} needle needle second\n{tag} after\n"
                            f"{tag} gap\n{tag} far\n{tag} needle last\n{tag} tail\n").encode()
                    if index == 5:
                        data = f"{tag} no selected lines\n".encode()
                    forest_file(name, data)
    for index in range(3):
        # Each selected output exceeds the existing CLI's 256 KiB buffer limit.
        row = f"LARGE_{index} needle needle ".encode() + bytes([65 + index]) * 9216 + b"\n"
        forest_file(f"forest/branch-{index:02d}/large/file-{index}.txt", row * 36)
    forest_file("forest/deep/" + "/".join(f"level-{i}" for i in range(12)) + "/end.txt",
                b"deep needle\nneedle needle\n")
    # These names distinguish component-wise traversal from global path sorting.
    forest_file("forest/order/lib/inner.txt", b"order needle\n")
    forest_file("forest/order/lib.py", b"order needle needle\n")
    forest_file("forest/order/lib0.txt", b"order needle\n")

    # Siblings use contradictory scoped rules for the same filenames. A job
    # must inherit its own immutable ignore state, even while other jobs run.
    write(root, "scoped/.git/config", b"[core]\nrepositoryformatversion = 0\n")
    write(root, "scoped/.gitignore", b"vcs.txt\npriority.txt\n")
    write(root, "scoped/.ignore", b"dot.txt\n!priority.txt\n")
    write(root, "scoped/.rgignore", b"rg.txt\n!dot.txt\n")
    scoped_counts = {}
    for branch in range(16):
        base = f"scoped/branch-{branch:02d}"
        rejected = "left.txt" if branch % 2 == 0 else "right.txt"
        write(root, f"{base}/.ignore", (rejected + "\n").encode())
        nested_rules = b"!left.txt\nright.txt\n" if branch % 2 == 0 else b"left.txt\n!right.txt\n"
        write(root, f"{base}/nested/.rgignore", nested_rules)
        for folder in (base, f"{base}/nested"):
            for name in ("visible.txt", "vcs.txt", "dot.txt", "rg.txt", "priority.txt", "left.txt", "right.txt"):
                path = f"{folder}/{name}"
                write(root, path, f"{branch:02d} {folder} needle needle\n".encode())
                selected = name not in ("vcs.txt", "rg.txt")
                if name in ("left.txt", "right.txt"):
                    selected = name != rejected if folder == base else name == rejected
                if selected:
                    scoped_counts[count_key(path)] = 2

    write(root, "links/visible.txt", b"LINK visible needle\n")
    write(root, "links/targets/root.txt", b"TARGET needle\n")
    write(root, "links/targets/nested/child.txt", b"CHILD needle needle\n")
    (root / "links/file-link.txt").symlink_to("targets/root.txt")
    (root / "links/dir-link").symlink_to("targets/nested", target_is_directory=True)
    (root / "links/broken.txt").symlink_to("absent.txt")
    (root / "links/targets/nested/up").symlink_to("..", target_is_directory=True)
    (root / "links/targets/nested/self").symlink_to(".", target_is_directory=True)
    (root / "empty").mkdir()

    def add(name: str, *args: str, **options) -> None:
        cases.append(DynamicCase(f"dynamic-{name}", tuple(args), **options))

    add("forest-lines", "-n", "-b", "--column", "needle", "forest")
    add("forest-count-lines", "-c", "needle", "forest", mode="counts", expected_counts=line_counts, expected_status=0)
    add("forest-count-matches", "--count-matches", "needle", "forest", mode="counts", expected_counts=match_counts, expected_status=0)
    add("forest-files", "--files", "forest", mode="list", expected_status=0)
    add("forest-files-with-match", "-l", "needle", "forest", mode="list")
    add("forest-files-without-match", "--files-without-match", "needle", "forest", mode="list")
    add("forest-files-null", "--files", "-0", "forest", mode="null-list")
    add("forest-context", "-C", "1", "-n", "needle", "forest", context=True)
    add("forest-context-stats", "--stats", "-C", "1", "needle", "forest", context=True)
    add("forest-context-custom", "--context-separator", "@@CUT@@", "-C", "1", "needle", "forest", context=True, separator=b"@@CUT@@\n")
    add("forest-replacement", "-r", "[$1]\nTAIL", "(needle)", "forest")
    add("forest-json", "--json", "needle", "forest", mode="json")
    add("forest-json-context", "--json", "-C", "1", "needle", "forest", mode="json")
    add("forest-json-replacement", "--json", "-r", "[$1]\nTAIL", "(needle)", "forest", mode="json")
    add("forest-stats", "--stats", "needle", "forest")
    add("forest-quiet", "-q", "needle", "forest", mode="quiet", expected_status=0)
    add("forest-quiet-absent", "-q", "absent", "forest", mode="quiet", expected_status=1)
    add("forest-quiet-stats", "-q", "--stats", "needle", "forest", mode="quiet")
    add("forest-json-quiet", "--json", "-q", "needle", "forest", mode="json")
    add("scoped-search", "-n", "needle", "scoped")
    add("scoped-counts", "--count-matches", "needle", "scoped", mode="counts", expected_counts=scoped_counts, expected_status=0)
    add("scoped-json", "--json", "needle", "scoped", mode="json")
    add("scoped-stats", "--stats", "needle", "scoped")
    add("roots-reversed", "needle", "forest/branch-11", "forest/branch-00")
    add("explicit-order", "needle", "forest/order/lib0.txt", "forest/order/lib/inner.txt")
    add("explicit-ignored-and-directory", "alpha", "filters/parents/project/repo-git.txt", "filters/parents/project/src")
    add("absolute-root", "-n", "needle", str(root / "forest/order"))
    add("cwd-root", "needle", ".", cwd="forest/order")
    add("implicit-cwd-root", "needle", cwd="forest/order")
    add("maxdepth", "--maxdepth", "2", "needle", "forest")
    add("empty-and-directory", "needle", "empty", "forest/order")
    add("missing-first-counts", "--count-matches", "needle", "missing-first", "forest", mode="counts", expected_counts=match_counts, expected_status=2, diagnostic=True)
    add("missing-last-counts", "--count-matches", "needle", "forest", "missing-last", mode="counts", expected_counts=match_counts, expected_status=2, diagnostic=True)
    add("missing-json", "--json", "needle", "missing-first", "forest/order", "missing-last", mode="json", expected_status=2, diagnostic=True)
    add("missing-quiet-match", "-q", "needle", "missing-first", "forest", mode="quiet", expected_status=0)
    add("missing-quiet-absent", "-q", "absent", "missing-first", "forest/order", mode="quiet", expected_status=2, diagnostic=True)
    add("links-no-follow", "-n", "needle", "links", expected_status=0)
    add("links-follow-loops", "-L", "-n", "needle", "links", expected_status=2, diagnostic=True)
    add("links-follow-json", "-L", "--json", "needle", "links", mode="json", expected_status=2, diagnostic=True)
    add("links-follow-files", "-L", "--files", "links", mode="list", expected_status=2, diagnostic=True)
    add("explicit-file-link", "needle", "links/file-link.txt", "forest/order", expected_status=0)
    add("explicit-dir-link", "needle", "links/dir-link", "forest/order", expected_status=0)
    add("broken-link-and-directory", "needle", "links/broken.txt", "forest/order", expected_status=2, diagnostic=True)
    add("stdin-and-directory", "-n", "needle", "-", "forest/order", input=b"STDIN needle\nSTDIN tail\n")
    add("directory-and-stdin", "needle", "forest/order", "-", input=b"STDIN needle needle\n")
    add("stdin-json", "--json", "needle", "-", "scoped", mode="json", input=b"STDIN needle\n")
    add("stdin-context-stats", "--stats", "-C", "1", "needle", "-", "forest/order", context=True, input=b"STDIN pre\nSTDIN needle\nSTDIN post\n")
    add("stdin-quiet", "-q", "needle", "-", "forest", mode="quiet", input=b"STDIN needle\n", expected_status=0)
    add("env-threads-valid", "needle", "forest/order", env={"RIPGREP_THREADS": "2"})
    add("env-threads-invalid", "needle", "forest/order", env={"RIPGREP_THREADS": "invalid"})
    regular_files, directories, corpus_bytes = 0, 0, 0
    for folder, subdirs, files in os.walk(root, followlinks=False):
        directories += len(subdirs)
        for name in files:
            path = Path(folder) / name
            if not path.is_symlink():
                regular_files += 1
                corpus_bytes += path.stat().st_size
    return cases, {"regular_files": regular_files, "directory_entries": directories,
                   "bytes": corpus_bytes, "base_cases": len(cases), "reused_filter_cases": inherited_cases,
                   "forest_count_files": len(match_counts), "forest_matched_lines": sum(line_counts.values()),
                   "forest_matches": sum(match_counts.values()), "scoped_count_files": len(scoped_counts),
                   "large_files": 3, "large_file_bytes": 36 * len(row),
                   "large_output_threshold_bytes": 256 * 1024}


def inventory(root: Path) -> list[Path]:
    """Enumerate lexical paths, including finite aliases, without following loops."""
    paths = []

    def visit(folder: Path, ancestors: frozenset[Path]) -> None:
        target = folder.resolve()
        # The reference checks symlink edges, not every ordinary directory
        # inode. An alias/up/ordinary-child path can revisit the alias target;
        # subsequent symlink edges still terminate that finite branch.
        if folder.is_symlink() and target in ancestors:
            return
        ancestors = ancestors | {target}
        with os.scandir(folder) as entries:
            for entry in entries:
                path = Path(entry.path)
                if entry.is_dir(follow_symlinks=True):
                    visit(path, ancestors)
                else:
                    paths.append(path)

    visit(root, frozenset())
    return paths


def display_paths(root: Path, case: DynamicCase, paths: list[Path]) -> list[bytes]:
    cwd = root / case.cwd
    display = set()
    # Existing path-valued options (e.g. --ignore-file) may add unused names.
    # They never weaken the comparator's duplicate/interleaving checks.
    roots = [arg for arg in case.args if arg == "-" or (cwd / arg).exists()]
    if not roots:
        roots = [""]  # Implicit cwd output omits the explicit "./" prefix.
    for arg in roots:
        if arg == "-":
            display.add(b"<stdin>")
            continue
        candidate = cwd / arg
        if candidate.is_file():
            display.add(os.fsencode(arg))
            continue
        if candidate.is_dir():
            candidate = Path(os.path.abspath(candidate))
            for path in paths:
                try:
                    relative = path.relative_to(candidate)
                except ValueError:
                    continue
                prefix = arg.rstrip("/") + "/" if arg else ""
                display.add(os.fsencode(prefix + str(relative)))
    return sorted(display)


def comparison(result: dict, case: DynamicCase, paths: list[bytes], sorted_output: bool) -> dict:
    if case.mode != "counts":
        value = normalize(result, case, paths, sorted_output)
    else:
        try:
            counts, issues = canonical_counts(result["stdout"]), []
        except ValueError as exc:
            counts, issues = {}, [str(exc)]
        if case.expected_counts is not None and counts != case.expected_counts:
            issues.append("per-file counts differ from the independently generated fixture model")
        value = {"kind": "counts", "valid": not issues, "issues": issues, "counts": counts,
                 "canonical": json.dumps({"counts": counts, "ordered_stdout_base64":
                                            base64.b64encode(result["stdout"]).decode() if sorted_output else None},
                                           sort_keys=True)}
    issues = list(value["issues"])
    if case.expected_status is not None and result["returncode"] != case.expected_status:
        issues.append(f"fixture expected exit {case.expected_status}, received {result['returncode']}")
    if case.diagnostic and not result["stderr"]:
        issues.append("fixture expected a diagnostic for an error while continuing other roots")
    return {**value, "issues": issues, "valid": not issues}


def describe_validation(value: dict, detailed: bool) -> dict:
    description = validation_description(value, detailed)
    # Every count is retained on success as well as failure, not only a digest.
    if "counts" in value:
        description["counts"] = value["counts"]
    return description


def describe_without_timing(result: dict, detailed: bool) -> dict:
    description = describe_result(result, detailed)
    description.pop("seconds", None)
    description.update(stderr_bytes=len(result["stderr"]), stderr_sha256=hashlib.sha256(result["stderr"]).hexdigest())
    if result["stderr"]:
        description["stderr"] = result["stderr"].decode("utf-8", errors="backslashreplace")
    return description


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--zgrep", default="zig-out/bin/zgrep")
    parser.add_argument("--rg", default="rg")
    parser.add_argument("--threads", default="1,2,4,0", help="comma-separated thread requests")
    parser.add_argument("--sorts", default="path,none", help="comma-separated sort modes: path,none")
    parser.add_argument("--repetitions", type=int, default=2)
    parser.add_argument("--timeout", type=float, default=30, help="seconds per process, solely a timeout")
    parser.add_argument("--case", action="append", default=[], help="case-name substring; repeatable")
    parser.add_argument("--output", help="also save the complete JSON report")
    args = parser.parse_args()
    try:
        threads = list(dict.fromkeys(int(value) for value in args.threads.split(",")))
        sorts = list(dict.fromkeys(args.sorts.split(",")))
        if not threads or min(threads) < 0 or args.repetitions < 1 or args.timeout <= 0:
            raise ValueError("thread counts must be nonnegative; repetitions and timeout must be positive")
        if not sorts or any(value not in ("path", "none") for value in sorts):
            raise ValueError("sort modes must be path or none")
    except ValueError as exc:
        parser.error(str(exc))
    status = 0
    report = {"schema_version": 1, "kind": "zgrep-dynamic-directory-differential", "started_at_utc": utc_now(),
              "cases": [], "methodology": {
                  "unsorted": "permute complete file blocks only; within-file order and all counters exact",
                  "sorted": "exact plain stdout and JSON file order; only stats durations removed",
                  "count_oracle": "generated per-file forest/scoped counts checked on both executables",
                  "configuration": "isolated HOME/XDG/Git config; baseline RIPGREP_THREADS removed",
                  "execution_limit": "observable CLI semantics; no proof of dynamic overlap, queue bounds or cleanup",
                  "timing": "correctness only; no duration samples or performance comparisons"}}
    try:
        zgrep, rg = executable(args.zgrep), executable(args.rg)
        report["reference_selfcheck"] = zgrep == rg
        report["executables"] = {"zgrep": {"path": zgrep}, "rg": {"path": rg}}
        for binary in report["executables"].values():
            binary["sha256_start"] = file_sha256(binary["path"])
        report["sources"] = {name: file_sha256(str(Path(__file__).with_name(name))) for name in
                             ("dynamic_differential.py", "differential.py", "parallel_differential.py")}
        with tempfile.TemporaryDirectory(prefix="zgrep-dynamic-differential-") as temporary:
            root = Path(temporary)
            environment = isolated_environment(root)
            environment.pop("RIPGREP_THREADS", None)
            report["versions"] = {}
            for name, path in (("rg", rg), ("zgrep", zgrep)):
                version = run([path, "--version"], root, args.timeout, environment=environment)
                if version["timed_out"] or version["returncode"] != 0:
                    raise ValueError(f"{name} --version failed or timed out")
                report["versions"][name] = describe_without_timing(version, True)
            cases, corpus = fixtures(root)
            if args.case:
                cases = [case for case in cases if any(text in case.name for text in args.case)]
                if not cases:
                    raise ValueError("no cases match --case")
            paths = inventory(root)
            case_paths = {case.name: display_paths(root, case, paths) for case in cases}
            report.update(corpus=corpus, selected_base_cases=len(cases), common_args=["--color=never", "--no-heading", "-H"])
            for requested in threads:
                for sorting in sorts:
                    for case in cases:
                        command_args = [*report["common_args"], "-j", str(requested), f"--sort={sorting}", *case.args]
                        selected_environment = case_environment(environment, case.env)
                        for repetition in range(args.repetitions):
                            reference = run([rg, *command_args], root / case.cwd, args.timeout, case.input, selected_environment)
                            actual = run([zgrep, *command_args], root / case.cwd, args.timeout, case.input, selected_environment)
                            expected = comparison(reference, case, case_paths[case.name], sorting == "path")
                            observed = comparison(actual, case, case_paths[case.name], sorting == "path")
                            passed = (not reference["timed_out"] and not actual["timed_out"]
                                      and reference["returncode"] == actual["returncode"]
                                      and expected["valid"] and observed["valid"]
                                      and expected["canonical"] == observed["canonical"])
                            record = {"name": case.name, "threads": requested, "sort": sorting,
                                      "repetition": repetition, "args": command_args, "cwd": case.cwd,
                                      "env_overrides": case.env or {}, "passed": passed,
                                      "rg": describe_without_timing(reference, not passed),
                                      "zgrep": describe_without_timing(actual, not passed),
                                      "rg_validation": describe_validation(expected, not passed),
                                      "zgrep_validation": describe_validation(observed, not passed)}
                            if case.input is not None:
                                record["stdin"] = {"bytes": len(case.input), "sha256": hashlib.sha256(case.input).hexdigest()}
                            if case.expected_status is not None:
                                record["fixture_expected_status"] = case.expected_status
                            if case.expected_counts is not None:
                                record["fixture_expected_counts"] = case.expected_counts
                            report["cases"].append(record)
                            if not passed:
                                status = 1
    except (OSError, ValueError) as exc:
        report["error"], status = str(exc), 2
    integrity_errors = finish_metadata(report)
    if integrity_errors:
        report["binary_integrity_errors"], status = integrity_errors, 2
    records = report["cases"]
    report.update(summary={"total": len(records), "passed": sum(record["passed"] for record in records),
                           "failed": sum(not record["passed"] for record in records)},
                  failures=[record for record in records if not record["passed"]], success=status == 0)
    emit(report, args.output)
    return status


if __name__ == "__main__":
    raise SystemExit(main())
