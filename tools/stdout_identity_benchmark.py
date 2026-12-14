#!/usr/bin/env python3
"""Benchmark RG16/new zgrep with verified stdout disk-file identity filtering.

Only two groups search an identical ordinary-input corpus. Every call appends
counts to a regular file inside that corpus, checks all counts including zeros,
and preserves raw output. --self-check runs RG twice without collecting timings.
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
import time
from dataclasses import dataclass

import benchmark
import differential
import parallel_benchmark as parallel
import parallel_differential
import stdout_identity as identity
from differential import emit, executable, file_sha256, finish_metadata, utc_now


SCENARIOS = ("flat-small", "layered-deep-small", "many-aliases")
GROUPS = ("rg", "zgrep")
COMMON_ARGS = ("--no-config", "--color=never", "--no-heading", "-H", "--sort=none",
               "-a", "-E", "none", "-F", "--count-matches", "--no-ignore", "--hidden",
               "-g", "*.txt", "-L")
QUERY = b"needle"
SOURCE_ROOT = Path(__file__).resolve().parent.parent


def canonical_sha256(value: object) -> str:
    return hashlib.sha256(json.dumps(value, sort_keys=True, ensure_ascii=True,
                                     separators=(",", ":")).encode("ascii")).hexdigest()


@dataclass(frozen=True)
class Scenario:
    name: str
    args: tuple[str, ...]
    paths: tuple[str, ...]
    corpus_bytes: int
    files: int
    oracle_counts: dict[str, int]
    expected_counts: dict[str, int]

    @property
    def expected_returncode(self) -> int:
        return 0 if any(self.oracle_counts.values()) else 1


@dataclass
class Fixture:
    root: Path
    target: Path
    inputs: list[dict]
    aliases: list[dict]
    target_identity: tuple[int, int]
    input_manifest_sha256: str
    scenario: Scenario

    def metadata(self) -> dict:
        return {"name": self.scenario.name, "ordinary_input_files": len(self.inputs),
                "ordinary_input_bytes": self.scenario.corpus_bytes,
                "input_manifest": self.inputs, "input_manifest_sha256": self.input_manifest_sha256,
                "manifest_format": "canonical JSON of relative path base64, bytes, LF records, byte count and SHA256",
                "stdout_aliases": self.aliases, "stdout_initial_prefix": identity.bytes_description(identity.PREFIX, True),
                "stdout_initial_identity": {"device": self.target_identity[0], "inode": self.target_identity[1]},
                "oracle_counts": self.scenario.oracle_counts,
                "oracle_counts_sha256": parallel.counts_sha256(self.scenario.oracle_counts),
                "expected_stdout_counts": self.scenario.expected_counts,
                "expected_stdout_counts_sha256": parallel.counts_sha256(self.scenario.expected_counts),
                "zero_count_files": sum(count == 0 for count in self.scenario.oracle_counts.values()),
                "total_matches": sum(self.scenario.oracle_counts.values())}


def build_fixture(root: Path, name: str, files: int = 512, file_bytes: int = 8192,
                  many_hardlinks: int = 128) -> Fixture:
    """Generate inputs, then derive each count from the completed file's bytes."""
    if name not in SCENARIOS or files < 1 or file_bytes < 1 or many_hardlinks < 1:
        raise ValueError("invalid fixture scenario, sizes or alias count")
    root.mkdir()
    inputs, oracle = [], {}
    for index in range(files):
        if name == "layered-deep-small":
            folder = f"tree/layer-{index % 8:02d}/branch-{index // 8 % 8:02d}/deep/a/b/c/d"
        else:
            folder = "tree"
        relative = f"{folder}/part-{index:05d}.txt"
        path = root / relative
        parallel.write_repeated(path, file_bytes, parallel.ascii_unit(index, index % 17 != 0))
        data = path.read_bytes()
        # LF, rather than splitlines(), is the search record delimiter. Count
        # the literal in every completed record, including an unterminated tail.
        records = data.split(b"\n")
        count = sum(record.count(QUERY) for record in records)
        if count != data.count(QUERY):
            raise ValueError("fixture literal unexpectedly crosses an LF boundary")
        key = parallel.path_key(relative)
        oracle[key] = count
        inputs.append({"path_base64": key, "bytes": len(data), "lf_records": data.count(b"\n") + int(bool(data) and not data.endswith(b"\n")),
                       "matches": count, "sha256": hashlib.sha256(data).hexdigest()})
    target = root / "tree/000-stdout.txt"
    target.write_bytes(identity.PREFIX)
    alias_dir = root / "tree/aliases"
    alias_dir.mkdir()
    aliases = [{"path_base64": parallel.path_key("tree/000-stdout.txt"), "kind": "target"}]
    hardlinks = many_hardlinks if name == "many-aliases" else 1
    for index in range(hardlinks):
        relative = f"tree/aliases/hard-{index:05d}.txt"
        os.link(target, root / relative)
        aliases.append({"path_base64": parallel.path_key(relative), "kind": "hardlink"})
    relative = "tree/aliases/symlink-stdout.txt"
    (root / relative).symlink_to("../000-stdout.txt")
    aliases.append({"path_base64": parallel.path_key(relative), "kind": "symlink",
                    "destination": "../000-stdout.txt"})
    # A count printer emits only path, colon, digits and LF. Keeping the literal
    # out of every emitted path prevents new matching bytes from being created
    # even in a faulty implementation that searches its stdout file.
    if any(QUERY in base64.b64decode(item["path_base64"]) for item in [*inputs, *aliases]):
        raise ValueError("fixture paths must not contain the query literal")
    stat = target.stat()
    scenario = Scenario(name, ("needle",), ("tree",), files * file_bytes, files,
                        oracle, {key: count for key, count in oracle.items() if count})
    return Fixture(root, target, inputs, aliases, (stat.st_dev, stat.st_ino),
                   canonical_sha256(inputs), scenario)


