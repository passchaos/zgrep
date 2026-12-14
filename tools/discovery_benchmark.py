#!/usr/bin/env python3
"""Benchmark directory discovery with an independently verified count oracle.

Compare rg, the current zgrep and a required pre-discovery zgrep binary at every
thread request. All groups search the same raw bytes and emit exact per-file
counts. --verify-only performs correctness checks without duration measurements.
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
import subprocess
import sys
import tempfile

from benchmark import summarize
from differential import emit, executable, file_sha256, finish_metadata, utc_now
from parallel_benchmark import (MIB, Scenario, ascii_unit, benchmark_environment,
                                counts_sha256, integer_list, path_key, run,
                                sample_order, validate_affinity, verify_result,
                                write_repeated)
from parallel_differential import canonical_counts


SCENARIO_NAMES = ("hierarchy-small", "deep-chain", "uneven-hierarchy", "ripgrep-crates", "regexz-src")
GROUPS = ("rg", "zgrep", "before")
COMMON_ARGS = ("--color=never", "--no-heading", "-H", "--sort=none", "--no-ignore",
               "--hidden", "-a", "-E", "none", "--count-matches", "-F")
DEFAULT_RG_SOURCE = Path("/home/passchaos/Work/ripgrep")
DEFAULT_ZGREP_SOURCE = Path(__file__).resolve().parent.parent


def load_average() -> list[float] | None:
    return list(os.getloadavg()) if hasattr(os, "getloadavg") else None


def untimed_run(command: list[str], cwd: Path, timeout: float, cpus: list[int], environment: dict[str, str]) -> dict:
    """Use the same affinity contract as parallel_benchmark without a timer."""
    requested = set(cpus)

    def pin() -> None:
        os.sched_setaffinity(0, requested)
        if os.sched_getaffinity(0) != requested:
            raise RuntimeError("child CPU affinity differs from the requested CPU set")

    try:
        result = subprocess.run(command, cwd=cwd, env=environment, preexec_fn=pin,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                timeout=timeout, check=False)
        return {"seconds": None, "returncode": result.returncode, "stdout": result.stdout,
                "stderr": result.stderr, "timed_out": False}
    except subprocess.TimeoutExpired as exc:
        return {"seconds": None, "returncode": None, "stdout": exc.stdout or b"",
                "stderr": exc.stderr or b"", "timed_out": True}


def collect_versions(binaries: dict[str, str], cwd: Path, timeout: float, cpus: list[int], environment: dict) -> dict:
    # Version calls follow the existing benchmark's isolation/affinity/schema;
    # they always use the no-clock path, including a future timed benchmark.
    versions = {}
    for group, binary in binaries.items():
        command = [binary, "--version"]
        result = untimed_run(command, cwd, timeout, cpus, environment)
        versions[group] = {"command": command, "returncode": result["returncode"],
                           "stdout": result["stdout"].decode("utf-8", errors="backslashreplace"),
                           "stderr": result["stderr"].decode("utf-8", errors="backslashreplace"),
                           "timed_out": result["timed_out"]}
        if result["timed_out"] or result["returncode"] != 0:
            raise ValueError(f"{group} --version failed or timed out")
    return versions


def selected_files(root: Path, suffix: str) -> list[Path]:
    """Match raw CLI suffix globs, hidden entries included, links excluded."""
    if not root.is_dir():
        raise ValueError(f"corpus directory does not exist: {root}")
    paths = []

    def walk_error(error: OSError) -> None:
        raise error

    for folder, directories, files in os.walk(root, followlinks=False, onerror=walk_error):
        directories[:] = sorted(name for name in directories if not (Path(folder) / name).is_symlink())
        for name in sorted(files):
            path = Path(folder) / name
            if name.endswith(suffix) and not path.is_symlink() and path.is_file():
                paths.append(path)
    return sorted(paths, key=os.fsencode)


def manifest(entries: list[dict]) -> dict:
    digest = hashlib.sha256()
    for entry in entries:
        digest.update(base64.b64decode(entry["path_base64"]) + b"\0" + bytes.fromhex(entry["sha256"]))
    return {"files": len(entries), "bytes": sum(entry["bytes"] for entry in entries),
            "sha256": digest.hexdigest(), "entries": entries,
            "format": "SHA256 of lexically ordered path bytes + NUL + binary file SHA256"}


def corpus_oracle(search_root: Path, argument_root: str, suffix: str, pattern: bytes) -> tuple[Scenario, dict]:
    """Read selected files independently; never ask a search binary for expected counts."""
    entries, counts = [], {}
    for path in selected_files(search_root, suffix):
        relative = path.relative_to(search_root)
        display = argument_root.rstrip("/") + "/" + str(relative)
        data = path.read_bytes()
        # Explicit LF splitting follows ordinary line search on raw input; the
        # fixed patterns contain no LF. bytes.count is non-overlapping as rg -F.
        count = sum(line.count(pattern) for line in data.split(b"\n"))
        key = path_key(display)
        counts[key] = count
        entries.append({"path_base64": key, "bytes": len(data), "sha256": hashlib.sha256(data).hexdigest()})
    snapshot = manifest(entries)
    snapshot.update(root=str(search_root), argument_root=argument_root, suffix=suffix,
                    pattern_base64=base64.b64encode(pattern).decode("ascii"),
                    all_counts=counts, all_counts_sha256=counts_sha256(counts),
                    oracle="Python os.walk without symlinks; LF split then non-overlapping bytes.count",
                    zero_match_files=sum(value == 0 for value in counts.values()))
    emitted = {key: value for key, value in counts.items() if value}
    scenario = Scenario("", ("-g", "*" + suffix, pattern.decode("ascii")), (argument_root,),
                        snapshot["bytes"], snapshot["files"], emitted)
    return scenario, snapshot


def build_scenarios(cwd: Path, selected: tuple[str, ...], generated_files: int,
                    rg_source: Path, regexz_source: Path) -> tuple[list[Scenario], dict]:
    scenarios, snapshots = [], {}
    for name in selected:
        if name in ("ripgrep-crates", "regexz-src"):
            root = rg_source / "crates" if name == "ripgrep-crates" else regexz_source / "src"
            root = Path(os.path.abspath(root))
            suffix, pattern = (".rs" if name == "ripgrep-crates" else ".zig"), b"pub fn"
            argument = str(root)
        else:
            root, suffix, pattern, argument = cwd / name, ".txt", b"needle", name
            count = max(512, generated_files * 3 // 4) if name == "deep-chain" else generated_files
            root.mkdir()
            short_files = count - 3 if name == "uneven-hierarchy" else count
            for index in range(short_files):
                if name == "deep-chain":
                    branch = f"branch-{index % 4}"
                    depth = index % 24 + 1
                    folders = "/".join(f"level-{level:02d}" for level in range(depth))
                    filename = f"{branch}/{folders}/part-{index:05d}.txt"
                else:
                    filename = (f"branch-{index % 16:02d}/ring-{index // 16 % 4}/"
                                f"layer-{index // 64 % 4}/part-{index:05d}.txt")
                write_repeated(root / filename, 4096, ascii_unit(index, index % 17 != 0))
            if name == "uneven-hierarchy":
                for index, size in enumerate((MIB, 2 * MIB, 4 * MIB)):
                    write_repeated(root / f"branch-{index:02d}/a-large/part-{index}.txt", size, ascii_unit(index, True))
        scenario, snapshot = corpus_oracle(root, argument, suffix, pattern)
        if not scenario.files:
            raise ValueError(f"scenario has no eligible regular files: {name}")
        scenarios.append(Scenario(name, scenario.args, scenario.paths, scenario.corpus_bytes,
                                  scenario.files, scenario.expected_counts))
        snapshots[name] = snapshot
    return scenarios, snapshots


def source_snapshot(root: Path, suffixes: tuple[str, ...], names: tuple[str, ...]) -> dict:
    """Fingerprint the owning sources and build manifests, excluding build trees."""
    if not root.is_dir():
        raise ValueError(f"source directory does not exist: {root}")
    entries = []
    excluded = {".git", ".zig-cache", "zig-out", "target", ".cache", "__pycache__"}

    def walk_error(error: OSError) -> None:
        raise error

    for folder, directories, files in os.walk(root, followlinks=False, onerror=walk_error):
        directories[:] = sorted(name for name in directories if name not in excluded
                                and not (Path(folder) / name).is_symlink())
        for name in sorted(files):
            path = Path(folder) / name
            if (name in names or name.endswith(suffixes)) and not path.is_symlink() and path.is_file():
                entries.append({"path_base64": path_key(str(path.relative_to(root))),
                                "bytes": path.stat().st_size, "sha256": file_sha256(str(path))})
    entries.sort(key=lambda entry: base64.b64decode(entry["path_base64"]))
    return {"root": str(root), **manifest(entries)}


def sources(zgrep_source: Path, rg_source: Path, regexz_source: Path) -> dict:
    snapshots = {"zgrep": source_snapshot(zgrep_source, (".zig",), ("build.zig.zon",)),
                 "regexz": source_snapshot(regexz_source, (".zig",), ("build.zig.zon",)),
                 "icuz": source_snapshot(zgrep_source.parent / "icuz", (".zig",), ("build.zig.zon",)),
                 "fsz": source_snapshot(zgrep_source.parent / "fsz", (".zig",), ("build.zig.zon",)),
                 "rg": source_snapshot(rg_source, (".rs",), ("Cargo.toml", "Cargo.lock"))}
    tool_root = Path(__file__).resolve().parent
    entries = [{"path_base64": path_key(name), "bytes": (tool_root / name).stat().st_size,
                "sha256": file_sha256(str(tool_root / name))} for name in
               ("benchmark.py", "differential.py", "discovery_benchmark.py", "parallel_benchmark.py", "parallel_differential.py")]
    snapshots["tools"] = {"root": str(tool_root), **manifest(entries)}
    return snapshots


def verified_record(result: dict, scenario: Scenario, measured: bool) -> dict:
    record = verify_result(result, scenario)
    if not measured:
        record.pop("seconds", None)
    record.update(stdout_base64=base64.b64encode(result["stdout"]).decode("ascii"),
                  stderr_base64=base64.b64encode(result["stderr"]).decode("ascii"))
    try:
        record["counts"] = canonical_counts(result["stdout"])
    except ValueError:
        pass  # verify_result already retains the parse failure and raw output.
    return record


def compare(scenario: Scenario, threads: int, binaries: dict[str, str], cwd: Path, environment: dict,
            cpus: list[int], timeout: float, samples: int, warmups: int, offset: int,
            verify_only: bool, report: dict) -> None:
    commands = {group: [binaries[group], *COMMON_ARGS, f"-j{threads}", *scenario.args, *scenario.paths]
                for group in GROUPS}
    report.update(threads_requested=threads, commands=commands, verified=False,
                  expected_returncode=scenario.expected_returncode, load_average_start=load_average(),
                  groups={group: {"verification": [], "warmups": [], "raw_samples": []} for group in GROUPS},
                  verification_order=sample_order(GROUPS, 0, offset), warmup_orders=[], sample_orders=[],
                  negative_findings=[])

    def invoke(group: str, phase: str, iteration: int, measured: bool) -> None:
        host_load = load_average()
        execute = run if measured else untimed_run
        result = execute(commands[group], cwd, timeout, cpus, environment)
        record = verified_record(result, scenario, measured)
        record.update(iteration=iteration, load_average_before=host_load)
        report["groups"][group][phase].append(record)
        if not record["verified"]:
            raise ValueError(f"count/exit verification failed: {scenario.name}, j{threads}, {group}, "
                             f"{phase} {iteration}: {'; '.join(record['issues'])}")

    for group in report["verification_order"]:
        invoke(group, "verification", 0, False)
    if verify_only:
        report.update(verified=True, load_average_end=load_average(), timed=False)
        return
    for iteration in range(warmups):
        order = sample_order(GROUPS, iteration, offset)
        report["warmup_orders"].append(order)
        for group in order:
            invoke(group, "warmups", iteration, False)
    for iteration in range(samples):
        order = sample_order(GROUPS, iteration, offset)
        report["sample_orders"].append(order)
        for group in order:
            invoke(group, "raw_samples", iteration, True)
    for group in GROUPS:
        report[group] = summarize([record["seconds"] for record in report["groups"][group]["raw_samples"]], scenario.corpus_bytes)
    current = report["zgrep"]["median_seconds"]
    for reference in ("rg", "before"):
        baseline = report[reference]["median_seconds"]
        report[f"zgrep_over_{reference}"] = current / baseline
        report[f"speedup_{reference}_over_zgrep"] = baseline / current
        if current > baseline:
            report["negative_findings"].append({"comparison": f"zgrep-jN versus {reference}-jN",
                                                "slower_percent": (current / baseline - 1) * 100})
    report.update(verified=True, timed=True, load_average_end=load_average())


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--zgrep", default="zig-out/bin/zgrep")
    parser.add_argument("--rg", default="/home/passchaos/Work/ripgrep/target/release/rg")
    parser.add_argument("--before", default="/tmp/zgrep-before-discovery", help="required preserved baseline binary")
    parser.add_argument("--rg-source", type=Path, default=DEFAULT_RG_SOURCE)
    parser.add_argument("--zgrep-source", type=Path, default=DEFAULT_ZGREP_SOURCE)
    parser.add_argument("--regexz-source", type=Path, default=Path("/home/passchaos/project-z/regexz"))
    parser.add_argument("--threads", type=integer_list, default=[1, 2, 4, 0])
    parser.add_argument("--cpus", type=integer_list, default=[4, 5, 6, 7])
    parser.add_argument("--samples", type=int, default=7, help="timed samples per group; at least five")
    parser.add_argument("--warmups", type=int, default=1)
    parser.add_argument("--generated-files", type=int, default=1024, help="512 through 1500; deep-chain uses 75%%, at least 512")
    parser.add_argument("--timeout", type=float, default=120)
    parser.add_argument("--build-label", help="current zgrep compiler/optimization/target and source description")
    parser.add_argument("--before-build-label", default="preserved zgrep 30b118b before discovery; supplied provenance")
    parser.add_argument("--rg-build-label", help="reference compiler/optimization/target description")
    parser.add_argument("--verify-only", action="store_true", help="verify all three groups without timers, warmups or samples")
    parser.add_argument("--scenario", action="append", default=[], help="scenario-name substring; repeatable")
    parser.add_argument("--output")
    args = parser.parse_args()
    if args.samples < 5:
        parser.error("--samples must be at least five")
    if args.warmups < 0 or not math.isfinite(args.timeout) or args.timeout <= 0:
        parser.error("--warmups must be nonnegative and --timeout finite and positive")
    if not 512 <= args.generated_files <= 1500:
        parser.error("--generated-files must be between 512 and 1500")
    if not args.verify_only and not args.build_label:
        parser.error("--build-label is required for timed benchmarks")
    selected = tuple(name for name in SCENARIO_NAMES if not args.scenario or any(text in name for text in args.scenario))
    if not selected:
        parser.error("no scenario names match --scenario")
    report = {"schema_version": 1, "kind": "zgrep-discovery-benchmark", "started_at_utc": utc_now(),
              "verify_only": args.verify_only, "scenarios": [], "negative_findings": [],
              "source_integrity_verified": False, "corpus_integrity_verified": False,
              "build_labels": {"zgrep": args.build_label, "before": args.before_build_label, "rg": args.rg_build_label},
              "methodology": {"groups": list(GROUPS), "threads_requested": args.threads,
                              "timed_samples_per_group": 0 if args.verify_only else args.samples,
                              "warmups_per_group": 0 if args.verify_only else args.warmups,
                              "execution_order": "six rotating/reversing three-group permutations for every thread request including j1",
                              "oracle": "independent raw-byte LF split/bytes.count; full zero/nonzero oracle retained",
                              "cache": "warm page cache; no eviction; oracle/setup excluded from samples",
                              "timing": "none" if args.verify_only else "process wall time including startup, affinity setup and output capture",
                              "common_workload": "no-ignore, hidden, binary-as-text, raw encoding, suffix glob, fixed match counts",
                              "counts_path_format": "base64 of the exact displayed path bytes",
                              "ratio": "zgrep_over_rg/before lower is faster; speedup fields higher is faster"},
              "environment": {"python": sys.version.split()[0], "platform": platform.platform(), "machine": platform.machine(),
                              "child_cpus": args.cpus, "load_average_start": load_average(),
                              "configuration": "isolated HOME/XDG/Git; RIPGREP_THREADS and config removed"}}
    status = 2
    source_start, source_roots = None, None
    try:
        try:
            before = executable(args.before)
        except ValueError as exc:
            raise ValueError(f"--before baseline is required: {exc}") from exc
        binaries = {"rg": executable(args.rg), "zgrep": executable(args.zgrep), "before": before}
        report["reference_selfcheck"] = len(set(binaries.values())) == 1
        report["environment"]["allowed_cpus"] = validate_affinity(args.cpus)
        report["executables"] = {group: {"path": binary, "sha256_start": file_sha256(binary)} for group, binary in binaries.items()}
        source_roots = tuple(Path(os.path.abspath(path.expanduser())) for path in (args.zgrep_source, args.rg_source, args.regexz_source))
        source_start = sources(*source_roots)
        report["sources_start"] = source_start
        with tempfile.TemporaryDirectory(prefix="zgrep-discovery-benchmark-") as temporary:
            cwd = Path(temporary)
            environment = benchmark_environment(cwd)
            report["versions"] = collect_versions(binaries, cwd, args.timeout, args.cpus, environment)
            scenarios, snapshots = build_scenarios(cwd, selected, args.generated_files, source_roots[1], source_roots[2])
            report.update(corpus=snapshots, common_args=list(COMMON_ARGS))
            for scenario_index, scenario in enumerate(scenarios):
                entry = {"name": scenario.name, "args": list(scenario.args), "paths": list(scenario.paths),
                         "corpus_bytes": scenario.corpus_bytes, "files": scenario.files,
                         "expected_counts": scenario.expected_counts, "expected_counts_sha256": counts_sha256(scenario.expected_counts),
                         "expected_returncode": scenario.expected_returncode, "total_matches": sum(scenario.expected_counts.values()),
                         "comparisons": []}
                report["scenarios"].append(entry)
                for thread_index, threads in enumerate(args.threads):
                    comparison = {}
                    entry["comparisons"].append(comparison)
                    compare(scenario, threads, binaries, cwd, environment, args.cpus, args.timeout, args.samples,
                            args.warmups, scenario_index + thread_index, args.verify_only, comparison)
                    report["negative_findings"].extend({"scenario": scenario.name, "threads_requested": threads, **finding}
                                                       for finding in comparison["negative_findings"])
            # Real sources and generated corpus must stay byte-identical during
            # every call. Re-reading them after sampling is outside the timer.
            report["corpus_end"] = {}
            for scenario in scenarios:
                start = snapshots[scenario.name]
                _, end = corpus_oracle(Path(start["root"]), start["argument_root"], start["suffix"],
                                       base64.b64decode(start["pattern_base64"]))
                report["corpus_end"][scenario.name] = {"files": end["files"], "bytes": end["bytes"], "sha256": end["sha256"],
                                                      "unchanged": end["entries"] == start["entries"]}
                if not report["corpus_end"][scenario.name]["unchanged"]:
                    raise ValueError(f"corpus changed during the run: {scenario.name}")
            report["corpus_integrity_verified"] = True
        report["success"], status = True, 0
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        report.update(success=False, error=str(exc))
    integrity_errors = finish_metadata(report)
    report["binary_integrity_verified"] = len(report.get("executables", {})) == 3 and not integrity_errors
    if source_start is not None:
        try:
            source_end = sources(*source_roots)
            report["sources_end"] = {group: {"root": value["root"], "sha256": value["sha256"], "files": value["files"],
                                            "unchanged": value["entries"] == source_start[group]["entries"]}
                                     for group, value in source_end.items()}
            report["source_integrity_verified"] = all(value["unchanged"] for value in report["sources_end"].values())
            integrity_errors.extend(f"source manifest changed during the run: {group}"
                                    for group, value in report["sources_end"].items() if not value["unchanged"])
        except (OSError, ValueError) as exc:
            integrity_errors.append(f"cannot verify ending source manifests: {exc}")
    if integrity_errors:
        report.update(success=False, integrity_errors=integrity_errors)
        report["error"] = "; ".join(([report["error"]] if "error" in report else []) + integrity_errors)
        status = 2
    report["environment"]["load_average_end"] = load_average()
    comparisons = [value for scenario in report["scenarios"] for value in scenario["comparisons"]]
    report["summary"] = {"comparisons": len(comparisons), "verified": sum(value["verified"] for value in comparisons),
                         "timed": sum(value.get("timed", False) for value in comparisons),
                         "negative_findings": len(report["negative_findings"])}
    emit(report, args.output)
    return status


if __name__ == "__main__":
    raise SystemExit(main())
