#!/usr/bin/env python3
"""Measure parallel zgrep and ripgrep with verified per-file match counts.

All child processes use the same CPU set and isolated configuration. Each
thread request compares rg-jN, zgrep-jN and a nearby zgrep-j1 baseline. Samples
rotate and reverse execution order; j1 reuses the zgrep sample as its baseline.
This is a warm-cache process benchmark, including startup and output capture.
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import json
import math
import os
from pathlib import Path
import platform
import re
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass

from benchmark import summarize
from differential import (emit, executable, file_sha256, finish_metadata,
                          isolated_environment, utc_now)
from parallel_differential import canonical_counts


MIB = 1024 * 1024
ZGREP_DEFAULT_THREADS_CAP = 12
SCENARIO_NAMES = ("many-small", "many-large", "regex", "utf16-encoding", "uneven")
COMMON_ARGS = ("--color=never", "--no-heading", "-H", "--sort=none", "--count-matches")


@dataclass(frozen=True)
class Scenario:
    name: str
    args: tuple[str, ...]
    paths: tuple[str, ...]
    corpus_bytes: int
    files: int
    expected_counts: dict[str, int]

    @property
    def expected_returncode(self) -> int:
        return 0 if self.expected_counts else 1


def integer_list(value: str) -> list[int]:
    """Parse a nonempty, deduplicated list of nonnegative integers."""
    try:
        values = list(dict.fromkeys(int(part) for part in value.split(",")))
    except ValueError as exc:
        raise argparse.ArgumentTypeError("use comma-separated nonnegative integers") from exc
    if not values or min(values) < 0:
        raise argparse.ArgumentTypeError("use comma-separated nonnegative integers")
    return values


def validate_affinity(cpus: list[int]) -> list[int]:
    if not hasattr(os, "sched_setaffinity") or not hasattr(os, "sched_getaffinity"):
        raise ValueError("--cpus requires Linux CPU affinity support")
    allowed = sorted(os.sched_getaffinity(0))
    unavailable = sorted(set(cpus) - set(allowed))
    if unavailable:
        raise ValueError(f"requested CPUs {unavailable} are outside the allowed CPU set {allowed}")
    return allowed


def benchmark_environment(root: Path) -> dict[str, str]:
    environment = isolated_environment(root)
    for name in ("RIPGREP_THREADS", "RIPGREP_CONFIG_PATH", "RIPGREP_CONFIG"):
        environment.pop(name, None)
    # Keep every XDG lookup in the temporary tree, including system fallbacks.
    for variable, folder in (("XDG_CACHE_HOME", "cache"), ("XDG_DATA_HOME", "data"),
                             ("XDG_STATE_HOME", "state"), ("XDG_RUNTIME_DIR", "runtime"),
                             ("XDG_CONFIG_DIRS", "config-dirs"), ("XDG_DATA_DIRS", "data-dirs")):
        directory = root / "isolated" / folder
        directory.mkdir(parents=True, exist_ok=True)
        directory.chmod(0o700)
        environment[variable] = str(directory)
    return environment


def write_repeated(path: Path, size: int, unit: bytes, prefix: bytes = b"") -> str:
    """Write an exact-size fixture using at most one MiB per parent buffer."""
    if not unit or size < len(prefix) or len(unit) > MIB:
        raise ValueError("invalid repeated fixture size or unit")
    path.parent.mkdir(parents=True, exist_ok=True)
    repetitions = max(1, MIB // len(unit))
    chunk = unit * repetitions
    digest = hashlib.sha256()
    remaining = size - len(prefix)
    with path.open("wb") as stream:
        stream.write(prefix)
        digest.update(prefix)
        while remaining:
            data = chunk if remaining >= len(chunk) else chunk[:remaining]
            stream.write(data)
            digest.update(data)
            remaining -= len(data)
    return digest.hexdigest()


def ascii_unit(file_index: int, with_needle: bool) -> bytes:
    rows = []
    for row in range(64):
        marker = "needle" if with_needle and row % 16 == 0 else "ordinary"
        text = (f"file{file_index:05d} row{row:05d} token{row:06d} alpha beta "
                f"{marker} gamma token{file_index:06d} delta epsilon")
        encoded = text.encode("ascii")
        if len(encoded) > 127:
            raise ValueError("ASCII fixture row exceeds its fixed width")
        rows.append(encoded.ljust(127, b" ") + b"\n")
    return b"".join(rows)


def repeated_count(unit: bytes, size: int, pattern: bytes, *, regex: bool = False) -> int:
    """Count the known fixture pattern without reading the completed file."""
    whole, tail = divmod(size, len(unit))
    if regex:
        count = lambda data: len(re.findall(pattern, data))
    else:
        count = lambda data: data.count(pattern)
    return whole * count(unit) + count(unit[:tail])


def path_key(path: str) -> str:
    return base64.b64encode(os.fsencode(path)).decode("ascii")


def counts_sha256(counts: dict[str, int]) -> str:
    encoded = json.dumps(counts, sort_keys=True, separators=(",", ":")).encode("ascii")
    return hashlib.sha256(encoded).hexdigest()


def build_corpus(root: Path, *, small_files: int = 1024, small_file_bytes: int = 8192,
                 large_files: int = 16, large_file_bytes: int = 4 * MIB,
                 encoding_files: int = 8, encoding_file_bytes: int = 4 * MIB,
                 uneven_large_files: int = 3,
                 selected: tuple[str, ...] = SCENARIO_NAMES) -> tuple[list[Scenario], dict]:
    """Generate selected workloads and independent expected per-file counts."""
    if not selected or any(name not in SCENARIO_NAMES for name in selected):
        raise ValueError("select at least one known scenario")
    if min(small_files, small_file_bytes, large_files, large_file_bytes,
           encoding_files, uneven_large_files) < 1:
        raise ValueError("corpus sizes and file counts must be positive")
    if encoding_file_bytes < 4 or encoding_file_bytes % 2:
        raise ValueError("UTF-16 file size must be even and at least four bytes")
    metadata: dict[str, dict] = {}
    counts: dict[str, dict[str, int]] = {}
    needs = set(selected)

    def ascii_files(folder: str, specifications: list[tuple[str, int, int, bool]]) -> None:
        digest = hashlib.sha256()
        totals = {"fixed": {}, "regex": {}}
        size = 0
        for filename, target, index, with_needle in specifications:
            name = f"{folder}/{filename}"
            unit = ascii_unit(index, with_needle)
            file_digest = write_repeated(root / name, target, unit)
            digest.update(os.fsencode(name) + b"\0" + bytes.fromhex(file_digest))
            size += target
            key = path_key(name)
            for kind, pattern in (("fixed", b"needle"), ("regex", b"token[0-9]+")):
                count = repeated_count(unit, target, pattern, regex=kind == "regex")
                if count:
                    totals[kind][key] = count
        metadata[folder] = {"files": len(specifications), "bytes": size,
                            "manifest_sha256": digest.hexdigest()}
        counts[folder] = totals["fixed"]
        if folder == "many-large":
            counts["regex"] = totals["regex"]

    if "many-small" in needs:
        ascii_files("many-small", [(f"part-{index:05d}.txt", small_file_bytes, index,
                                    index % 17 != 0) for index in range(small_files)])
    if needs & {"many-large", "regex"}:
        ascii_files("many-large", [(f"part-{index:05d}.txt", large_file_bytes, index, True)
                                   for index in range(large_files)])
    if "uneven" in needs:
        # Large files appear early in lexical order and small files are numerous.
        specifications = [(f"a-large-{index:05d}.txt", large_file_bytes, index, True)
                          for index in range(uneven_large_files)]
        specifications += [(f"z-small-{index:05d}.txt", small_file_bytes, index,
                            index % 17 != 0) for index in range(small_files)]
        ascii_files("uneven", specifications)
    if "utf16-encoding" in needs:
        folder, digest, expected = "utf16-encoding", hashlib.sha256(), {}
        for index in range(encoding_files):
            endian = "le" if index % 2 == 0 else "be"
            codec = f"utf-16-{endian}"
            prefix = b"\xff\xfe" if endian == "le" else b"\xfe\xff"
            text = f"file{index:05d} 猫 alpha beta 猫 gamma token{index:06d}"
            if len(text) > 127:
                raise ValueError("UTF-16 fixture row exceeds its fixed width")
            text = text.ljust(127) + "\n"
            unit = text.encode(codec)
            name = f"{folder}/part-{index:05d}-{endian}.txt"
            file_digest = write_repeated(root / name, encoding_file_bytes, unit, prefix)
            digest.update(os.fsencode(name) + b"\0" + bytes.fromhex(file_digest))
            whole, tail = divmod(encoding_file_bytes - len(prefix), len(unit))
            count = whole * text.count("猫") + unit[:tail].decode(codec).count("猫")
            if count:
                expected[path_key(name)] = count
        metadata[folder] = {"files": encoding_files, "bytes": encoding_files * encoding_file_bytes,
                            "bytes_per_file": encoding_file_bytes, "encoding": "BOM-selected UTF-16LE/BE",
                            "manifest_sha256": digest.hexdigest()}
        counts[folder] = expected
    for folder in ("many-small", "many-large"):
        if folder in metadata:
            metadata[folder]["bytes_per_file"] = small_file_bytes if folder == "many-small" else large_file_bytes
    if "uneven" in metadata:
        metadata["uneven"].update(large_files=uneven_large_files, large_file_bytes=large_file_bytes,
                                  small_files=small_files, small_file_bytes=small_file_bytes)
    scenarios = []
    for name in SCENARIO_NAMES:
        if name not in needs:
            continue
        folder = "many-large" if name == "regex" else name
        query = ("token[0-9]+",) if name == "regex" else ("-F", "猫" if name == "utf16-encoding" else "needle")
        scenarios.append(Scenario(name, query, (folder,), metadata[folder]["bytes"],
                                  metadata[folder]["files"], counts[name]))
    metadata["manifest_format"] = "SHA256 of relative path + NUL + binary SHA256 for each file in generation order"
    metadata["generated_bytes"] = sum(value["bytes"] for value in metadata.values() if isinstance(value, dict))
    return scenarios, metadata


def run(command: list[str], root: Path, timeout: float, cpus: list[int],
        environment: dict[str, str]) -> dict:
    requested = set(cpus)

    def pin() -> None:
        os.sched_setaffinity(0, requested)
        if os.sched_getaffinity(0) != requested:
            raise RuntimeError("child CPU affinity differs from the requested CPU set")

    started = time.perf_counter_ns()
    try:
        result = subprocess.run(command, cwd=root, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                check=False, timeout=timeout, preexec_fn=pin, env=environment)
        returncode, stdout, stderr, timed_out = result.returncode, result.stdout, result.stderr, False
    except subprocess.TimeoutExpired as exc:
        returncode, stdout, stderr, timed_out = None, exc.stdout or b"", exc.stderr or b"", True
    return {"seconds": (time.perf_counter_ns() - started) / 1_000_000_000,
            "returncode": returncode, "stdout": stdout, "stderr": stderr, "timed_out": timed_out}


def collect_versions(binaries: dict[str, str], root: Path, timeout: float, cpus: list[int],
                     environment: dict[str, str]) -> dict:
    """Capture version metadata under search isolation, outside timed samples."""
    versions = {}
    for name, binary in binaries.items():
        command = [binary, "--version"]
        result = run(command, root, timeout, cpus, environment)
        versions[name] = {"command": command, "returncode": result["returncode"],
                          "stdout": result["stdout"].decode("utf-8", errors="backslashreplace"),
                          "stderr": result["stderr"].decode("utf-8", errors="backslashreplace"),
                          "timed_out": result["timed_out"]}
    return versions


def verify_result(result: dict, scenario: Scenario) -> dict:
    record = {key: result[key] for key in ("seconds", "returncode", "timed_out")}
    record["stdout_sha256"] = hashlib.sha256(result["stdout"]).hexdigest()
    record["stdout_bytes"] = len(result["stdout"])
    record["stderr"] = result["stderr"].decode("utf-8", errors="backslashreplace")
    issues = []
    if result["timed_out"]:
        issues.append("invocation timed out")
    if result["returncode"] != scenario.expected_returncode:
        issues.append(f"exit status {result['returncode']} differs from expected {scenario.expected_returncode}")
    try:
        actual = canonical_counts(result["stdout"])
        record.update(counts_sha256=counts_sha256(actual), matching_files=len(actual),
                      total_matches=sum(actual.values()))
        if actual != scenario.expected_counts:
            issues.append("per-file match counts differ from the generated fixture")
            record["count_differences"] = {
                "missing": {key: value for key, value in scenario.expected_counts.items() if key not in actual},
                "unexpected": {key: value for key, value in actual.items() if key not in scenario.expected_counts},
                "wrong": {key: {"expected": scenario.expected_counts[key], "actual": value}
                          for key, value in actual.items()
                          if key in scenario.expected_counts and value != scenario.expected_counts[key]}}
    except ValueError as exc:
        issues.append(str(exc))
        record["invalid_stdout_base64"] = base64.b64encode(result["stdout"]).decode("ascii")
    record.update(verified=not issues, issues=issues)
    return record


def sample_order(groups: tuple[str, ...], iteration: int, offset: int = 0) -> list[str]:
    if len(groups) == 2:
        return list(groups if (iteration + offset) % 2 == 0 else groups[::-1])
    if len(groups) != 3:
        raise ValueError("sampling requires two or three execution groups")
    permutations = ((0, 1, 2), (2, 1, 0), (1, 2, 0), (0, 2, 1), (2, 0, 1), (1, 0, 2))
    return [groups[index] for index in permutations[(iteration + offset) % len(permutations)]]


def benchmark_comparison(scenario: Scenario, threads: int, binaries: dict[str, str], root: Path,
                         environment: dict[str, str], cpus: list[int], timeout: float,
                         samples: int, warmups: int, offset: int, report: dict) -> None:
    groups = ("rg", "zgrep") if threads == 1 else ("rg", "zgrep", "zgrep_j1")
    commands = {group: [binaries["rg" if group == "rg" else "zgrep"], *COMMON_ARGS,
                        f"-j{1 if group == 'zgrep_j1' else threads}", *scenario.args, *scenario.paths]
                for group in groups}
    report.update(threads_requested=threads, commands=commands, baseline_reuses_zgrep=threads == 1,
                  expected_returncode=scenario.expected_returncode, verified=False,
                  groups={group: {"verification": [], "warmups": [], "raw_samples": []} for group in groups},
                  warmup_orders=[], sample_orders=[])

    def invoke(group: str, phase: str, iteration: int) -> None:
        record = verify_result(run(commands[group], root, timeout, cpus, environment), scenario)
        record["iteration"] = iteration
        report["groups"][group][phase].append(record)
        if not record["verified"]:
            raise ValueError(f"count verification failed: {scenario.name}, j{threads}, {group}, "
                             f"{phase} {iteration}: {'; '.join(record['issues'])}")

    for group in sample_order(groups, 0, offset):
        invoke(group, "verification", 0)
    for iteration in range(warmups):
        order = sample_order(groups, iteration, offset)
        report["warmup_orders"].append(order)
        for group in order:
            invoke(group, "warmups", iteration)
    for iteration in range(samples):
        order = sample_order(groups, iteration, offset)
        report["sample_orders"].append(order)
        for group in order:
            invoke(group, "raw_samples", iteration)
    for group in groups:
        report[group] = summarize([sample["seconds"] for sample in report["groups"][group]["raw_samples"]],
                                  scenario.corpus_bytes)
        report[group]["sample_group"] = group
    if threads == 1:
        report["zgrep_j1"] = dict(report["zgrep"])
    reference, actual, baseline = (report[group]["median_seconds"] for group in ("rg", "zgrep", "zgrep_j1"))
    report.update(verified=True, zgrep_over_rg=actual / reference,
                  speedup_rg_over_zgrep=reference / actual,
                  zgrep_over_zgrep_j1=actual / baseline,
                  speedup_zgrep_j1_over_zgrep=baseline / actual, negative_findings=[])
    if actual > reference:
        report["negative_findings"].append({"comparison": "zgrep-jN versus rg-jN",
                                            "slower_percent": (actual / reference - 1) * 100})
    if threads != 1 and actual > baseline:
        report["negative_findings"].append({"comparison": "zgrep-jN versus zgrep-j1",
                                            "slower_percent": (actual / baseline - 1) * 100})


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--zgrep", default="zig-out/bin/zgrep", help="zgrep executable")
    parser.add_argument("--rg", default="rg", help="ripgrep executable")
    parser.add_argument("--threads", type=integer_list, default=[1, 2, 4, 0], help="thread requests, default 1,2,4,0")
    parser.add_argument("--cpus", type=integer_list, default=[4, 5, 6, 7], help="CPU set for every child, default 4,5,6,7")
    parser.add_argument("--samples", type=int, default=7, help="timed samples per group, at least five")
    parser.add_argument("--warmups", type=int, default=1, help="verified untimed warmups per group, at least zero")
    parser.add_argument("--timeout", type=float, default=120.0)
    parser.add_argument("--build-label", help="caller-supplied compiler, optimization and build description")
    parser.add_argument("--output", help="also write the JSON report to this path")
    parser.add_argument("--scenario", action="append", default=[], help="select names containing this text; repeatable")
    parser.add_argument("--small-files", type=int, default=1024)
    parser.add_argument("--small-file-bytes", type=int, default=8192)
    parser.add_argument("--large-files", type=int, default=16)
    parser.add_argument("--large-file-bytes", type=int, default=4 * MIB)
    parser.add_argument("--encoding-files", type=int, default=8)
    parser.add_argument("--encoding-file-bytes", type=int, default=4 * MIB)
    parser.add_argument("--uneven-large-files", type=int, default=3)
    args = parser.parse_args()
    if args.samples < 5:
        parser.error("--samples must be at least five")
    if args.warmups < 0 or not math.isfinite(args.timeout) or args.timeout <= 0:
        parser.error("--warmups must be nonnegative and --timeout finite and positive")
    if min(args.small_files, args.small_file_bytes, args.large_files, args.large_file_bytes,
           args.encoding_files, args.uneven_large_files) < 1:
        parser.error("corpus sizes and file counts must be positive")
    if args.encoding_file_bytes < 4 or args.encoding_file_bytes % 2:
        parser.error("--encoding-file-bytes must be even and at least four")
    selected = tuple(name for name in SCENARIO_NAMES if not args.scenario or
                     any(text in name for text in args.scenario))
    if not selected:
        parser.error("no scenario names match --scenario")
    started = time.perf_counter()
    report = {"schema_version": 1, "kind": "zgrep-parallel-benchmark", "build_label": args.build_label,
              "started_at_utc": utc_now(), "scenarios": [], "negative_findings": [],
              "methodology": {"threads_requested": args.threads, "timed_samples_per_group": args.samples,
                              "warmups_per_group": args.warmups,
                              "reference_j0_heuristic": "min(available_parallelism(), 12); RIPGREP_THREADS removed",
                              "reference_j0_heuristic_cap": ZGREP_DEFAULT_THREADS_CAP,
                              "affinity_default_thread_upper_bound": min(len(args.cpus), ZGREP_DEFAULT_THREADS_CAP),
                              "execution_order": "six rotating/reversing three-group permutations; two-group alternation for j1",
                              "baseline": "zgrep-j1 sampled beside each thread request; j1 reuses zgrep samples",
                              "cache": "warm page cache; no cache eviction",
                              "timing": "process wall time including startup, affinity setup and output capture",
                              "version_checks": "one --version call per binary with search isolation and affinity; excluded from timed samples",
                              "verification": "exact exit status and canonical per-file counts from generated fixtures on every search call",
                              "counts_path_format": "base64 of relative path bytes",
                              "ratio": "zgrep_over_rg and zgrep_over_zgrep_j1: lower is faster; speedup fields: higher is faster"},
              "environment": {"python": sys.version.split()[0], "platform": platform.platform(),
                              "machine": platform.machine(), "child_cpus": args.cpus,
                              "load_average_start": list(os.getloadavg()) if hasattr(os, "getloadavg") else None,
                              "configuration": "isolated HOME/XDG and global/system Git config; RIPGREP_THREADS and config variables removed"}}
    status = 2
    try:
        report["environment"]["allowed_cpus"] = validate_affinity(args.cpus)
        binaries = {"zgrep": executable(args.zgrep), "rg": executable(args.rg)}
        report["executables"] = {name: {"path": path, "sha256_start": file_sha256(path)}
                                 for name, path in binaries.items()}
        with tempfile.TemporaryDirectory(prefix="zgrep-parallel-benchmark-") as temporary:
            root = Path(temporary)
            environment = benchmark_environment(root)
            report["versions"] = collect_versions(binaries, root, args.timeout, args.cpus, environment)
            scenarios, corpus = build_corpus(root, small_files=args.small_files,
                                             small_file_bytes=args.small_file_bytes,
                                             large_files=args.large_files, large_file_bytes=args.large_file_bytes,
                                             encoding_files=args.encoding_files, encoding_file_bytes=args.encoding_file_bytes,
                                             uneven_large_files=args.uneven_large_files, selected=selected)
            report.update(corpus=corpus, common_args=list(COMMON_ARGS))
            for scenario_index, scenario in enumerate(scenarios):
                entry = {"name": scenario.name, "args": list(scenario.args), "paths": list(scenario.paths),
                         "corpus_bytes": scenario.corpus_bytes, "files": scenario.files,
                         "expected_returncode": scenario.expected_returncode,
                         "expected_counts": scenario.expected_counts,
                         "expected_counts_sha256": counts_sha256(scenario.expected_counts),
                         "total_matches": sum(scenario.expected_counts.values()), "comparisons": []}
                report["scenarios"].append(entry)
                for thread_index, threads in enumerate(args.threads):
                    comparison: dict = {}
                    entry["comparisons"].append(comparison)
                    benchmark_comparison(scenario, threads, binaries, root, environment, args.cpus,
                                         args.timeout, args.samples, args.warmups,
                                         scenario_index + thread_index, comparison)
                    report["negative_findings"].extend({"scenario": scenario.name, "threads_requested": threads, **finding}
                                                       for finding in comparison["negative_findings"])
        report["success"] = True
        status = 0
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        report.update(success=False, error=str(exc))
    integrity_errors = finish_metadata(report)
    if integrity_errors:
        report.update(success=False, binary_integrity_errors=integrity_errors)
        report["error"] = "; ".join(([report["error"]] if "error" in report else []) + integrity_errors)
        status = 2
    report["environment"]["load_average_end"] = list(os.getloadavg()) if hasattr(os, "getloadavg") else None
    report["seconds"] = time.perf_counter() - started
    emit(report, args.output)
    return status


if __name__ == "__main__":
    raise SystemExit(main())
