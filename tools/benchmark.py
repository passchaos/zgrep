#!/usr/bin/env python3
"""Measure zgrep and ripgrep on generated, reproducible search workloads.

Each timed invocation must produce identical count output and exit status.
Samples alternate executable order; results include every sample and medians.
This is a warm-cache process-level benchmark, including executable startup.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import shutil
import statistics
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass
from datetime import datetime, timezone


@dataclass(frozen=True)
class Scenario:
    name: str
    args: tuple[str, ...]
    paths: tuple[str, ...]
    corpus_bytes: int


def executable(value: str) -> str:
    found = shutil.which(value)
    if found:
        return str(Path(found).resolve())
    path = Path(value).expanduser().resolve()
    if path.is_file() and os.access(path, os.X_OK):
        return str(path)
    raise ValueError(f"executable not found or not executable: {value}")


def utc_now() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="microseconds").replace("+00:00", "Z")


def file_sha256(path: str) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def finish_metadata(report: dict) -> list[str]:
    errors = []
    binaries = report.get("executables", {})
    for name, binary in binaries.items():
        try:
            binary["sha256_end"] = file_sha256(binary["path"])
            binary["unchanged"] = binary.get("sha256_start") == binary["sha256_end"]
            if not binary["unchanged"]:
                errors.append(f"{name} executable changed during the run: {binary['path']}")
        except OSError as exc:
            binary.update(sha256_end=None, unchanged=False, hash_error=str(exc))
            errors.append(f"cannot verify {name} executable at the end of the run: {exc}")
    report["binary_integrity_verified"] = len(binaries) == 2 and not errors
    report["finished_at_utc"] = utc_now()
    report.setdefault("environment", {})["load_average_end"] = list(os.getloadavg()) if hasattr(os, "getloadavg") else None
    return errors


def build_corpus(root: Path, size_mib: int, small_files: int, small_file_bytes: int) -> tuple[list[Scenario], dict]:
    large = root / "large.txt"
    target_bytes = size_mib * 1024 * 1024
    line_count = (target_bytes + 127) // 128
    digest = hashlib.sha256()
    with large.open("wb") as stream:
        block = bytearray()
        for index in range(line_count):
            rare = f"needle{index:010d}" if index % 16384 == 0 else "ordinary00000000"
            text = f"line{index:010d}-alpha beta gamma delta epsilon {rare} theta kappa lambda mu nu xi omicron pi rho sigma"
            line = text.encode("ascii").ljust(127, b" ") + b"\n"
            if len(line) != 128:
                raise ValueError("internal corpus line exceeds 128 bytes")
            block.extend(line)
            if len(block) >= 1024 * 1024:
                stream.write(block)
                digest.update(block)
                block.clear()
        stream.write(block)
        digest.update(block)
    large_bytes = large.stat().st_size
    small = root / "small"
    small.mkdir()
    small_digest = hashlib.sha256()
    small_bytes = 0
    for index in range(small_files):
        token = b"needle" if index % 17 == 0 else b"ordinary"
        line = b"alpha beta gamma " + token + b" delta epsilon\n"
        data = (line * ((small_file_bytes + len(line) - 1) // len(line)))[:small_file_bytes]
        path = small / f"part-{index:05d}.txt"
        path.write_bytes(data)
        small_digest.update(path.name.encode("ascii") + b"\0" + data)
        small_bytes += len(data)
    scenarios = [
        Scenario("ascii-rare", ("-F", "needle"), ("large.txt",), large_bytes),
        Scenario("ascii-dense", ("-F", "alpha"), ("large.txt",), large_bytes),
        Scenario("ascii-absent", ("-F", "zgrep-absent-marker"), ("large.txt",), large_bytes),
        Scenario("regex-dense", ("line[0-9]+-alpha",), ("large.txt",), large_bytes),
        Scenario("many-small-files", ("-F", "needle"), ("small",), small_bytes),
    ]
    metadata = {"large": {"bytes": large_bytes, "lines": line_count, "sha256": digest.hexdigest()},
                "small": {"bytes": small_bytes, "files": small_files,
                          "bytes_per_file": small_file_bytes, "sha256": small_digest.hexdigest()}}
    return scenarios, metadata


def run(command: list[str], root: Path, timeout: float, cpu: int | None) -> dict:
    def pin() -> None:
        if cpu is not None:
            os.sched_setaffinity(0, {cpu})

    started = time.perf_counter_ns()
    try:
        environment = dict(os.environ)
        environment.pop("RIPGREP_CONFIG_PATH", None)
        result = subprocess.run(command, cwd=root, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                check=False, timeout=timeout, preexec_fn=pin if cpu is not None else None,
                                env=environment)
    except subprocess.TimeoutExpired as exc:
        raise ValueError(f"benchmark invocation timed out after {timeout:g}s: {command[0]}") from exc
    elapsed = (time.perf_counter_ns() - started) / 1_000_000_000
    if result.returncode not in (0, 1):
        raise ValueError(f"{command[0]} exited {result.returncode}: {result.stderr.decode('utf-8', errors='backslashreplace')}")
    return {"seconds": elapsed, "returncode": result.returncode, "stdout": result.stdout}


def count_output(data: bytes) -> int:
    total = 0
    for line in data.splitlines():
        try:
            total += int(line.rsplit(b":", 1)[-1])
        except ValueError as exc:
            raise ValueError(f"expected --count-matches output, got {line!r}") from exc
    return total


def summarize(samples: list[float], corpus_bytes: int) -> dict:
    median = statistics.median(samples)
    return {"samples_seconds": samples, "median_seconds": median,
            "minimum_seconds": min(samples), "maximum_seconds": max(samples),
            "median_mib_per_second": corpus_bytes / (1024 * 1024 * median)}


def emit(report: dict, output: str | None) -> None:
    rendered = json.dumps(report, ensure_ascii=False, indent=2) + "\n"
    if output:
        path = Path(output)
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(rendered, encoding="utf-8")
    sys.stdout.write(rendered)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--zgrep", default="zig-out/bin/zgrep", help="zgrep executable")
    parser.add_argument("--rg", default="rg", help="ripgrep executable")
    parser.add_argument("--build-label", help="caller-supplied build description, for example 'zig 0.16.0 ReleaseFast native'")
    parser.add_argument("--samples", type=int, default=7, help="timed samples per executable, at least 5")
    parser.add_argument("--warmups", type=int, default=1, help="untimed runs per executable and scenario")
    parser.add_argument("--size-mib", type=int, default=32, help="size of the large ASCII corpus")
    parser.add_argument("--small-files", type=int, default=512)
    parser.add_argument("--small-file-bytes", type=int, default=8192)
    parser.add_argument("--cpu", type=int, help="pin both child processes to this Linux CPU")
    parser.add_argument("--timeout", type=float, default=120.0)
    parser.add_argument("--output", help="also write the JSON report to this path")
    parser.add_argument("--scenario", action="append", default=[], help="run only names containing this text; repeatable")
    args = parser.parse_args()
    if args.samples < 5:
        parser.error("--samples must be at least 5")
    if args.warmups < 0 or min(args.size_mib, args.small_files, args.small_file_bytes) <= 0 or args.timeout <= 0:
        parser.error("corpus sizes and timeout must be positive, warmups must be nonnegative")
    started = time.perf_counter()
    completed: list[dict] = []
    report: dict = {"schema_version": 1, "kind": "zgrep-ripgrep-benchmark",
                    "build_label": args.build_label, "started_at_utc": utc_now()}
    try:
        zgrep, rg = executable(args.zgrep), executable(args.rg)
        report["executables"] = {"zgrep": {"path": zgrep}, "rg": {"path": rg}}
        for binary in report["executables"].values():
            binary["sha256_start"] = file_sha256(binary["path"])
        affinity = sorted(os.sched_getaffinity(0)) if hasattr(os, "sched_getaffinity") else None
        if args.cpu is not None:
            if not hasattr(os, "sched_setaffinity"):
                raise ValueError("--cpu requires Linux CPU affinity support")
            if args.cpu not in affinity:
                raise ValueError(f"CPU {args.cpu} is outside the allowed CPU set {affinity}")
        report.update(zgrep=zgrep, rg=rg,
                      methodology={"timed_samples_per_executable": args.samples,
                                   "warmups_per_executable": args.warmups,
                                   "execution_order": "alternate rg/zgrep and zgrep/rg for each sample",
                                   "cache": "warm page cache; no cache eviction",
                                   "timing": "wall clock, includes executable startup and output capture",
                                   "verification": "exact count stdout and exit status on every invocation",
                                   "ratio": "zgrep median / rg median; lower is faster"},
                      environment={"python": sys.version.split()[0], "platform": platform.platform(),
                                   "machine": platform.machine(), "cpu": args.cpu,
                                   "allowed_cpus": affinity,
                                   "load_average": list(os.getloadavg()) if hasattr(os, "getloadavg") else None})
        versions = {}
        environment = dict(os.environ)
        environment.pop("RIPGREP_CONFIG_PATH", None)
        for name, path in (("rg", rg), ("zgrep", zgrep)):
            version = subprocess.run([path, "--version"], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                     check=False, timeout=args.timeout, env=environment)
            versions[name] = {"returncode": version.returncode,
                              "stdout": version.stdout.decode("utf-8", errors="backslashreplace"),
                              "stderr": version.stderr.decode("utf-8", errors="backslashreplace")}
        report["versions"] = versions
        with tempfile.TemporaryDirectory(prefix="zgrep-benchmark-") as temporary:
            root = Path(temporary)
            scenarios, corpus = build_corpus(root, args.size_mib, args.small_files, args.small_file_bytes)
            report["corpus"] = corpus
            if args.scenario:
                scenarios = [scenario for scenario in scenarios if any(text in scenario.name for text in args.scenario)]
                if not scenarios:
                    raise ValueError("no scenario names match --scenario")
            common = ["--color=never", "--no-heading", "--threads=1", "--sort=path", "--count-matches"]
            report["common_args"] = common
            for scenario_index, scenario in enumerate(scenarios):
                commands = {"rg": [rg, *common, *scenario.args, *scenario.paths],
                            "zgrep": [zgrep, *common, *scenario.args, *scenario.paths]}
                reference = run(commands["rg"], root, args.timeout, args.cpu)
                expected = (reference["returncode"], reference["stdout"])
                actual = run(commands["zgrep"], root, args.timeout, args.cpu)
                if (actual["returncode"], actual["stdout"]) != expected:
                    raise ValueError(f"count verification failed before timing scenario {scenario.name}: "
                                     f"rg={expected!r}, zgrep={(actual['returncode'], actual['stdout'])!r}")
                samples: dict[str, list[float]] = {"rg": [], "zgrep": []}
                orders = []
                for iteration in range(args.warmups + args.samples):
                    order = ["rg", "zgrep"] if (iteration + scenario_index) % 2 == 0 else ["zgrep", "rg"]
                    for name in order:
                        result = run(commands[name], root, args.timeout, args.cpu)
                        if (result["returncode"], result["stdout"]) != expected:
                            raise ValueError(f"count verification failed during scenario {scenario.name}, executable {name}, iteration {iteration}")
                        if iteration >= args.warmups:
                            samples[name].append(result["seconds"])
                    if iteration >= args.warmups:
                        orders.append(order)
                reference_summary = summarize(samples["rg"], scenario.corpus_bytes)
                actual_summary = summarize(samples["zgrep"], scenario.corpus_bytes)
                completed.append({"name": scenario.name, "args": list(scenario.args),
                                  "paths": list(scenario.paths), "corpus_bytes": scenario.corpus_bytes,
                                  "count": count_output(expected[1]), "returncode": expected[0],
                                  "count_output_sha256": hashlib.sha256(expected[1]).hexdigest(),
                                  "verified": True, "sample_orders": orders,
                                  "rg": reference_summary, "zgrep": actual_summary,
                                  "zgrep_over_rg": actual_summary["median_seconds"] / reference_summary["median_seconds"],
                                  "speedup_rg_over_zgrep": reference_summary["median_seconds"] / actual_summary["median_seconds"]})
        report.update(scenarios=completed, seconds=time.perf_counter() - started, success=True)
        status = 0
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        report.update(scenarios=completed, seconds=time.perf_counter() - started, success=False, error=str(exc))
        status = 2
    integrity_errors = finish_metadata(report)
    if integrity_errors:
        report["binary_integrity_errors"] = integrity_errors
        report["error"] = "; ".join(([report["error"]] if "error" in report else []) + integrity_errors)
        report["success"] = False
        status = 2
    report["seconds"] = time.perf_counter() - started
    emit(report, args.output)
    return status


if __name__ == "__main__":
    raise SystemExit(main())
