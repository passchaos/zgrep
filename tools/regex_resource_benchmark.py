#!/usr/bin/env python3
"""Benchmark verified complete large-input regex counts on two pinned groups.

The corpus, cases and independent oracle come from regex_resources. All selected
cases verify before any timing. --self-test and --verify-only never invoke the
timed runner. No build is performed; provide a newly frozen zgrep executable.
"""

from __future__ import annotations

import argparse
from contextlib import contextmanager
from dataclasses import replace
import hashlib
import math
import os
from pathlib import Path
import sys
import tempfile
import threading

from differential import executable, file_sha256, finish_metadata, output_comparison, run as verify_run, utc_now, write, emit
from parallel_benchmark import benchmark_environment, run as benchmark_run, sample_order, summarize, validate_affinity
from regex_differential import COMMON_ARGS, REPOSITORY, RG16, source_description, source_snapshot
from regex_resources import describe_process, generate, input_facts, matrix as resource_cases, oracle_validation


GROUPS = ("rg", "zgrep")
TOOL_FILES = ("regex_resource_benchmark.py", "regex_resources.py", "parallel_benchmark.py", "benchmark.py",
              "regex_differential.py", "differential.py", "parallel_differential.py")


def scenarios(seed: int, size_mib: int):
    """Select complete resource cases; reuse their recipes and count oracle."""
    cases, recipes = resource_cases(seed, [size_mib])
    selected = []
    for item in cases:
        recipe = recipes[item.subject]
        if item.mode != "count-matches" or recipe["layout"] != "long":
            continue
        if recipe["family"] == "tokens":
            byte_word = item.patterns == (r"(?-u:needle7)",)
            other = item.oracle in ("cat", "invalid", "multi") and recipe["density"] in ("sparse", "dense")
            if not (byte_word or other):
                continue
            selected.append(item)
            if item.oracle == "multi":
                # Same literal union and oracle, expressed as one mixed scope.
                pattern = r"(?-u:needle7|(?u:猫))"
                case = replace(item.case, name=item.case.name.replace("captures-", "mixed-unicode-"),
                               args=("-a", "-E", "none", "-w", "--count-matches", "-e", pattern, item.case.args[-1]))
                selected.append(replace(item, case=case, patterns=(pattern,)))
        elif recipe["family"] == "runs" and recipe["density"] == "dense":
            selected.append(item)
        elif recipe["family"] == "byte-absence":
            selected.append(item)
    return selected, recipes


@contextmanager
def pinned_verification(cpu: int):
    """The untimed runner inherits one CPU without modifying that runner."""
    previous = os.sched_getaffinity(0)
    os.sched_setaffinity(0, {cpu})
    try:
        if os.sched_getaffinity(0) != {cpu}:
            raise ValueError("verification affinity differs from the requested CPU")
        yield
    finally:
        os.sched_setaffinity(0, previous)


@contextmanager
def stdin_pipe(data: bytes):
    """Give the existing timed runner an inherited pipe, with no shell wrapper."""
    saved = os.dup(0)
    reader, writer = os.pipe()
    producer = {"planned_bytes": len(data), "bytes_written": 0, "reached_eof": False,
                "error": None, "thread_joined": False}

    def produce():
        try:
            remaining = memoryview(data)
            while remaining:
                amount = os.write(writer, remaining[:65536])
                producer["bytes_written"] += amount
                remaining = remaining[amount:]
            producer["reached_eof"] = True
        except OSError as exc:
            producer["error"] = str(exc)
        finally:
            os.close(writer)

    thread = threading.Thread(target=produce, name="regex-benchmark-input", daemon=True)
    os.dup2(reader, 0)
    os.close(reader)
    try:
        thread.start()
        yield producer
    finally:
        # Closing the parent's read end releases a writer if the child failed.
        os.dup2(saved, 0)
        os.close(saved)
        thread.join(timeout=1.0)
        producer["thread_joined"] = not thread.is_alive()


def tool_hashes() -> dict:
    folder = Path(__file__).resolve().parent
    return {name: {"path": str(folder / name), "sha256": file_sha256(str(folder / name))} for name in TOOL_FILES}