def input_snapshot(fixture: Fixture) -> dict:
    """Hash every ordinary input outside timing; the reads also warm its pages."""
    observed, issues = [], []
    for expected in fixture.inputs:
        path = fixture.root / os.fsdecode(base64.b64decode(expected["path_base64"]))
        try:
            stat = path.stat()
            entry = {**expected, "bytes": stat.st_size, "sha256": file_sha256(str(path))}
            if entry != expected:
                issues.append(f"ordinary input changed: {path.relative_to(fixture.root)}")
        except OSError as exc:
            entry = {**expected, "read_error": str(exc)}
            issues.append(f"cannot verify ordinary input: {exc}")
        observed.append(entry)
    return {"manifest_sha256": canonical_sha256(observed), "unchanged": not issues, "issues": issues}


def check_aliases(fixture: Fixture) -> list[str]:
    issues = []
    for alias in fixture.aliases:
        path = fixture.root / os.fsdecode(base64.b64decode(alias["path_base64"]))
        try:
            stat = path.stat()
            if (stat.st_dev, stat.st_ino) != fixture.target_identity:
                issues.append(f"stdout alias identity changed: {path.relative_to(fixture.root)}")
        except OSError as exc:
            issues.append(f"cannot resolve stdout alias: {exc}")
    return issues


def reset_stdout(fixture: Fixture) -> None:
    issues = check_aliases(fixture)
    if issues:
        raise ValueError("; ".join(issues))
    # Truncate/write the same inode. Hard links and symlinks stay attached, and
    # no ordinary input path is ever opened for writing.
    with fixture.target.open("wb", buffering=0) as stream:
        stream.write(identity.PREFIX)
    if fixture.target.read_bytes() != identity.PREFIX:
        raise ValueError("stdout prefix reset failed")


def pin_child(cpus: list[int]) -> None:
    requested = set(cpus)
    os.sched_setaffinity(0, requested)
    if os.sched_getaffinity(0) != requested:
        raise RuntimeError("child CPU affinity differs from the requested CPU set")
    identity.child_file_limit()


def run(command: list[str], fixture: Fixture, timeout: float, cpus: list[int],
        environment: dict[str, str], *, timed: bool) -> dict:
    """Adapt parallel_benchmark.run to an actual append fd and explicit timing."""
    reset_stdout(fixture)
    before = input_snapshot(fixture)
    if not before["unchanged"]:
        raise ValueError("; ".join(before["issues"]))
    initial = fixture.target.read_bytes()
    initial_stat = fixture.target.stat()
    with fixture.target.open("a+b", buffering=0) as stdout:
        started = time.perf_counter_ns() if timed else None
        process = subprocess.Popen(command, cwd=fixture.root, env=environment,
                                   stdin=subprocess.DEVNULL, stdout=stdout, stderr=subprocess.PIPE,
                                   preexec_fn=lambda: pin_child(cpus))
        _, errors, timed_out = identity.communicate(process, timeout)
        seconds = (time.perf_counter_ns() - started) / 1_000_000_000 if timed else None
        # Read the descriptor actually used by the child, preserving raw bytes
        # even if a faulty candidate removes or replaces its pathname.
        stdout.seek(0)
        disk = stdout.read()
        final_stat = os.fstat(stdout.fileno())
    # Disk reads, hashing, count parsing and report preparation are outside the
    # process interval. No fsync is included in this warm-cache benchmark.
    after = input_snapshot(fixture)
    alias_issues = check_aliases(fixture)
    try:
        path_stat = fixture.target.stat()
        path_identity = (path_stat.st_dev, path_stat.st_ino)
    except OSError as exc:
        path_identity = None
        alias_issues.append(f"cannot verify stdout pathname: {exc}")
    return {"returncode": process.returncode, "stdout": disk[len(initial):], "stderr": errors,
            "timed_out": timed_out, "seconds": seconds, "timed": timed,
            "initial": initial, "disk": disk, "prefix_unchanged": disk[:len(initial)] == initial,
            "identity_unchanged": (initial_stat.st_dev, initial_stat.st_ino) == (final_stat.st_dev, final_stat.st_ino) == fixture.target_identity == path_identity,
            "target_identity": {"device": initial_stat.st_dev, "inode": initial_stat.st_ino},
            "stdin_from_target": False, "stdout_is_pipe": False,
            "input_before": before, "input_after": after, "alias_issues": alias_issues}


