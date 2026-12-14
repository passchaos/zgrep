#!/usr/bin/env python3
"""Compare in-process Zig/Rust search samples with an independent corpus oracle.

Reference preparation and Cargo builds are explicit separate actions. Timing
data comes from the binaries' inner search loops, not subprocess wall time.
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import json
import os
from pathlib import Path
import re
import statistics
import subprocess
import sys
import tempfile
import time
import tomllib

from differential import emit, executable, file_sha256, finish_metadata, isolated_environment, utc_now


ROOT = Path(__file__).resolve().parent.parent
RUST_SOURCE = ROOT / "tools/library_reference/main.rs"
ENGINE_PACKAGES = ("regex", "regex-automata", "regex-syntax", "memchr", "encoding_rs", "encoding_rs_io")
CRATES = {"grep-matcher": "matcher", "grep-regex": "regex", "grep-searcher": "searcher"}
MODES = {
    "literal-rare": ("ascii", ("needle",), True, False),
    "literal-dense": ("ascii", ("alpha",), True, False),
    "literal-absent": ("ascii", ("zgrep_absent_marker",), True, False),
    "literal-multi": ("ascii", ("needle", "token"), True, False),
    "multi-absent-first": ("ascii", ("__absent_marker__", "needle"), True, False),
    "regex-dense": ("ascii", (r"token[0-9]+",), False, False),
    "unicode-literal": ("unicode", ("猫",), True, False),
    "unicode-regex": ("unicode", ("猫|café",), False, False),
    "unicode-fold": ("unicode", ("élan", "σ", "k"), True, True),
}


def sha(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def strict_json(data: bytes) -> object:
    def pairs(items: list[tuple[str, object]]) -> dict:
        result = {}
        for key, value in items:
            if key in result:
                raise ValueError(f"duplicate benchmark JSON key: {key}")
            result[key] = value
        return result
    def invalid(value: str) -> None:
        raise ValueError(f"non-JSON numeric constant: {value}")
    return json.loads(data.decode("utf-8"), object_pairs_hook=pairs, parse_constant=invalid)


def locked_packages(path: Path, names: tuple[str, ...] = ENGINE_PACKAGES) -> dict:
    packages = tomllib.loads(path.read_text(encoding="utf-8"))["package"]
    selected = {}
    for name in names:
        entries = [package for package in packages if package["name"] == name]
        if len(entries) != 1:
            raise ValueError(f"expected exactly one locked {name} package in {path}")
        selected[name] = {key: entries[0].get(key) for key in ("version", "source", "checksum")}
    return selected


def check_lock(reference_lock: Path, prepared_lock: Path) -> dict:
    expected, actual = locked_packages(reference_lock), locked_packages(prepared_lock)
    if actual != expected:
        raise ValueError(f"prepared Cargo lock changed benchmark engine packages: expected={expected}, actual={actual}")
    original = tomllib.loads(reference_lock.read_text())["package"]
    prepared = tomllib.loads(prepared_lock.read_text())["package"]
    keys = ("name", "version", "source", "checksum")
    identities = {tuple(package.get(key) for key in keys) for package in original}
    changed = [package for package in prepared if package["name"] != "zgrep-library-reference"
               and tuple(package.get(key) for key in keys) not in identities]
    if changed:
        raise ValueError(f"prepared Cargo lock changed reference transitive packages: {changed}")
    return actual


def source_fingerprint(source: Path) -> str:
    digest = hashlib.sha256()
    paths = [source / "Cargo.toml", source / "Cargo.lock"]
    for folder in CRATES.values():
        crate = source / "crates" / folder
        paths += [crate / "Cargo.toml", *sorted((crate / "src").rglob("*.rs"))]
    for path in paths:
        digest.update(path.relative_to(source).as_posix().encode() + b"\0" + bytes.fromhex(file_sha256(str(path))))
    return digest.hexdigest()


def command(command: list[str], *, cwd: Path | None = None, env: dict | None = None, timeout: float = 120) -> dict:
    result = subprocess.run(command, cwd=cwd, env=env, capture_output=True, timeout=timeout, check=False)
    return {"command": command, "returncode": result.returncode,
            "stdout": result.stdout.decode("utf-8", errors="backslashreplace"),
            "stderr": result.stderr.decode("utf-8", errors="backslashreplace")}


def prepare_reference(source: Path, directory: Path, *, resolve: bool = True) -> dict:
    source, directory = source.resolve(), directory.resolve()
    reference_lock = source / "Cargo.lock"
    engines = locked_packages(reference_lock)
    marker = directory / "reference.json"
    if directory.exists() and any(directory.iterdir()) and not marker.exists():
        raise ValueError(f"reference directory is nonempty and was not prepared by this tool: {directory}")
    (directory / "src").mkdir(parents=True, exist_ok=True)
    dependencies = []
    for name, folder in CRATES.items():
        path = source / "crates" / folder
        package = tomllib.loads((path / "Cargo.toml").read_text())["package"]
        if package["name"] != name or not isinstance(package["version"], str):
            raise ValueError(f"unexpected package metadata for {path}")
        dependencies.append(f'{json.dumps(name)} = {{ path = {json.dumps(str(path))}, version = "={package["version"]}" }}')
    # Exact direct pins keep an offline regeneration from selecting a newer
    # cached engine. regex is pinned even though grep-regex uses regex-automata.
    for name in ENGINE_PACKAGES:
        dependencies.append(f'{json.dumps(name)} = "={engines[name]["version"]}"')
    manifest = ('[package]\nname = "zgrep-library-reference"\nversion = "0.1.0"\nedition = "2021"\n'
                '\n[workspace]\n\n[dependencies]\n' + '\n'.join(dependencies) +
                '\n\n[profile.release]\nopt-level = 3\nlto = "thin"\ncodegen-units = 1\n')
    (directory / "Cargo.toml").write_text(manifest, encoding="utf-8")
    benchmark_source = RUST_SOURCE.read_bytes()
    (directory / "src/main.rs").write_bytes(benchmark_source)
    root_entry = ('\n[[package]]\nname = "zgrep-library-reference"\nversion = "0.1.0"\ndependencies = [\n' +
                  ''.join(f' {json.dumps(name)},\n' for name in sorted((*CRATES, *ENGINE_PACKAGES))) + ']\n')
    (directory / "Cargo.lock").write_bytes(reference_lock.read_bytes() + root_entry.encode())
    actions = []
    if resolve:
        metadata = command(["cargo", "metadata", "--offline", "--locked", "--format-version", "1",
                            "--manifest-path", str(directory / "Cargo.toml")], cwd=directory)
        actions.append(metadata)
        if metadata["returncode"]:
            # Keep the copied reference versions while letting Cargo prune
            # unused packages and resolve the new root's feature graph.
            generated = command(["cargo", "metadata", "--offline", "--format-version", "1", "--manifest-path", str(directory / "Cargo.toml")], cwd=directory)
            actions.append(generated)
            if generated["returncode"]:
                raise ValueError(f"offline Cargo lock generation failed: {generated['stderr']}")
            metadata = command(["cargo", "metadata", "--offline", "--locked", "--format-version", "1",
                                "--manifest-path", str(directory / "Cargo.toml")], cwd=directory)
            actions.append(metadata)
            if metadata["returncode"]:
                raise ValueError(f"prepared reference manifest/lock is invalid: {metadata['stderr']}")
    checked = check_lock(reference_lock, directory / "Cargo.lock")
    info = {"directory": str(directory), "rg_source": str(source),
            "reference_lock_sha256": file_sha256(str(reference_lock)),
            "cargo_lock_sha256": file_sha256(str(directory / "Cargo.lock")),
            "manifest_sha256": sha(manifest.encode()), "rust_source_sha256": sha(benchmark_source),
            "library_source_sha256": source_fingerprint(source), "engine_packages": checked,
            "preparation_commands": actions, "lock_policy": "copy reference lock first; exact pins; offline fallback; version/source/checksum equality"}
    marker.write_text(json.dumps(info, indent=2) + "\n", encoding="utf-8")
    return info


def build_reference(source: Path, directory: Path, rust_flags: str, timeout: float) -> dict:
    info = prepare_reference(source, directory)
    directory = Path(info["directory"])
    environment = dict(os.environ)
    environment.update(RUSTFLAGS=rust_flags, CARGO_TARGET_DIR=str(directory / "target"), CARGO_BUILD_JOBS="1")
    build = command(["cargo", "build", "--release", "--locked", "--offline", "-j", "1",
                     "--manifest-path", str(directory / "Cargo.toml")], cwd=directory, env=environment, timeout=timeout)
    if build["returncode"]:
        raise ValueError(f"Cargo reference build failed: {build['stderr']}")
    if source_fingerprint(source) != info["library_source_sha256"] or file_sha256(str(RUST_SOURCE)) != info["rust_source_sha256"]:
        raise ValueError("library or benchmark source changed during the reference build")
    binary = directory / "target/release/zgrep-library-reference"
    check_lock(source / "Cargo.lock", directory / "Cargo.lock")
    info.update(binary=str(binary), binary_sha256=file_sha256(str(binary)), build_command=build,
                rust_flags=rust_flags, built_at_utc=utc_now(),
                rg_revision=command(["git", "-C", str(source), "rev-parse", "HEAD"]),
                rg_working_tree=command(["git", "-C", str(source), "status", "--porcelain"]),
                rustc_version=command(["rustc", "--version"]), cargo_version=command(["cargo", "--version"]))
    (directory / "build.json").write_text(json.dumps(info, indent=2) + "\n", encoding="utf-8")
    return info


def checked_reference(source: Path, directory: Path) -> dict:
    stamp = directory / "build.json"
    if not stamp.is_file():
        raise ValueError("reference needs an explicit --build-reference step before timing")
    info = json.loads(stamp.read_text())
    if Path(info["rg_source"]).resolve() != source.resolve():
        raise ValueError("built reference used a different --rg-source")
    check_lock(source / "Cargo.lock", directory / "Cargo.lock")
    current = {"reference_lock_sha256": file_sha256(str(source / "Cargo.lock")),
               "cargo_lock_sha256": file_sha256(str(directory / "Cargo.lock")),
               "manifest_sha256": file_sha256(str(directory / "Cargo.toml")),
               "rust_source_sha256": file_sha256(str(RUST_SOURCE)),
               "library_source_sha256": source_fingerprint(source),
               "binary_sha256": file_sha256(info["binary"])}
    if any(info.get(key) != value for key, value in current.items()):
        raise ValueError("reference binary/source/manifest/lock changed since its pinned build")
    return info


def corpus_units() -> dict[str, bytes]:
    ascii_rows = []
    for index in range(64):
        rare = "needle" if index % 16 == 0 else "ordinary"
        text = f"ROW{index:04d} token{index:05d} alpha alpha {rare} payload"
        ascii_rows.append(text.encode().ljust(127, b" ") + b"\n")
    unicode_rows = ("ROW0000 ÉLAN élan Σ σ ς K k K 猫", "ROW0001 Élan 猫 café", "ROW0002 e\u0301lan plain")
    return {"ascii": b"".join(ascii_rows),
            "unicode": b"".join(row.encode().ljust(127, b" ") + b"\n" for row in unicode_rows)}


def oracle(data: bytes, mode: str) -> dict[str, int]:
    _, patterns, fixed, folded = MODES[mode]
    regex = "|".join(re.escape(pattern) for pattern in patterns) if fixed else "|".join(patterns)
    compiled = re.compile(regex)
    matched_lines = matches = 0
    rows = data.split(b"\n")
    if rows and not rows[-1]: rows.pop()
    for row in rows:
        text = row.decode("utf-8")
        if folded: text = text.casefold()
        count = sum(1 for _ in compiled.finditer(text))
        matches += count
        matched_lines += count > 0
    return {"matched_lines": matched_lines, "matches": matches}


def prepare_corpus(directory: Path, size_mib: int) -> tuple[dict, dict]:
    metadata, expected = {}, {}
    size = size_mib * 1024 * 1024
    for kind, unit in corpus_units().items():
        path = directory / f"{kind}.txt"
        repetitions = max(1, (1024 * 1024) // len(unit))
        block = unit * repetitions
        digest, remaining = hashlib.sha256(), size
        with path.open("wb") as stream:
            while remaining:
                data = block if remaining >= len(block) else block[:remaining]
                stream.write(data); digest.update(data); remaining -= len(data)
        metadata[kind] = {"path": str(path), "bytes": size, "sha256": digest.hexdigest(), "rows": size // 128}
        whole, tail = divmod(size, len(unit))
        for mode, params in MODES.items():
            if params[0] != kind: continue
            unit_counts, tail_counts = oracle(unit, mode), oracle(unit[:tail], mode)
            expected[mode] = {key: whole * value + tail_counts[key] for key, value in unit_counts.items()}
    return metadata, expected


def run_binary(binary: str, path: str, mode: str, iterations: int, expected: dict, cpu: int,
               environment: dict, timeout: float) -> dict:
    def pin() -> None:
        os.sched_setaffinity(0, {cpu})
        if os.sched_getaffinity(0) != {cpu}:
            raise RuntimeError("child affinity differs from the requested CPU")
    env = dict(environment)
    env.update(ZGREP_BENCH_EXPECTED_LINES=str(expected["matched_lines"]), ZGREP_BENCH_EXPECTED_MATCHES=str(expected["matches"]))
    started = time.perf_counter()
    try:
        result = subprocess.run([binary, path, mode, str(iterations)], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                env=env, timeout=timeout, check=False, preexec_fn=pin)
    except subprocess.TimeoutExpired as exc:
        raw = None
        try:
            raw = strict_json(exc.stdout or b"")
        except (ValueError, UnicodeError):
            pass
        return {"verified": False, "issues": ["benchmark process timed out"], "raw_json": raw,
                "returncode": None, "timed_out": True,
                "stdout_base64": base64.b64encode(exc.stdout or b"").decode("ascii"),
                "stderr": (exc.stderr or b"").decode("utf-8", errors="backslashreplace"),
                "process_wall_seconds_excluded": time.perf_counter() - started}
    issues = []
    try:
        raw = strict_json(result.stdout)
        if not isinstance(raw, dict):
            raise ValueError("benchmark result must be an object")
    except (ValueError, UnicodeError) as exc:
        return {"verified": False, "issues": [f"invalid benchmark JSON: {exc}"],
                "raw_json": None, "returncode": result.returncode,
                "stdout_base64": base64.b64encode(result.stdout).decode("ascii"),
                "stderr": result.stderr.decode("utf-8", errors="backslashreplace"),
                "process_wall_seconds_excluded": time.perf_counter() - started,
                "stdout_sha256": sha(result.stdout)}
    if result.returncode != 0: issues.append(f"process exited {result.returncode}")
    if raw.get("mode") != mode or raw.get("bytes") != Path(path).stat().st_size: issues.append("mode or corpus byte count differs")
    samples = raw.get("samples")
    if not isinstance(samples, list) or len(samples) != iterations:
        issues.append("missing complete timed iterations"); samples = samples if isinstance(samples, list) else []
    for index, sample in enumerate(samples):
        if not isinstance(sample, dict) or any(type(sample.get(key)) is not int or sample[key] < 0 for key in ("ns", "matched_lines", "matches")):
            issues.append(f"sample {index} has invalid types"); continue
        if sample["ns"] == 0: issues.append(f"sample {index} has zero elapsed time")
        if {key: sample[key] for key in expected} != expected: issues.append(f"sample {index} count mismatch")
    if raw.get("error") is not None: issues.append("binary reported an error")
    for label in ("warmup", "expected"):
        if not isinstance(raw.get(label), dict) or any(type(raw[label].get(key)) is not int or raw[label].get(key) != value for key, value in expected.items()):
            issues.append(f"{label} counts differ from the independent oracle")
    return {"verified": not issues, "issues": issues, "raw_json": raw, "returncode": result.returncode,
            "raw_stdout": result.stdout.decode("utf-8"),
            "stderr": result.stderr.decode("utf-8", errors="backslashreplace"),
            "process_wall_seconds_excluded": time.perf_counter() - started,
            "stdout_sha256": sha(result.stdout)}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--rg-source", default="~/Work/ripgrep")
    actions = parser.add_mutually_exclusive_group()
    actions.add_argument("--prepare-reference", help="generate a pinned Cargo reference in this directory, without compiling")
    actions.add_argument("--build-reference", help="explicitly prepare and build the Cargo reference with -j1, without timing")
    parser.add_argument("--reference-dir", help="directory containing the separately built and stamped Rust reference")
    parser.add_argument("--zgrep", default="zig-out/bin/zgrep-library-bench")
    parser.add_argument("--rust-flags", default="-C target-cpu=native")
    parser.add_argument("--zig-build-label", default="caller supplied")
    parser.add_argument("--cpu", type=int, default=4)
    parser.add_argument("--iterations", type=int, default=7)
    parser.add_argument("--runs", type=int, default=5)
    parser.add_argument("--size-mib", type=int, default=32)
    parser.add_argument("--mode", "--case", action="append", choices=tuple(MODES), help="select a mode; repeatable")
    parser.add_argument("--timeout", type=float, default=120)
    parser.add_argument("--build-timeout", type=float, default=600)
    parser.add_argument("--output")
    args = parser.parse_args()
    if args.iterations < 5 or args.runs < 1 or args.size_mib < 1 or args.timeout <= 0 or args.build_timeout <= 0:
        parser.error("iterations must be at least five; runs, size and timeouts must be positive")
    source = Path(args.rg_source).expanduser().resolve()
    report = {"schema_version": 1, "kind": "zgrep-library-benchmark", "started_at_utc": utc_now(), "scenarios": []}
    status = 2
    try:
        if args.prepare_reference or args.build_reference:
            directory = Path(args.prepare_reference or args.build_reference).expanduser()
            report["reference"] = (build_reference(source, directory, args.rust_flags, args.build_timeout)
                                   if args.build_reference else prepare_reference(source, directory))
            report.update(success=True, action="build-reference" if args.build_reference else "prepare-reference", finished_at_utc=utc_now())
            emit(report, args.output); return 0
        if not args.reference_dir:
            raise ValueError("benchmark requires --reference-dir after a separate --build-reference action")
        if not hasattr(os, "sched_getaffinity") or args.cpu not in os.sched_getaffinity(0):
            raise ValueError(f"CPU {args.cpu} is not in this process's allowed CPU set")
        reference = checked_reference(source, Path(args.reference_dir).expanduser().resolve())
        binaries = {"zgrep": executable(args.zgrep), "rust": executable(reference["binary"])}
        report["executables"] = {key: {"path": path, "sha256_start": file_sha256(path)} for key, path in binaries.items()}
        report.update(reference=reference,
                      methodology={"iterations_per_process": args.iterations, "process_runs_per_binary": args.runs,
                                   "timing": "binary inner search only; excludes startup/read/compile/warmup/validation/formatting",
                                   "process_order": "alternate zgrep/rust and rust/zgrep", "oracle": "Python generated units and independent literal/regex/casefold counts"},
                      environment={"cpu": args.cpu, "allowed_cpus": sorted(os.sched_getaffinity(0)),
                                   "load_average_start": list(os.getloadavg())}, zig_build_label=args.zig_build_label)
        with tempfile.TemporaryDirectory(prefix="zgrep-library-corpus-") as temporary:
            directory = Path(temporary)
            env = isolated_environment(directory)
            env.pop("RIPGREP_THREADS", None)
            corpus, expected = prepare_corpus(directory, args.size_mib)
            report.update(corpus=corpus, versions={key: command([path, "--version"], env=env) for key, path in binaries.items()})
            report["compiler_versions"] = {"zig": command(["zig", "version"]), "rustc": command(["rustc", "--version"]), "cargo": command(["cargo", "--version"])}
            for mode in args.mode or MODES:
                entry = {"mode": mode, "patterns": list(MODES[mode][1]), "fixed_strings": MODES[mode][2],
                         "case_insensitive": MODES[mode][3], "oracle": expected[mode], "process_runs": [], "samples_ns": {key: [] for key in binaries}}
                report["scenarios"].append(entry)
                for run_index in range(args.runs):
                    order = ["zgrep", "rust"] if run_index % 2 == 0 else ["rust", "zgrep"]
                    trial = {"run": run_index, "order": order, "results": {}}
                    entry["process_runs"].append(trial)
                    for key in order:
                        result = run_binary(binaries[key], corpus[MODES[mode][0]]["path"], mode, args.iterations,
                                            expected[mode], args.cpu, env, args.timeout)
                        trial["results"][key] = result
                        if not result["verified"]: raise ValueError(f"{mode}/{key}: {result['issues']}")
                        entry["samples_ns"][key].extend(sample["ns"] for sample in result["raw_json"]["samples"])
                entry["median_ns"] = {key: statistics.median(values) for key, values in entry["samples_ns"].items()}
                entry["zgrep_over_rust"] = entry["median_ns"]["zgrep"] / entry["median_ns"]["rust"]
                entry["speedup_rust_over_zgrep"] = 1 / entry["zgrep_over_rust"]
                entry["negative"] = entry["zgrep_over_rust"] > 1
        report["success"], status = True, 0
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        report.update(success=False, error=str(exc))
    integrity = finish_metadata(report)
    if integrity:
        report.update(success=False, binary_integrity_errors=integrity); status = 2
    report.setdefault("environment", {})["load_average_end"] = list(os.getloadavg())
    emit(report, args.output)
    return status


if __name__ == "__main__":
    raise SystemExit(main())
