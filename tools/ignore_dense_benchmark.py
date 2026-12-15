#!/usr/bin/env python3
"""Benchmark directory traversal with a rule-dense ignore file.

The corpus contains one ignore rule per file, so every traversal evaluates the
complete rule set. Counts are verified independently (each non-ignored file has
exactly one match) and both binaries must emit identical bytes. Samples
alternate executable order on a fixed CPU set; this is a warm-cache benchmark.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tempfile
import time

from benchmark import emit, executable, file_sha256, summarize, utc_now
from parallel_benchmark import (benchmark_environment, run, sample_order,
                                validate_affinity)
from regex_differential import REPOSITORY, source_description, source_snapshot

DEFAULT_RG = "/home/passchaos/Work/ripgrep/target/release/rg"


def generate(root: Path, rules: int, files: int, directories: int) -> dict:
    """One rule per file name; every fifth file is ignored by its rule."""
    corpus = root / "corpus"
    corpus.mkdir()
    lines: list[str] = []
    expected = 0
    ignored = 0
    for index in range(files):
        directory = corpus / f"d{index % directories:04d}"
        directory.mkdir(exist_ok=True)
        name = f"noise-{index:04d}.dat" if index % 5 == 0 else f"part-{index:04d}.dat"
        (directory / name).write_bytes(b"needle\n")
        if index % 5 == 0:
            ignored += 1
        else:
            expected += 1
    for index in range(rules):
        lines.append(f"noise-{index:04d}.dat\n")
    (corpus / ".ignore").write_bytes("".join(lines).encode("ascii"))
    # An empty marker keeps accidental parent rules from changing the corpus.
    (corpus / "marker.txt").write_bytes(b"marker\n")
    return {"rules": rules, "files": files, "directories": directories, "ignored_files": ignored,
            "expected_matches": expected, "corpus_bytes": files * len(b"needle\n"),
            "rule_bytes": sum(len(line) for line in lines)}


def oracle_output(environment: dict[str, str], root: Path, cpus: list[int], timeout: float,
                  args: list[str]) -> tuple[int, bytes]:
    """Use the reference binary once for exact ignore semantics, then verify
    the independent expected total below. Both subjects must match this."""
    command = [environment["rg"], *args]
    result = run(command, root, timeout, cpus, environment["env"])
    return result["returncode"], result["stdout"]


def canonical(stdout: bytes, sort: str) -> bytes:
    if sort == "path":
        return stdout
    lines = sorted(stdout.splitlines())
    return b"\n".join(lines) + (b"\n" if lines else b"")


def total_count(stdout: bytes) -> int:
    total = 0
    for line in stdout.splitlines():
        try:
            total += int(line.rsplit(b":", 1)[-1])
        except ValueError as exc:
            raise ValueError(f"expected --count-matches output, got {line!r}") from exc
    return total


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--zgrep", default="zig-out/bin/zgrep")
    parser.add_argument("--rg", default=DEFAULT_RG)
    parser.add_argument("--rules", type=int, default=2000)
    parser.add_argument("--files", type=int, default=2000)
    parser.add_argument("--dirs", type=int, default=40, help="number of leaf directories")
    parser.add_argument("--cpus", default="4,5,6,7")
    parser.add_argument("--threads", default="1,4")
    parser.add_argument("--samples", type=int, default=7)
    parser.add_argument("--warmups", type=int, default=2)
    parser.add_argument("--timeout", type=float, default=120.0)
    parser.add_argument("--workdir", default=None,
                        help="parent directory for the generated corpus")
    parser.add_argument("--build-label")
    parser.add_argument("--zgrep-source-root", default=str(REPOSITORY))
    parser.add_argument("--output")
    args = parser.parse_args()
    try:
        cpus = [int(part) for part in args.cpus.split(",") if part]
        threads = [int(part) for part in args.threads.split(",") if part]
    except ValueError:
        parser.error("--cpus and --threads must be comma-separated integers")
    if not cpus or not threads or args.samples < 5 or args.warmups < 0 or args.rules < 1 or args.files < 1 or args.dirs < 1 or args.timeout <= 0:
        parser.error("samples >= 5, warmups >= 0, rules/files >= 1, positive timeout")
    started = time.perf_counter()
    report: dict = {"schema_version": 1, "kind": "zgrep-ignore-dense-benchmark",
                    "build_label": args.build_label, "started_at_utc": utc_now()}
    completed: list[dict] = []
    status = 0
    roots = {"zgrep": Path(args.zgrep_source_root).expanduser().resolve()}
    roots.update({name: roots["zgrep"].parent / name for name in ("regexz", "icuz", "fsz")})
    sources_start = None
    try:
        rg, zgrep = executable(args.rg), executable(args.zgrep)
        report["executables"] = {"zgrep": {"path": zgrep}, "rg": {"path": rg}}
        for binary in report["executables"].values():
            binary["sha256_start"] = file_sha256(binary["path"])
        allowed = validate_affinity(cpus)
        sources_start = source_snapshot(roots)
        report["sources_start"] = source_description(sources_start)
        report["methodology"] = {
            "samples_per_executable": args.samples,
            "warmups_per_executable": args.warmups,
            "cache": "warm page cache; corpus is generated once and reused",
            "execution_order": "alternate rg/zgrep per sample and thread request",
            "timing": "wall clock including startup, traversal and output capture",
            "verification": "identical count bytes between subjects and an independent expected total",
        }
        report["environment"] = {"python": sys.version.split()[0], "platform": platform.platform(),
                                 "machine": platform.machine(), "cpus": cpus,
                                 "allowed_cpus": allowed,
                                 "load_average_start": list(os.getloadavg()) if hasattr(os, "getloadavg") else None}
        with tempfile.TemporaryDirectory(prefix="zgrep-ignore-benchmark-", dir=args.workdir) as temporary:
            root = Path(temporary)
            corpus = generate(root, args.rules, args.files, args.dirs)
            report["corpus"] = corpus
            environment = {"rg": rg, "env": benchmark_environment(root)}
            common = ["--color=never", "--no-heading", "--count-matches", "-F", "needle"]
            scenarios = [("ignored", "path", threads[0]), ("ignored", "none", threads[-1]),
                         ("no-ignore", "path", threads[0])]
            for scenario_index, (name, sort, requested) in enumerate(scenarios):
                scenario_args = [*common, f"--sort={sort}"] + (["--no-ignore"] if name == "no-ignore" else []) + ["corpus"]
                expected_total = corpus["files"] if name == "no-ignore" else corpus["expected_matches"]
                expected_rc = 0 if expected_total else 1
                reference = oracle_output(environment, root, cpus, args.timeout, scenario_args)
                reference_canonical = canonical(reference[1], sort)
                if reference[0] != expected_rc or total_count(reference[1]) != expected_total:
                    raise ValueError(f"reference output disagrees with the independent total in {name}")
                commands = {
                    "rg": [rg, f"--threads={requested}", *scenario_args],
                    "zgrep": [zgrep, f"--threads={requested}", *scenario_args],
                }
                samples: dict[str, list[float]] = {"rg": [], "zgrep": []}
                orders: list[list[str]] = []
                for iteration in range(args.warmups + args.samples):
                    order = sample_order(("rg", "zgrep"), iteration, scenario_index)
                    for subject in order:
                        result = run(commands[subject], root, args.timeout, cpus, environment["env"])
                        if result["returncode"] != expected_rc or canonical(result["stdout"], sort) != reference_canonical:
                            raise ValueError(
                                f"output mismatch in {name} threads={requested} {subject}: "
                                f"rc={result['returncode']} bytes={len(result['stdout'])}")
                        if iteration >= args.warmups:
                            samples[subject].append(result["seconds"])
                    if iteration >= args.warmups:
                        orders.append(order)
                reference_summary = summarize(samples["rg"], corpus["corpus_bytes"])
                actual_summary = summarize(samples["zgrep"], corpus["corpus_bytes"])
                completed.append({
                    "scenario": name, "sort": sort, "threads_requested": requested,
                    "args": scenario_args, "count": expected_total,
                    "count_output_sha256": hashlib.sha256(reference_canonical).hexdigest(),
                    "verified": True, "sample_orders": orders,
                    "rg": reference_summary, "zgrep": actual_summary,
                    "zgrep_over_rg": actual_summary["median_seconds"] / reference_summary["median_seconds"],
                    "speedup_rg_over_zgrep": reference_summary["median_seconds"] / actual_summary["median_seconds"],
                    "negative": actual_summary["median_seconds"] > reference_summary["median_seconds"],
                })
        report.update(scenarios=completed, success=True)
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        report.update(scenarios=completed, success=False, error=str(exc))
        status = 2
    errors = []
    for name, binary in report.get("executables", {}).items():
        try:
            binary["sha256_end"] = file_sha256(binary["path"])
            binary["unchanged"] = binary.get("sha256_start") == binary["sha256_end"]
            if not binary["unchanged"]:
                errors.append(f"{name} executable changed during the run")
        except OSError as exc:
            binary.update(sha256_end=None, unchanged=False)
            errors.append(f"cannot verify {name}: {exc}")
    report["binary_integrity_verified"] = len(report.get("executables", {})) == 2 and not errors
    if sources_start is not None:
        try:
            sources_end = source_snapshot(roots)
            report["sources_end"] = source_description(sources_end)
            report["source_integrity_verified"] = sources_start == sources_end
            if not report["source_integrity_verified"]:
                errors.append("source changed during the run")
        except (OSError, ValueError) as exc:
            report["source_integrity_verified"], errors = False, errors + [str(exc)]
    else:
        report["source_integrity_verified"] = False
    if errors:
        report["binary_integrity_errors"] = errors
        report["error"] = "; ".join(([report["error"]] if "error" in report else []) + errors)
        report["success"], status = False, 2
    report["environment"]["load_average_end"] = list(os.getloadavg()) if hasattr(os, "getloadavg") else None
    report["finished_at_utc"] = utc_now()
    report["seconds"] = time.perf_counter() - started
    emit(report, args.output)
    return status


if __name__ == "__main__":
    raise SystemExit(main())