def verify_result(result: dict, fixture: Fixture) -> dict:
    # The existing helper validates every emitted count record, rejects
    # duplicates, checks the exact positive-count map and verifies exit status.
    record = parallel.verify_result(result, fixture.scenario)
    record.update(identity.result_description(result, True), timed=result["timed"], seconds=result["seconds"],
                  input_before=result["input_before"], input_after=result["input_after"],
                  alias_issues=result["alias_issues"])
    issues = list(record["issues"])
    for field in ("prefix_unchanged", "identity_unchanged"):
        if not result[field]:
            issues.append(field.replace("_", " ") + " check failed")
    for field in ("input_before", "input_after"):
        issues.extend(result[field]["issues"])
    issues.extend(result["alias_issues"])
    if result["stderr"]:
        issues.append("unexpected stderr diagnostic")
    try:
        actual = parallel.canonical_counts(result["stdout"])
        complete = {key: actual.get(key, 0) for key in fixture.scenario.oracle_counts}
        record.update(full_counts_sha256=parallel.counts_sha256(complete),
                      ordinary_input_files=len(complete), matching_files=sum(value > 0 for value in complete.values()),
                      zero_count_files=sum(value == 0 for value in complete.values()))
        if complete != fixture.scenario.oracle_counts:
            issues.append("complete count oracle, including zero files, differs")
    except ValueError:
        pass  # The reused parser has already recorded its precise failure.
    if result["timed"] and (result["seconds"] is None or not math.isfinite(result["seconds"]) or result["seconds"] <= 0):
        issues.append("timed sample must have a finite positive duration")
    record.update(verified=not issues, issues=issues)
    return record


def collect_versions(binaries: dict[str, str], root: Path, timeout: float, cpus: list[int],
                     environment: dict[str, str]) -> dict:
    """Collect versions with no clock calls, under the same isolation/affinity."""
    versions = {}
    for group, binary in binaries.items():
        process = subprocess.Popen([binary, "--version"], cwd=root, env=environment,
                                   stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                   preexec_fn=lambda: pin_child(cpus))
        stdout, stderr, timed_out = identity.communicate(process, timeout)
        versions[group] = {"returncode": process.returncode, "stdout": stdout.decode("utf-8", errors="backslashreplace"),
                           "stderr": stderr.decode("utf-8", errors="backslashreplace"), "timed_out": timed_out}
        if process.returncode != 0 or timed_out or stderr:
            raise ValueError(f"{group} --version failed or timed out")
    if not versions["rg"]["stdout"].startswith("ripgrep 16."):
        raise ValueError("reference must identify itself as ripgrep 16.x")
    return versions


def tool_metadata() -> dict:
    modules = (("stdout_identity_benchmark", __file__), ("stdout_identity", identity.__file__),
               ("parallel_benchmark", parallel.__file__), ("benchmark", benchmark.__file__),
               ("differential", differential.__file__), ("parallel_differential", parallel_differential.__file__))
    return {name: {"path": str(Path(path).resolve()), "sha256_start": file_sha256(path)} for name, path in modules}


def repository_snapshot(root: Path) -> dict:
    paths = sorted([*root.joinpath("src").rglob("*.zig"), root / "build.zig", root / "build.zig.zon"],
                   key=lambda path: path.relative_to(root).as_posix())
    if not root.joinpath("src").is_dir():
        raise ValueError(f"source repository missing: {root}")
    files = [{"path": path.relative_to(root).as_posix(), "bytes": path.stat().st_size,
              "sha256": file_sha256(str(path))} for path in paths]
    return {"files": files, "sha256": canonical_sha256(files)}


