#!/usr/bin/env python3
"""Compare parallel searches without hiding per-file ordering or interleaving.

Unsorted results may permute complete file blocks. Records within each block,
replacement continuations, context breaks, counters and exit status stay exact.
JSON reuses the complete schema and independent serialized-byte validation.
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import json
import os
import select
import subprocess
from pathlib import Path
import tempfile
import time
from dataclasses import dataclass

from differential import (HUMAN_STATS, case_environment, describe_result, emit, executable,
                          file_sha256, finish_metadata, isolated_environment,
                          json_comparison, output_comparison, run, utc_now, write)


@dataclass(frozen=True)
class ParallelCase:
    name: str
    args: tuple[str, ...]
    mode: str = "plain"
    context: bool = False
    separator: bytes = b"--\n"
    input: bytes | None = None
    env: dict[str, str | None] | None = None


def canonical_counts(data: bytes) -> dict[str, int]:
    counts = {}
    if not data:
        return counts
    if not data.endswith(b"\n"):
        raise ValueError("count output lacks its final LF")
    for line in data[:-1].split(b"\n"):
        if not line:
            raise ValueError("unexpected blank line in count output")
        path, separator, value = line.rpartition(b":")
        if not separator or not path or not value.isdigit():
            raise ValueError(f"invalid count output: {line!r}")
        key = base64.b64encode(path).decode("ascii")
        if key in counts:
            raise ValueError(f"duplicate count output for {path!r}")
        counts[key] = int(value)
    return counts


def plain_blocks(data: bytes, paths: list[bytes], *, context: bool,
                 separator: bytes, list_mode: bool = False, null_list: bool = False) -> dict:
    issues, blocks, closed = [], [], set()
    outer_separators = 0
    if list_mode:
        delimiter = b"\0" if null_list else b"\n"
        if data and not data.endswith(delimiter):
            issues.append("file-list output lacks its final terminator")
        items = data[:-len(delimiter)].split(delimiter) if data.endswith(delimiter) else ([data] if data else [])
        for item in items:
            if not item:
                issues.append("unexpected empty file-list record")
                continue
            if item not in paths:
                issues.append(f"unknown file-list path {item!r}")
            if item in closed:
                issues.append(f"duplicate file-list path {item!r}")
            closed.add(item)
            blocks.append((item, item + delimiter))
    else:
        active, body = None, bytearray()
        ordered_paths = sorted(paths, key=len, reverse=True)
        for line in data.splitlines(keepends=True):
            owner = next((path for path in ordered_paths if line.startswith(path + b":") or line.startswith(path + b"-")), None)
            if owner is not None and owner != active:
                if active is not None:
                    if context:
                        if bytes(body).endswith(separator):
                            del body[-len(separator):]
                            outer_separators += 1
                        else:
                            issues.append("missing context separator between file blocks")
                    blocks.append((active, bytes(body)))
                    closed.add(active)
                    body.clear()
                elif body:
                    issues.append("unlabelled output before the first file block")
                if owner in closed:
                    issues.append(f"file block reappeared after another file: {owner!r}")
                active = owner
            body.extend(line)
        if active is not None:
            # BufferWriter owns this trailing separator before human stats.
            if context and bytes(body).endswith(separator):
                del body[-len(separator):]
                outer_separators += 1
            blocks.append((active, bytes(body)))
        elif body:
            issues.append("output has no complete labelled file block")
    encoded = [{"path_base64": base64.b64encode(path).decode("ascii"),
                "body_base64": base64.b64encode(body).decode("ascii")} for path, body in blocks]
    return {"valid": not issues, "issues": issues, "blocks": encoded,
            "outer_separators": outer_separators}


def normalize(result: dict, case: ParallelCase, paths: list[bytes], sorted_output: bool) -> dict:
    data = result["stdout"]
    if case.mode in ("pipe-prefix", "pipe-closed"):
        wanted = 1 if case.mode == "pipe-prefix" else 0
        issues = []
        if len(data) != wanted:
            issues.append(f"closed pipe received {len(data)} bytes, expected {wanted}")
        if result["stderr"]:
            issues.append("closed stdout produced a diagnostic")
        return {"kind": case.mode, "valid": not issues, "issues": issues,
                "canonical": json.dumps({"received_bytes": len(data), "stderr_base64": base64.b64encode(result["stderr"]).decode()})}
    if case.mode == "json":
        validation = json_comparison(data, result["returncode"])
        groups, summary, current = [], None, None
        seen, issues = set(), list(validation["issues"])
        for record in validation["records"]:
            if record["type"] == "begin":
                key = json.dumps(record["data"]["path"], sort_keys=True)
                if key in seen:
                    issues.append("JSON file block reappeared after it ended")
                seen.add(key)
                current = []
            if record["type"] == "summary":
                summary = record
            elif current is not None:
                current.append(record)
                if record["type"] == "end":
                    groups.append(current)
                    current = None
        observed_order = [group[0]["data"]["path"] for group in groups]
        if not sorted_output:
            groups.sort(key=lambda group: json.dumps(group[0]["data"]["path"], sort_keys=True))
        canonical = json.dumps({"files": groups, "summary": summary}, sort_keys=True,
                               ensure_ascii=True, separators=(",", ":"))
        return {"kind": "json", "valid": not issues, "issues": issues,
                "canonical": canonical, "files": groups, "summary": summary,
                "observed_file_order": observed_order,
                "serialized_byte_checks": validation["serialized_byte_checks"]}
    human = HUMAN_STATS.search(data)
    counters = None
    body = data
    if human:
        statistics = output_comparison(result, "stats")
        counters = statistics["counters"]
        body = data[:human.start()]
    if case.mode == "quiet":
        issues = [] if not body else ["quiet output contains file data"]
        return {"kind": "quiet", "valid": not issues, "issues": issues,
                "canonical": json.dumps({"body_base64": base64.b64encode(body).decode(), "stats": counters}, sort_keys=True)}
    parsed = plain_blocks(body, paths, context=case.context, separator=case.separator,
                          list_mode=case.mode in ("list", "null-list"), null_list=case.mode == "null-list")
    if sorted_output:
        canonical_body = base64.b64encode(body).decode("ascii")
    else:
        canonical_body = sorted(parsed["blocks"], key=lambda block: block["path_base64"])
    canonical = json.dumps({"body": canonical_body, "stats": counters,
                            "outer_separators": parsed["outer_separators"]}, sort_keys=True)
    return {"kind": "plain", **parsed, "stats": counters, "canonical": canonical}


def validation_description(value: dict, detailed: bool) -> dict:
    if detailed:
        return {key: item for key, item in value.items() if key != "canonical"}
    description = {key: value[key] for key in ("kind", "valid", "issues")}
    description["normalized_sha256"] = hashlib.sha256(value["canonical"].encode("utf-8")).hexdigest()
    for key in ("outer_separators", "stats", "serialized_byte_checks", "summary", "observed_file_order"):
        if key in value:
            description[key] = value[key]
    if "blocks" in value:
        description["blocks"] = [{"path_base64": block["path_base64"],
                                   "body_bytes": len(base64.b64decode(block["body_base64"])),
                                   "body_sha256": hashlib.sha256(base64.b64decode(block["body_base64"])).hexdigest()}
                                  for block in value["blocks"]]
    if "files" in value:
        description["file_groups"] = [{"path": group[0]["data"]["path"], "records": len(group),
                                        "sha256": hashlib.sha256(json.dumps(group, sort_keys=True, ensure_ascii=True,
                                                                           separators=(",", ":")).encode()).hexdigest()}
                                       for group in value["files"]]
    return description


def fixtures(root: Path) -> tuple[list[ParallelCase], list[bytes], dict]:
    paths = []
    for folder in ("a", "b"):
        for index in range(10):
            name = f"{folder}/file-{index:02d}.txt"
            tag = f"{folder.upper()}_{index:02d}"
            lines = [f"{tag} pre\n", f"{tag} needle alpha\n", f"{tag} middle\n",
                     f"{tag} needle needle\n", f"{tag} after\n", f"{tag} far\n",
                     f"{tag} distant\n", f"{tag} needle last\n", f"{tag} tail\n"]
            if index % 7 == 0:
                lines = [f"{tag} no match\n", f"{tag} empty selection\n"]
            write(root, name, "".join(lines).encode())
            paths.append(os.fsencode(name))
    # A large per-file result and replacement continuation expose fragmented
    # locking that would look correct after a global line sort.
    for index in range(3):
        name = f"large/file-{index}.txt"
        row = f"LARGE_{index} needle ".encode() + bytes([65 + index]) * 8192 + b"\n"
        write(root, name, row * 40)
        paths.append(os.fsencode(name))
    for endian in ("le", "be"):
        name = f"utf16/{endian}.txt"
        marker = b"\xff\xfe" if endian == "le" else b"\xfe\xff"
        write(root, name, marker + "pre\n猫 needle\npost\nneedle needle\n".encode(f"utf-16-{endian}"))
        paths.append(os.fsencode(name))
    write(root, "binary/early.dat", b"needle\0tail\nneedle\n")
    write(root, "binary/late.dat", b"needle\n" + b"x\n" * 40000 + b"non\0tail\nneedle\n")
    write(root, "late-only/late.dat", b"needle\n" + b"x\n" * 40000 + b"non\0tail\nneedle\n")
    write(root, "eof/one.txt", b"abc")
    write(root, "eof/two.txt", b"long")
    paths += [b"binary/early.dat", b"binary/late.dat", b"late-only/late.dat", b"<stdin>"]
    for name, data in (("blank/a.txt", b"\n"), ("blank/b.txt", b"\n"), ("blank-context/a.txt", b"x\n\n")):
        write(root, name, data)
        paths.append(os.fsencode(name))
    for index in range(3):
        name = f"pipe-medium/file-{index}.txt"
        write(root, name, b"needle " + b"x" * 10000 + b"\n")
        paths.append(os.fsencode(name))
    paths += [b"eof/one.txt", b"eof/two.txt"]
    cases = []
    def add(name: str, *args: str, mode: str = "plain", context: bool = False,
            separator: bytes = b"--\n", input_data: bytes | None = None, env: dict[str, str | None] | None = None) -> None:
        cases.append(ParallelCase(name, tuple(args), mode, context, separator, input_data, env))
    add("lines", "needle", "a", "b")
    add("line-prefixes", "-n", "-b", "--column", "needle", "a", "b")
    add("only-matching-context", "-o", "-C", "1", "-n", "-b", "--column", "needle", "a", "b", context=True)
    add("only-matching-inverted-context", "-o", "-v", "-C", "1", "-n", "-b", "--column", "needle", "a", "b", context=True)
    add("only-matching-inverted-context-replacement", "-o", "-v", "-C", "1", "-r", "[$1]\nTAIL", "(needle)", "a", "b", context=True)
    add("only-matching-blank-files", "-U", "-o", "-C", "1", "^$", "blank", context=True)
    add("only-matching-blank-after-context", "-U", "-o", "-C", "1", "^$", "blank-context", "blank", context=True)
    add("single-file-context-stats", "--stats", "-C", "1", "needle", "a/file-02.txt", context=True)
    add("count-lines", "-c", "needle", "a", "b")
    add("count-matches", "--count-matches", "needle", "a", "b")
    add("files-with", "-l", "needle", "a", "b", mode="list")
    add("files-without", "--files-without-match", "needle", "a", "b", mode="list")
    add("files-null", "-l", "-0", "needle", "a", "b", mode="null-list")
    add("quiet", "-q", "needle", "a", "b", mode="quiet")
    add("quiet-absent", "-q", "absent", "a", "b", mode="quiet")
    add("context", "-C", "1", "-n", "needle", "a", "b", context=True)
    add("context-stats", "--stats", "-C", "1", "needle", "a", "b", context=True)
    add("context-custom", "--context-separator", "@@CUT@@", "-C", "1", "needle", "a", "b", context=True, separator=b"@@CUT@@\n")
    add("replacement", "-r", "[$1]", "(needle)", "a", "b")
    add("replacement-lf", "-r", "X\nY", "needle", "a", "b")
    add("replacement-context", "-r", "X\nY", "-C", "1", "needle", "a", "b", context=True)
    add("large-blocks", "needle", "large")
    add("large-only-replace", "-o", "-r", "LONG\nEND", "needle", "large")
    add("large-replacement", "-r", "[$1]\nTAIL", "(needle)", "large", "a")
    add("large-json", "--json", "needle", "large", "a", mode="json")
    add("large-json-replacement", "--json", "-r", "[$1]", "(needle)", "large", "a", mode="json")
    add("stats", "--stats", "needle", "a", "b")
    add("quiet-stats", "-q", "--stats", "needle", "a", "b", mode="quiet")
    add("json", "--json", "needle", "a", "b", mode="json")
    add("json-context", "--json", "-C", "1", "needle", "a", "b", mode="json")
    add("json-replacement", "--json", "-r", "[$1]", "(needle)", "a", "b", mode="json")
    add("json-quiet", "--json", "-q", "needle", "a", "b", mode="json")
    add("json-invert", "--json", "-v", "needle", "a", "b", mode="json")
    add("json-quiet-invert", "--json", "-q", "-v", "needle", "a", "b", mode="json")
    add("json-eof", "--json", "$", "eof", mode="json")
    add("json-quiet-eof", "--json", "-q", "$", "eof", mode="json")
    add("json-late", "--json", "--no-mmap", "needle", "late-only", mode="json")
    add("json-quiet-late", "--json", "--no-mmap", "-q", "needle", "late-only", mode="json")
    add("roots-reversed", "needle", "b", "a")
    add("explicit-order", "needle", "b/file-03.txt", "a/file-02.txt")
    add("missing-and-match", "needle", "a", "missing")
    add("quiet-error-priority", "-q", "needle", "missing", "a", mode="quiet")
    add("quiet-error-absent", "-q", "absent", "missing", "a", mode="quiet")
    add("json-error", "--json", "needle", "a", "missing", mode="json")
    add("json-quiet-error", "--json", "-q", "needle", "missing", "a", mode="json")
    add("stdin-and-files", "-n", "needle", "-", "a", input_data=b"STDIN needle\nSTDIN tail\n")
    add("stdin-only-context-stats", "--stats", "-C", "1", "needle", "-", context=True, input_data=b"STDIN pre\nSTDIN needle\nSTDIN post\n")
    add("stdin-json", "--json", "needle", "-", "a", mode="json", input_data=b"STDIN needle\n")
    add("utf16", "-n", "-b", "--column", "猫|needle", "utf16")
    add("utf16-json", "--json", "needle", "utf16", mode="json")
    add("binary-explicit", "--no-mmap", "needle", "binary/early.dat", "binary/late.dat")
    add("binary-walk", "--no-mmap", "needle", "binary")
    add("binary-text", "-a", "needle", "binary")
    add("binary-json", "--json", "--no-mmap", "needle", "binary", mode="json")
    add("env-threads-valid", "needle", "a", "b", env={"RIPGREP_THREADS": "2"})
    add("env-threads-invalid", "needle", "a", "b", env={"RIPGREP_THREADS": "invalid"})
    add("pipe-lines-prefix", "needle", "large", mode="pipe-prefix")
    add("pipe-json-prefix", "--json", "needle", "large", mode="pipe-prefix")
    add("pipe-medium-lines-prefix", "needle", "pipe-medium", mode="pipe-prefix")
    add("pipe-medium-json-prefix", "--json", "needle", "pipe-medium", mode="pipe-prefix")
    add("pipe-count-closed", "--count-matches", "needle", "large", mode="pipe-closed")
    add("pipe-no-match-stats-closed", "--stats", "absent", "large", mode="pipe-closed")
    add("pipe-no-match-json-closed", "--json", "absent", "large", mode="pipe-closed")
    add("pipe-quiet-json-closed", "--json", "-q", "needle", "large", mode="pipe-closed")
    add("pipe-quiet-json-absent-closed", "--json", "-q", "absent", "large", mode="pipe-closed")
    add("pipe-quiet-stats-closed", "-q", "--stats", "needle", "large", mode="pipe-closed")
    metadata = {"files": len(paths) - 1, "bytes": sum(path.stat().st_size for path in root.rglob('*') if path.is_file()),
                "base_cases": len(cases), "display_paths": [os.fsdecode(path) for path in paths]}
    return cases, paths, metadata


def closed_pipe(command: list[str], root: Path, timeout: float, environment: dict, prefix: bool) -> dict:
    started = time.perf_counter()
    received, timed_out = b"", False
    if prefix:
        process = subprocess.Popen(command, cwd=root, env=environment, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    else:
        reader, writer = os.pipe()
        os.close(reader)
        try:
            process = subprocess.Popen(command, cwd=root, env=environment, stdout=writer, stderr=subprocess.PIPE)
        finally:
            os.close(writer)
    try:
        if prefix:
            ready, _, _ = select.select([process.stdout], [], [], timeout)
            if not ready:
                raise subprocess.TimeoutExpired(command, timeout)
            received = process.stdout.read(1)
            process.stdout.close()
            process.stdout = None
        _, errors = process.communicate(timeout=max(0.001, timeout - (time.perf_counter() - started)))
    except subprocess.TimeoutExpired:
        timed_out = True
        process.kill()
        _, errors = process.communicate()
    return {"returncode": process.returncode, "stdout": received, "stderr": errors,
            "seconds": time.perf_counter() - started, "timed_out": timed_out}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--zgrep", default="zig-out/bin/zgrep")
    parser.add_argument("--rg", default="rg")
    parser.add_argument("--threads", default="1,2,4,0", help="comma-separated thread requests")
    parser.add_argument("--repetitions", type=int, default=2)
    parser.add_argument("--timeout", type=float, default=30)
    parser.add_argument("--case", action="append", default=[])
    parser.add_argument("--output")
    args = parser.parse_args()
    try:
        threads = list(dict.fromkeys(int(value) for value in args.threads.split(',')))
        if not threads or min(threads) < 0 or args.repetitions < 1 or args.timeout <= 0:
            raise ValueError("thread counts must be nonnegative, repetitions and timeout positive")
    except ValueError as exc:
        parser.error(str(exc))
    report = {"schema_version": 1, "kind": "zgrep-parallel-differential", "started_at_utc": utc_now(),
              "methodology": {"unsorted": "complete per-file blocks may permute; file internals never sort",
                              "sorted": "exact plain stdout order; complete JSON order with only durations removed",
                              "default_thread_heuristic_cap": 12,
                              "configuration": "isolated HOME/XDG/Git config; baseline RIPGREP_THREADS removed"}}
    started, status = time.perf_counter(), 0
    try:
        zgrep, rg = executable(args.zgrep), executable(args.rg)
        report["executables"] = {"zgrep": {"path": zgrep}, "rg": {"path": rg}}
        for binary in report["executables"].values(): binary["sha256_start"] = file_sha256(binary["path"])
        with tempfile.TemporaryDirectory(prefix="zgrep-parallel-differential-") as temporary:
            root = Path(temporary)
            environment = isolated_environment(root)
            environment.pop("RIPGREP_THREADS", None)
            report["versions"] = {}
            for name, path in (("rg", rg), ("zgrep", zgrep)):
                version = run([path, "--version"], root, args.timeout, environment=environment)
                report["versions"][name] = {"returncode": version["returncode"],
                                            "stdout": version["stdout"].decode("utf-8", errors="backslashreplace"),
                                            "stderr": version["stderr"].decode("utf-8", errors="backslashreplace")}
            cases, paths, corpus = fixtures(root)
            if args.case:
                cases = [case for case in cases if any(text in case.name for text in args.case)]
                if not cases: raise ValueError("no cases match --case")
            report.update(corpus=corpus, cases=[], common_args=["--color=never", "--no-heading", "-H"])
            for threads_requested in threads:
                for sorting in ("path", "none"):
                    for case in cases:
                        for repetition in range(args.repetitions):
                            command_args = [*report["common_args"], "-j", str(threads_requested), f"--sort={sorting}", *case.args]
                            selected_environment = case_environment(environment, case.env)
                            if case.mode in ("pipe-prefix", "pipe-closed"):
                                reference = closed_pipe([rg, *command_args], root, args.timeout, selected_environment, case.mode == "pipe-prefix")
                                actual = closed_pipe([zgrep, *command_args], root, args.timeout, selected_environment, case.mode == "pipe-prefix")
                            else:
                                reference = run([rg, *command_args], root, args.timeout, case.input, selected_environment)
                                actual = run([zgrep, *command_args], root, args.timeout, case.input, selected_environment)
                            expected = normalize(reference, case, paths, sorting == "path")
                            observed = normalize(actual, case, paths, sorting == "path")
                            passed = (not reference["timed_out"] and not actual["timed_out"]
                                      and reference["returncode"] == actual["returncode"]
                                      and expected["valid"] and observed["valid"] and expected["canonical"] == observed["canonical"])
                            record = {"name": case.name, "threads": threads_requested, "sort": sorting,
                                      "repetition": repetition, "args": command_args, "passed": passed,
                                      "env_overrides": case.env or {},
                                      "rg": describe_result(reference, not passed), "zgrep": describe_result(actual, not passed),
                                      "rg_validation": validation_description(expected, not passed),
                                      "zgrep_validation": validation_description(observed, not passed)}
                            report["cases"].append(record)
                            if not passed: status = 1
    except (OSError, ValueError) as exc:
        report["error"], status = str(exc), 2
    integrity_errors = finish_metadata(report)
    if integrity_errors:
        report["binary_integrity_errors"], status = integrity_errors, 2
    records = report.get("cases", [])
    report.update(summary={"total": len(records), "passed": sum(record["passed"] for record in records),
                           "failed": sum(not record["passed"] for record in records)},
                  failures=[record for record in records if not record["passed"]], success=status == 0,
                  seconds=time.perf_counter() - started)
    emit(report, args.output)
    return status


if __name__ == "__main__":
    raise SystemExit(main())