def source_changes(before: dict, after: dict) -> list[dict]:
    changed = []
    for name in before:
        left, right = before[name]["manifest"], after[name]["manifest"]
        changed.extend({"source": name, "path": path, "sha256_start": left.get(path), "sha256_end": right.get(path)}
                       for path in sorted(left.keys() | right.keys()) if left.get(path) != right.get(path))
    return changed


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--zgrep", help="newly frozen Native zgrep binary; required except --self-test")
    parser.add_argument("--rg", default=RG16)
    parser.add_argument("--self-test", action="store_true", help="RG16 versus RG16, verification only, no timing")
    parser.add_argument("--verify-only", action="store_true", help="verify both groups without warmups or timing")
    parser.add_argument("--size-mib", type=int, default=4)
    parser.add_argument("--samples", type=int, default=7, help="timed samples per group, at least 5")
    parser.add_argument("--warmups", type=int, default=2)
    parser.add_argument("--cpu", type=int, default=4)
    parser.add_argument("--seed", type=int, default=20261215)
    parser.add_argument("--timeout", type=float, default=30.0)
    parser.add_argument("--case", action="append", default=[], help="repeatable substring, OR matching; recipes unchanged")
    parser.add_argument("--build-label", help="caller-supplied build description, not verification evidence")
    parser.add_argument("--zgrep-source-root", default=str(REPOSITORY))
    parser.add_argument("--rg-source-root", default="/home/passchaos/Work/ripgrep")
    parser.add_argument("--output")
    args = parser.parse_args()
    if not args.self_test and not args.zgrep:
        parser.error("provide --zgrep with the newly frozen Native executable, or use --self-test")
    if not 1 <= args.size_mib <= 64 or args.samples < 5 or args.warmups < 0 or args.cpu < 0 or not math.isfinite(args.timeout) or args.timeout <= 0:
        parser.error("size must be 1..64 MiB, samples >=5, warmups/CPU nonnegative, timeout finite and positive")
    no_timing = args.self_test or args.verify_only
    report = {"schema_version": 1, "suite_version": 1, "kind": "zgrep-regex-resource-benchmark",
              "started_at_utc": utc_now(), "self_test": args.self_test, "verify_only": no_timing,
              "seed": args.seed, "size_mib": args.size_mib, "cpu": args.cpu, "build_label": args.build_label,
              "common_args": COMMON_ARGS, "cases": [], "inputs": {}, "case_filters": args.case,
              "environment": {"python": sys.version.split()[0], "platform": sys.platform},
              "methodology": {"groups": list(GROUPS), "timing_enabled": not no_timing,
                              "verification": "all complete count cases verify before any timing; every later call rechecks oracle",
                              "samples_per_group": 0 if no_timing else args.samples, "warmups_per_group": 0 if no_timing else args.warmups,
                              "sampling": "parallel_benchmark.sample_order alternates both groups",
                              "timing": "parallel_benchmark.run includes process startup, stdin transfer and stdout capture",
                              "input": "complete fixed-size regex_resources recipes, no -m1 or output-limited workload",
                              "cache": "warm page cache, no cache eviction", "configuration": "isolated HOME/XDG/Git and CPU pinning",
                              "oracle": "regex_resources.oracle_validation; exact count stdout and exit status",
                              "baseline": "any rejected pattern/count invalidates the whole performance run",
                              "failure_bytes": "same lossless output/artifact format as regex_resources; inputs rebuild from recipes"}}
    status, before, roots, tools_before = 0, None, None, None
    artifacts = Path(str(Path(args.output).expanduser().resolve()) + ".artifacts") if args.output else Path(tempfile.gettempdir()) / "zgrep-regex-benchmark-artifacts"
    try:
        report["environment"]["allowed_cpus"] = validate_affinity([args.cpu])
        rg = executable(args.rg)
        binaries = {"rg": rg, "zgrep": rg if args.self_test else executable(args.zgrep)}
        report["executables"] = {name: {"path": binary, "sha256_start": file_sha256(binary)} for name, binary in binaries.items()}
        source = Path(args.zgrep_source_root).expanduser().resolve()
        roots = {"zgrep": source, "regexz": source.parent / "regexz", "icuz": source.parent / "icuz",
                 "ripgrep": Path(args.rg_source_root).expanduser().resolve()}
        before, tools_before = source_snapshot(roots), tool_hashes()
        report["sources_start"], report["tools_start"] = source_description(before), tools_before
        selected, recipes = scenarios(args.seed, args.size_mib)
        report["generated_cases"] = len(selected)
        if args.case:
            selected = [item for item in selected if any(value in item.case.name for value in args.case)]
            if not selected:
                raise ValueError("no cases match --case")
        with tempfile.TemporaryDirectory(prefix="zgrep-regex-resource-benchmark-") as temporary:
            root = Path(temporary)
            environment = benchmark_environment(root)
            report["versions"] = {}
            for name, binary in binaries.items():
                with pinned_verification(args.cpu):
                    result = verify_run([binary, "--version"], root, args.timeout, environment=environment)
                report["versions"][name] = describe_process(result, True, artifacts)
                if result["timed_out"] or result["returncode"] != 0:
                    raise ValueError(f"{name} --version failed")
                if name == "rg" and not result["stdout"].startswith(b"ripgrep 16."):
                    raise ValueError("--rg must be ripgrep 16")
            inputs = {}
            for item in selected:
                if item.subject in inputs:
                    continue
                recipe = recipes[item.subject]
                data = generate(recipe)
                checksum = hashlib.sha256(data).hexdigest()
                path = f"inputs/{item.subject}.dat"
                write(root, path, data)
                inputs[item.subject] = (data, input_facts(data, recipe))
                report["inputs"][item.subject] = {"recipe": recipe, "path": path, "bytes": len(data), "sha256_start": checksum}

            def invoke(item, record, group, phase, iteration, timed):
                data, facts = inputs[item.subject]
                command = [binaries[group], *COMMON_ARGS, *item.case.args]
                producer = None
                if timed:
                    if item.transport == "stdin":
                        with stdin_pipe(data) as producer:
                            result = benchmark_run(command, root, args.timeout, [args.cpu], environment)
                    else:
                        result = benchmark_run(command, root, args.timeout, [args.cpu], environment)
                else:
                    if item.transport == "stdin":
                        with stdin_pipe(data) as producer:
                            with pinned_verification(args.cpu):
                                result = verify_run(command, root, args.timeout, environment=environment)
                    else:
                        with pinned_verification(args.cpu):
                            result = verify_run(command, root, args.timeout, environment=environment)
                normalized = output_comparison(result, "bytes")
                oracle = oracle_validation(result, normalized, item, facts, recipes[item.subject])
                issues = list(oracle["issues"])
                if result["timed_out"]:
                    issues.append("child timed out")
                if not normalized["valid"]:
                    issues.extend(normalized["issues"])
                if producer is not None and (not producer["reached_eof"] or not producer["thread_joined"] or producer["error"]):
                    issues.append("stdin producer did not finish the complete input")
                sample = {**describe_process(result, True, artifacts), "iteration": iteration,
                          "input_sha256": report["inputs"][item.subject]["sha256_start"],
                          "independent_oracle": oracle, "verified": not issues, "issues": issues}
                if timed:
                    sample["seconds"] = result["seconds"]
                if producer is not None:
                    sample["stdin_producer"] = producer
                record["groups"][group][phase].append(sample)
                return sample["verified"]

            for index, item in enumerate(selected):
                record = {"name": item.case.name, "input": item.subject, "args": list(item.case.args),
                          "transport": item.transport, "patterns": list(item.patterns), "verified": True,
                          "groups": {group: {"verification": [], "warmups": [], "raw_samples": []} for group in GROUPS},
                          "verification_order": sample_order(GROUPS, 0, index), "warmup_orders": [], "sample_orders": []}
                report["cases"].append(record)
                for group in record["verification_order"]:
                    record["verified"] = invoke(item, record, group, "verification", 0, False) and record["verified"]
                if not record["verified"]:
                    status = 1
            report["verification_passed"] = status == 0
            if not no_timing and status == 0:
                aborted = False
                for index, (item, record) in enumerate(zip(selected, report["cases"])):
                    for phase, count, order_key in (("warmups", args.warmups, "warmup_orders"), ("raw_samples", args.samples, "sample_orders")):
                        for iteration in range(count):
                            order = sample_order(GROUPS, iteration, index)
                            record[order_key].append(order)
                            for group in order:
                                if not invoke(item, record, group, phase, iteration, True):
                                    record["verified"], status, aborted = False, 1, True
                                    break
                            if aborted:
                                break
                        if aborted:
                            break
                    if aborted:
                        break
                report["timing_aborted_on_failure"] = aborted
            for subject, value in report["inputs"].items():
                value["sha256_end"] = file_sha256(str(root / value["path"]))
                value["buffer_sha256_end"] = hashlib.sha256(inputs[subject][0]).hexdigest()
                value["unchanged"] = value["sha256_start"] == value["sha256_end"] == value["buffer_sha256_end"]
                if not value["unchanged"]:
                    status = 2
            report["input_integrity_verified"] = bool(report["inputs"]) and all(value["unchanged"] for value in report["inputs"].values())
    except (OSError, ValueError) as exc:
        report["error"], status = str(exc), 2
    errors = finish_metadata(report)
    if errors:
        report["binary_integrity_errors"], status = errors, 2
    if before is not None:
        try:
            after, tools_after = source_snapshot(roots), tool_hashes()
            changed = source_changes(before, after)
            report["sources_end"], report["tools_end"] = source_description(after), tools_after
            report["source_integrity_verified"] = not changed
            report["tool_integrity_verified"] = tools_before == tools_after
            if changed or not report["tool_integrity_verified"]:
                report["source_integrity_changes"], status = changed, 2
        except (OSError, ValueError) as exc:
            report["source_integrity_verified"], report["source_integrity_error"], status = False, str(exc), 2
    performance_valid = not no_timing and status == 0
    if performance_valid:
        for record in report["cases"]:
            size = report["inputs"][record["input"]]["bytes"]
            summaries = {group: summarize([value["seconds"] for value in record["groups"][group]["raw_samples"]], size) for group in GROUPS}
            reference, actual = summaries["rg"]["median_seconds"], summaries["zgrep"]["median_seconds"]
            record.update(performance=summaries, zgrep_over_rg=actual / reference, speedup_rg_over_zgrep=reference / actual,
                          negative_findings=[{"slower_percent": (actual / reference - 1) * 100}] if actual > reference else [])
    records = report["cases"]
    failures = [value["name"] for value in records if not value["verified"]]
    report.update(summary={"cases": len(records), "verified": len(records) - len(failures), "failed": len(failures),
                           "timed_samples": sum(len(value["groups"][group]["raw_samples"]) for value in records for group in GROUPS)},
                  failures=failures, performance_valid=performance_valid, success=status == 0)
    emit(report, args.output)
    return status


if __name__ == "__main__":
    raise SystemExit(main())