def source_metadata() -> dict:
    return {name: {"path": str(root), "snapshot_start": repository_snapshot(root)}
            for name, root in (("zgrep", SOURCE_ROOT), ("fsz", SOURCE_ROOT.parent / "fsz"))}


def finish_sources(report: dict) -> list[str]:
    errors = []
    for name, source in report.get("tools", {}).items():
        try:
            source["sha256_end"] = file_sha256(source["path"])
            source["unchanged"] = source["sha256_start"] == source["sha256_end"]
        except OSError as exc:
            source.update(sha256_end=None, unchanged=False, hash_error=str(exc))
        if not source["unchanged"]:
            errors.append(f"{name} tool changed or could not be verified")
    for name, source in report.get("source_repositories", {}).items():
        try:
            source["snapshot_end"] = repository_snapshot(Path(source["path"]))
            source["unchanged"] = source["snapshot_start"] == source["snapshot_end"]
        except (OSError, ValueError) as exc:
            source.update(snapshot_end=None, unchanged=False, hash_error=str(exc))
        if not source["unchanged"]:
            errors.append(f"{name} source tree changed or could not be verified")
    report["source_integrity_verified"] = len(report.get("tools", {})) == 6 and len(report.get("source_repositories", {})) == 2 and not errors
    return errors


def benchmark_comparison(fixture: Fixture, threads: int, binaries: dict[str, str],
                         environment: dict[str, str], cpus: list[int], timeout: float,
                         samples: int, warmups: int, offset: int, report: dict, *, untimed: bool) -> None:
    commands = {group: [binaries[group], *COMMON_ARGS, f"-j{threads}", *fixture.scenario.args, *fixture.scenario.paths]
                for group in GROUPS}
    report.update(threads_requested=threads, commands=commands, verified=False, timing_summary_available=False,
                  groups={group: {"verification": [], "warmups": [], "raw_samples": []} for group in GROUPS},
                  verification_order=parallel.sample_order(GROUPS, 0, offset), warmup_orders=[], sample_orders=[])

    def invoke(group: str, phase: str, iteration: int, timed: bool) -> None:
        record = verify_result(run(commands[group], fixture, timeout, cpus, environment, timed=timed), fixture)
        record["iteration"] = iteration
        report["groups"][group][phase].append(record)
        if not record["verified"]:
            raise ValueError(f"verification failed: {fixture.scenario.name}, j{threads}, {group}, {phase} {iteration}: {'; '.join(record['issues'])}")

    for group in report["verification_order"]:
        invoke(group, "verification", 0, False)
    if untimed:
        report["verified"] = True
        return
    for iteration in range(warmups):
        order = parallel.sample_order(GROUPS, iteration, offset)
        report["warmup_orders"].append(order)
        for group in order:
            invoke(group, "warmups", iteration, False)
    for iteration in range(samples):
        order = parallel.sample_order(GROUPS, iteration, offset)
        report["sample_orders"].append(order)
        for group in order:
            invoke(group, "raw_samples", iteration, True)
    for group in GROUPS:
        report[group] = benchmark.summarize([sample["seconds"] for sample in report["groups"][group]["raw_samples"]],
                                          fixture.scenario.corpus_bytes)
    reference, actual = (report[group]["median_seconds"] for group in GROUPS)
    report.update(verified=True, timing_summary_available=True, zgrep_over_rg=actual / reference,
                  speedup_rg_over_zgrep=reference / actual, negative_findings=[])
    if actual > reference:
        report["negative_findings"].append({"comparison": "new zgrep-jN versus RG16-jN",
                                            "slower_percent": (actual / reference - 1) * 100})


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--zgrep", default="zig-out/bin/zgrep")
    parser.add_argument("--rg", default=identity.DEFAULT_RG)
    parser.add_argument("--threads", type=parallel.integer_list, default=[1, 2, 4, 0])
    parser.add_argument("--cpus", type=parallel.integer_list, default=[4, 5, 6, 7])
    parser.add_argument("--samples", type=int, default=7, help="timed samples per group, at least five")
    parser.add_argument("--warmups", type=int, default=1)
    parser.add_argument("--timeout", type=float, default=30)
    parser.add_argument("--files", type=int, default=512)
    parser.add_argument("--file-bytes", type=int, default=8192)
    parser.add_argument("--hardlinks", type=int, default=128, help="stdout hardlinks in many-aliases")
    parser.add_argument("--scenario", "--case", action="append", default=[], help="select scenario names containing text")
    parser.add_argument("--self-check", action="store_true", help="RG twice; no timings or performance claims")
    parser.add_argument("--verify-only", action="store_true", help="verify the candidate without collecting timings")
    parser.add_argument("--build-label")
    parser.add_argument("--output")
    args = parser.parse_args()
    if args.samples < 5:
        parser.error("--samples must be at least five")
    if args.warmups < 0 or not math.isfinite(args.timeout) or args.timeout <= 0:
        parser.error("warmups must be nonnegative and timeout finite and positive")
    if min(args.files, args.file_bytes, args.hardlinks) < 1:
        parser.error("fixture sizes and hardlink count must be positive")
    selected = tuple(name for name in SCENARIOS if not args.scenario or any(text in name for text in args.scenario))
    if not selected:
        parser.error("no matching scenarios")
    untimed = args.self_check or args.verify_only
    report = {"schema_version": 1, "kind": "zgrep-stdout-identity-benchmark", "started_at_utc": utc_now(),
              "build_label": args.build_label, "scenarios": [], "negative_findings": [], "success": False,
              "methodology": {"groups": list(GROUPS), "threads_requested": args.threads,
                              "samples_per_group": 0 if untimed else args.samples, "warmups_per_group": 0 if untimed else args.warmups,
                              "timings_collected": not untimed, "execution_order": "two-group alternation; phase offset rotates across scenarios and threads",
                              "stdout": "append to regular file inside search tree; reset original prefix on same inode before every call",
                              "timing": "child process wall interval including startup, affinity and append writes; excludes setup, warm reads, hashing, parsing and output reads",
                              "cache": "all ordinary inputs read/hash before each invocation; warm filesystem cache, no fsync or eviction",
                              "oracle": "per-file LF records and independent bytes.count(needle); includes zero files",
                              "bounds": {"file_size_limit_bytes": identity.FILE_LIMIT, "timeout_seconds": args.timeout,
                                         "output_contains_query": False, "timeout_cleanup": "terminate, then kill if needed, always reap"},
                              "old_zgrep_baseline": "excluded because lacking stdout identity filtering changes the searched workload"},
              "common_args": list(COMMON_ARGS),
              "environment": {"python": sys.version.split()[0], "platform": platform.platform(), "machine": platform.machine(),
                              "child_cpus": args.cpus, "load_average_start": list(os.getloadavg()),
                              "configuration": "isolated HOME/XDG/Git and all rg configuration/thread variables removed"}}
    status = 2
    try:
        report["environment"]["allowed_cpus"] = parallel.validate_affinity(args.cpus)
        rg = executable(args.rg)
        zgrep = rg if args.self_check else executable(args.zgrep)
        same_reference = zgrep == rg
        if same_reference and not args.self_check:
            raise ValueError("same executable in both roles requires --self-check; RG-versus-RG must remain untimed")
        report["reference_self_check"] = same_reference
        binaries = {"rg": rg, "zgrep": zgrep}
        report["executables"] = {group: {"path": path, "sha256_start": file_sha256(path)} for group, path in binaries.items()}
        report["tools"] = tool_metadata()
        report["source_repositories"] = source_metadata()
        with tempfile.TemporaryDirectory(prefix="zgrep-stdout-identity-benchmark-") as temporary:
            root = Path(temporary)
            environment = parallel.benchmark_environment(root)
            report["versions"] = collect_versions(binaries, root, args.timeout, args.cpus, environment)
            for scenario_index, name in enumerate(selected):
                fixture = build_fixture(root / name, name, args.files, args.file_bytes, args.hardlinks)
                entry = {**fixture.metadata(), "comparisons": []}
                report["scenarios"].append(entry)
                for thread_index, threads in enumerate(args.threads):
                    comparison = {}
                    entry["comparisons"].append(comparison)
                    benchmark_comparison(fixture, threads, binaries, environment, args.cpus, args.timeout,
                                         args.samples, args.warmups, scenario_index + thread_index, comparison, untimed=untimed)
                    report["negative_findings"].extend({"scenario": name, "threads_requested": threads, **finding}
                                                       for finding in comparison.get("negative_findings", []))
        report["success"], status = True, 0
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        report["error"] = str(exc)
    integrity_errors = finish_metadata(report) + finish_sources(report)
    if integrity_errors:
        report.update(success=False, integrity_errors=integrity_errors)
        status = 2
    report["environment"]["load_average_end"] = list(os.getloadavg())
    report["performance_claim_available"] = report["success"] and not untimed and report.get("binary_integrity_verified", False) and report.get("source_integrity_verified", False)
    emit(report, args.output)
    return status


if __name__ == "__main__":
    raise SystemExit(main())
