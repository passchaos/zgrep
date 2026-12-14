#!/usr/bin/env python3
"""Compare RG16 stdout-file identity filtering with fresh, bounded fixtures.

Every file-output child writes directly to an append-opened fixture file. Only
bytes appended beyond its original prefix enter the existing output validators.
This is a semantic gate; it does not build binaries or collect timings.
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import json
import math
import os
from pathlib import Path
import resource
import shutil
import subprocess
import tempfile
from dataclasses import dataclass

import differential
import parallel_differential
from differential import (describe_result, emit, executable, file_sha256,
                          finish_metadata, isolated_environment, utc_now)
from parallel_differential import (ParallelCase, canonical_counts, normalize,
                                   validation_description)


DEFAULT_RG = "/home/passchaos/Work/ripgrep/target/release/rg"
PREFIX = b"STDOUT needle one\nSTDOUT tail\nSTDOUT needle two\n"
FILE_LIMIT = 4 * 1024 * 1024
COMMON = ("--no-config", "--color=never", "--no-heading", "-H", "-m", "1")


@dataclass(frozen=True)
class IdentityCase:
    name: str
    args: tuple[str, ...]
    fixture: str = "standard"
    mode: str = "plain"
    context: bool = False
    cwd: str = "."
    stdin_target: bool = False
    stdout_pipe: bool = False
    # A recursive search must omit all aliases of stdout. Explicit files and
    # file discovery instead require the selected stdout aliases to survive.
    contract: str = "recursive"
    required: tuple[bytes, ...] = ()
    expected_exit: int = 0


@dataclass
class Fixture:
    root: Path
    target: Path
    paths: list[bytes]
    aliases: list[bytes]
    manifest: list[dict]


def encoded(data: bytes) -> str:
    return base64.b64encode(data).decode("ascii")


def bytes_description(data: bytes, detailed: bool = False) -> dict:
    value = {"bytes": len(data), "sha256": hashlib.sha256(data).hexdigest()}
    if detailed:
        value["base64"] = encoded(data)
    return value


def make_fixture(root: Path, kind: str) -> Fixture:
    """Create every input anew, including the stdout inode and all its aliases."""
    root.mkdir()
    target_name = b"tree/a-output.txt"
    hard_name, sym_name = b"tree/hard-output.txt", b"tree/sym-output.txt"
    if kind == "hidden":
        target_name = b"tree/.a-output.txt"
        hard_name, sym_name = b"tree/.hard-output.txt", b"tree/.sym-output.txt"
    elif kind == "type":
        target_name = b"tree/a-output.log"
        hard_name, sym_name = b"tree/hard-output.log", b"tree/sym-output.log"
    elif kind in ("bytes", "newline"):
        target_name = b"tree/out-\xfe.txt"
        hard_name, sym_name = b"tree/hard-\xfd.txt", b"tree/sym-\xfc.txt"

    paths: list[bytes] = []
    manifest: list[dict] = []

    def disk_path(name: bytes) -> Path:
        return root / os.fsdecode(name)

    def write(name: bytes, data: bytes) -> None:
        path = disk_path(name)
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
        paths.append(name)
        manifest.append({"path_base64": encoded(name), "kind": "file",
                         **bytes_description(data)})

    def symlink(name: bytes, destination: bytes, *, directory: bool = False) -> None:
        disk_path(name).symlink_to(os.fsdecode(destination), target_is_directory=directory)
        if not directory:
            paths.append(name)
        manifest.append({"path_base64": encoded(name), "kind": "symlink",
                         "destination_base64": encoded(destination)})

    write(target_name, PREFIX)
    os.link(disk_path(target_name), disk_path(hard_name))
    paths.append(hard_name)
    manifest.append({"path_base64": encoded(hard_name), "kind": "hardlink",
                     "destination_base64": encoded(target_name)})
    aliases = [target_name, hard_name]
    if kind != "only":
        symlink(sym_name, target_name.rsplit(b"/", 1)[-1])
        aliases.append(sym_name)
        if kind in ("bytes", "newline"):
            write(b"tree/input-\xfb.txt", PREFIX)
            write(b"tree/colon-\xff:input.txt", b"BYTE needle one\nBYTE needle two\n")
            if kind == "newline":
                write(b"tree/newline-\xfa\ninput.txt", b"NEWLINE needle\n")
        else:
            # Identical contents on an independent inode reject name/content
            # based filtering that accidentally removes a legitimate input.
            write(b"tree/b-independent.txt", PREFIX)
            write(b"tree/c-matches.txt", b"C before\nC needle needle one\nC middle\nC needle two\nC after\n")
            write(b"tree/nested/d-matches.txt", b"D before\nD needle one\nD after\nD needle two\n")
            write(b"tree/nested/no-match.txt", b"independent nonmatching input\n")
            write(b"other/e-matches.txt", b"E needle one\nE after\nE needle two\n")
            symlink(b"tree/sym-independent.txt", b"b-independent.txt")
            symlink(b"tree/dir-alias", b"nested", directory=True)
            paths.extend([b"tree/dir-alias/d-matches.txt", b"tree/dir-alias/no-match.txt"])
            if kind == "hidden":
                write(b"tree/.hidden-input.txt", b"HIDDEN needle\n")
                symlink(b"tree/.excluded-broken.txt", b"missing-destination")
            elif kind == "glob":
                symlink(b"tree/excluded.bad", b"missing-destination")
            elif kind == "type":
                symlink(b"tree/excluded.log", b"missing-destination")
    return Fixture(root, disk_path(target_name), paths, aliases, manifest)


def cases() -> list[IdentityCase]:
    result: list[IdentityCase] = []

    def add(name: str, *args: str, **kwargs) -> None:
        result.append(IdentityCase(name, tuple(args), **kwargs))

    independent = (b"tree/b-independent.txt", b"tree/c-matches.txt",
                   b"tree/nested/d-matches.txt")
    for name, flags, mode, context in (
        ("lines", (), "plain", False),
        ("line-prefixes", ("-n", "-b", "--column"), "plain", False),
        ("count-lines", ("-c",), "counts", False),
        ("count-matches", ("--count-matches",), "counts", False),
        ("json", ("--json",), "json", False),
        ("context", ("-C", "1", "-n"), "plain", True),
        ("replacement", ("-r", "[$1]",), "plain", False),
        ("replacement-continuation", ("-r", "X\nTAIL",), "plain", False),
        ("replacement-context", ("-C", "1", "-r", "[$1]\nTAIL"), "plain", True),
        ("json-context", ("--json", "-C", "1"), "json", False),
        ("json-replacement", ("--json", "-r", "[$1]"), "json", False),
        ("files-with-match", ("-l",), "list", False),
        ("files-with-match-null", ("-l", "-0"), "null-list", False),
        ("quiet", ("-q",), "quiet", False),
        ("stats", ("--stats",), "plain", False),
        ("context-stats", ("--stats", "-C", "1"), "plain", True),
    ):
        add(name, *flags, "(needle)", "tree", mode=mode, context=context,
            required=() if mode == "quiet" else independent)
    add("quiet-absent", "-q", "absent", "tree", mode="quiet", expected_exit=1)
    add("multiple-roots", "needle", "tree", "other", required=(*independent, b"other/e-matches.txt"))
    add("roots-reversed", "needle", "other", "tree", required=(*independent, b"other/e-matches.txt"))
    add("follow-aliases", "-L", "needle", "tree", required=(*independent, b"tree/sym-independent.txt", b"tree/dir-alias/d-matches.txt"))
    add("follow-json", "--json", "-L", "needle", "tree", mode="json", required=(*independent, b"tree/sym-independent.txt"))
    add("implicit-cwd", "needle", cwd="tree", required=tuple(path.removeprefix(b"tree/") for path in independent))
    add("dot-root", "needle", ".", cwd="tree", required=tuple(b"./" + path.removeprefix(b"tree/") for path in independent))

    for name, flags, mode in (("lines", (), "plain"), ("count", ("-c",), "counts"),
                             ("json", ("--json",), "json")):
        add(f"explicit-target-{name}", *flags, "needle", "tree/a-output.txt",
            mode=mode, contract="explicit", required=(b"tree/a-output.txt",))
    add("explicit-hardlink", "needle", "tree/hard-output.txt", contract="explicit", required=(b"tree/hard-output.txt",))
    add("explicit-symlink", "-L", "needle", "tree/sym-output.txt", contract="explicit", required=(b"tree/sym-output.txt",))
    add("explicit-multiple", "needle", "tree/a-output.txt", "tree/hard-output.txt", "tree/b-independent.txt",
        contract="explicit", required=(b"tree/a-output.txt", b"tree/hard-output.txt", b"tree/b-independent.txt"))
    add("mixed-explicit-root", "needle", "tree/a-output.txt", "tree", contract="mixed", required=(b"tree/a-output.txt", *independent))
    add("mixed-hardlink-root", "needle", "tree/hard-output.txt", "tree", contract="mixed", required=(b"tree/hard-output.txt", *independent))

    for name, flags, mode in (("lines", (), "plain"), ("count", ("-c",), "counts"),
                             ("json", ("--json",), "json"), ("context", ("-C", "1"), "plain")):
        for implicit in (False, True):
            add(f"stdin-{'implicit' if implicit else 'explicit'}-{name}", *flags, "needle",
                *(() if implicit else ("-",)), mode=mode, context=name == "context",
                stdin_target=True, contract="stdin", required=(b"<stdin>",))
    add("stdin-and-root", "needle", "-", "tree", stdin_target=True, contract="stdin-root", required=(b"<stdin>", *independent))

    for name, flags, mode in (("lines", (), "plain"), ("count", ("-c",), "counts"),
                             ("context", ("-C", "1"), "plain"), ("replacement", ("-r", "[$0]"), "plain"),
                             ("quiet", ("-q",), "quiet")):
        add(f"only-target-hardlink-{name}", *flags, "needle", "tree", fixture="only",
            mode=mode, context=name == "context", contract="empty", expected_exit=1)

    for name, flags, mode in (("files", (), "list"), ("files-null", ("-0",), "null-list"),
                             ("files-follow", ("-L",), "list")):
        add(name, "--files", *flags, "tree", mode=mode, contract="discovery",
            required=(b"tree/a-output.txt", b"tree/hard-output.txt", b"tree/b-independent.txt"))
    add("files-only-target-hardlink", "--files", "tree", fixture="only", mode="list", contract="discovery",
        required=(b"tree/a-output.txt", b"tree/hard-output.txt"))
    add("files-explicit-aliases", "--files", "tree/a-output.txt", "tree/hard-output.txt", mode="list",
        contract="discovery", required=(b"tree/a-output.txt", b"tree/hard-output.txt"))

    add("glob-before-identity", "-L", "-g", "!*.bad", "-g", "!*output.txt", "needle", "tree", fixture="glob", required=independent)
    add("glob-only-independent", "-L", "-g", "b-independent.txt", "needle", "tree", required=(b"tree/b-independent.txt",))
    add("type-before-identity", "-L", "-t", "txt", "needle", "tree", fixture="type", required=independent)
    add("custom-type-before-identity", "-L", "--type-add", "fixture:*.txt", "-t", "fixture", "needle", "tree", fixture="type", required=independent)
    add("hidden-before-identity", "-L", "needle", "tree", fixture="hidden", required=independent)
    add("hidden-include-identities", "--hidden", "needle", "tree", fixture="hidden", required=(*independent, b"tree/.hidden-input.txt"))
    add("hidden-explicit-target", "needle", "tree/.a-output.txt", fixture="hidden", contract="explicit", required=(b"tree/.a-output.txt",))

    byte_inputs = (b"tree/input-\xfb.txt", b"tree/colon-\xff:input.txt")
    for name, flags, mode in (("lines", (), "plain"), ("count", ("-c",), "counts"),
                             ("json", ("--json",), "json"), ("context", ("-C", "1"), "plain")):
        add(f"byte-path-{name}", *flags, "-L", "needle", "tree", fixture="bytes", mode=mode,
            context=name == "context", required=byte_inputs)
    add("byte-path-explicit", "needle", os.fsdecode(b"tree/out-\xfe.txt"), os.fsdecode(b"tree/hard-\xfd.txt"),
        fixture="bytes", contract="explicit", required=(b"tree/out-\xfe.txt", b"tree/hard-\xfd.txt"))
    add("byte-path-files-null", "--files", "-0", "-L", "tree", fixture="bytes", mode="null-list", contract="discovery",
        required=(b"tree/out-\xfe.txt", b"tree/hard-\xfd.txt", b"tree/sym-\xfc.txt", *byte_inputs))
    add("newline-path-json", "--json", "needle", "tree", fixture="newline", mode="json", required=(*byte_inputs, b"tree/newline-\xfa\ninput.txt"))
    add("newline-path-files-null", "--files", "-0", "tree", fixture="newline", mode="null-list", contract="discovery",
        required=(b"tree/out-\xfe.txt", b"tree/hard-\xfd.txt", b"tree/newline-\xfa\ninput.txt"))

    # These controls capture ordinary stdout pipes, so no stdout disk inode is
    # eligible for exclusion. The larger pipe matrix lives in the existing tool.
    add("pipe-lines-control", "needle", "tree", stdout_pipe=True, contract="pipe",
        required=(b"tree/a-output.txt", b"tree/hard-output.txt", *independent))
    add("pipe-json-control", "--json", "-L", "needle", "tree", mode="json", stdout_pipe=True, contract="pipe",
        required=(b"tree/a-output.txt", b"tree/hard-output.txt", b"tree/sym-output.txt", *independent))
    return result


def child_file_limit() -> None:
    resource.setrlimit(resource.RLIMIT_FSIZE, (FILE_LIMIT, FILE_LIMIT))


def communicate(process: subprocess.Popen, timeout: float) -> tuple[bytes, bytes, bool]:
    """Terminate and reap a timed-out child, escalating only if it stays alive."""
    try:
        stdout, stderr = process.communicate(timeout=timeout)
        return stdout or b"", stderr or b"", False
    except subprocess.TimeoutExpired:
        process.terminate()
        try:
            stdout, stderr = process.communicate(timeout=1)
        except subprocess.TimeoutExpired:
            process.kill()
            stdout, stderr = process.communicate()
        return stdout or b"", stderr or b"", True


def invoke(binary: str, command: list[str], case: IdentityCase, root: Path,
           timeout: float) -> tuple[dict, Fixture]:
    fixture = make_fixture(root, case.fixture)
    environment = isolated_environment(root)
    environment.pop("RIPGREP_THREADS", None)
    initial = fixture.target.read_bytes()
    initial_stat = fixture.target.stat()
    stdin = fixture.target.open("rb") if case.stdin_target else subprocess.DEVNULL
    stdout = subprocess.PIPE if case.stdout_pipe else fixture.target.open("ab", buffering=0)
    try:
        process = subprocess.Popen([binary, *command], cwd=root / case.cwd, env=environment,
                                   stdin=stdin, stdout=stdout, stderr=subprocess.PIPE,
                                   preexec_fn=child_file_limit)
        pipe_bytes, errors, timed_out = communicate(process, timeout)
    finally:
        if case.stdin_target:
            stdin.close()
        if not case.stdout_pipe:
            stdout.close()
    disk = fixture.target.read_bytes()
    final_stat = fixture.target.stat()
    result = {"returncode": process.returncode, "stdout": pipe_bytes if case.stdout_pipe else disk[len(initial):],
              "stderr": errors, "timed_out": timed_out, "seconds": 0,
              "disk": disk, "initial": initial,
              "prefix_unchanged": disk[:len(initial)] == initial,
              "identity_unchanged": (initial_stat.st_dev, initial_stat.st_ino) == (final_stat.st_dev, final_stat.st_ino),
              "target_identity": {"device": initial_stat.st_dev, "inode": initial_stat.st_ino},
              "stdin_from_target": case.stdin_target, "stdout_is_pipe": case.stdout_pipe}
    return result, fixture


def display_paths(fixture: Fixture, case: IdentityCase) -> tuple[list[bytes], list[bytes]]:
    def display(path: bytes) -> bytes:
        if case.cwd == "tree":
            path = path.removeprefix(b"tree/")
            if "." in case.args:
                path = b"./" + path
        return path
    return [*(display(path) for path in fixture.paths), b"<stdin>"], [display(path) for path in fixture.aliases]


def normalized(result: dict, case: IdentityCase, paths: list[bytes], sorted_output: bool) -> dict:
    if case.mode == "counts":
        issues: list[str] = []
        counts: dict[str, int] = {}
        try:
            counts = canonical_counts(result["stdout"])
            for path in counts:
                if base64.b64decode(path) not in paths:
                    issues.append(f"unknown count path {path!r}")
        except ValueError as exc:
            issues.append(str(exc))
        canonical = encoded(result["stdout"]) if sorted_output else counts
        return {"kind": "counts", "valid": not issues, "issues": issues, "counts": counts,
                "canonical": json.dumps(canonical, sort_keys=True)}
    adapted = ParallelCase(case.name, case.args, case.mode, case.context)
    return normalize(result, adapted, paths, sorted_output)


def observed_paths(validation: dict) -> set[bytes]:
    if validation["kind"] == "counts":
        return {base64.b64decode(path) for path in validation["counts"]}
    if validation["kind"] == "json":
        return {json_path(group[0]["data"]["path"]) for group in validation["files"]}
    return {base64.b64decode(block["path_base64"]) for block in validation.get("blocks", [])}


def json_path(value: dict) -> bytes:
    return value["text"].encode("utf-8") if "text" in value else base64.b64decode(value["bytes"], validate=True)


def contract_issues(result: dict, validation: dict, case: IdentityCase, aliases: list[bytes]) -> list[str]:
    issues: list[str] = []
    if result["timed_out"]:
        issues.append("child timed out and was terminated/reaped")
    if not result["prefix_unchanged"]:
        issues.append("stdout target's original prefix changed")
    if not result["identity_unchanged"]:
        issues.append("stdout target's device/inode changed")
    if result["returncode"] != case.expected_exit:
        issues.append(f"exit status {result['returncode']}, expected {case.expected_exit}")
    if result["stderr"]:
        issues.append("fixture emitted an unexpected diagnostic")
    paths = observed_paths(validation)
    if case.contract in ("recursive", "empty", "stdin", "stdin-root", "mixed"):
        permitted = set(case.required) if case.contract == "mixed" else set()
        for path in paths.intersection(aliases) - permitted:
            issues.append(f"recursive search selected stdout alias {path!r}")
    for path in set(case.required) - paths:
        issues.append(f"required input path is absent: {path!r}")
    if case.contract == "empty" and result["stdout"]:
        issues.append("only stdout target and hardlink must produce empty search stdout")
    if case.stdout_pipe and result["disk"] != result["initial"]:
        issues.append("pipe control unexpectedly modified its fixture target")
    return issues


def result_description(result: dict, detailed: bool) -> dict:
    description = describe_result(result, detailed)
    description.pop("seconds")
    description.update(initial_prefix=bytes_description(result["initial"], detailed),
                       stdout_target=bytes_description(result["disk"], detailed),
                       prefix_unchanged=result["prefix_unchanged"], identity_unchanged=result["identity_unchanged"],
                       target_identity=result["target_identity"], stdin_from_target=result["stdin_from_target"],
                       stdout_is_pipe=result["stdout_is_pipe"], stderr_bytes=len(result["stderr"]),
                       stderr_sha256=hashlib.sha256(result["stderr"]).hexdigest())
    if detailed:
        description["stderr_base64"] = encoded(result["stderr"])
    return description


def validation_report(value: dict, detailed: bool) -> dict:
    result = validation_description(value, detailed)
    if "counts" in value:
        result["counts"] = value["counts"]
    return result


def source_metadata() -> dict:
    return {name: {"path": str(Path(path).resolve()), "sha256_start": file_sha256(path)}
            for name, path in (("stdout_identity", __file__), ("differential", differential.__file__),
                               ("parallel_differential", parallel_differential.__file__))}


def finish_sources(report: dict) -> list[str]:
    errors: list[str] = []
    for name, source in report.get("sources", {}).items():
        try:
            source["sha256_end"] = file_sha256(source["path"])
            source["unchanged"] = source["sha256_start"] == source["sha256_end"]
            if not source["unchanged"]:
                errors.append(f"{name} source changed during the run")
        except OSError as exc:
            source.update(sha256_end=None, unchanged=False, hash_error=str(exc))
            errors.append(f"cannot verify {name} source at end: {exc}")
    report["source_integrity_verified"] = len(report.get("sources", {})) == 3 and not errors
    return errors


def version(binary: str, root: Path, timeout: float) -> dict:
    environment = isolated_environment(root)
    environment.pop("RIPGREP_THREADS", None)
    process = subprocess.Popen([binary, "--version"], cwd=root, env=environment,
                               stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    stdout, stderr, timed_out = communicate(process, timeout)
    return {"returncode": process.returncode, "stdout": stdout.decode("utf-8", errors="backslashreplace"),
            "stderr": stderr.decode("utf-8", errors="backslashreplace"), "timed_out": timed_out}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--zgrep", default="zig-out/bin/zgrep")
    parser.add_argument("--rg", default=DEFAULT_RG)
    parser.add_argument("--self-check", action="store_true", help="invoke the reference twice; validates only this harness")
    parser.add_argument("--threads", default="1,2,4,0")
    parser.add_argument("--sorts", default="path,none")
    parser.add_argument("--repetitions", type=int, default=1)
    parser.add_argument("--timeout", type=float, default=10)
    parser.add_argument("--case", action="append", default=[], help="select case names containing any given substring")
    parser.add_argument("--list-cases", action="store_true")
    parser.add_argument("--output")
    args = parser.parse_args()
    selected = [case for case in cases() if not args.case or any(name in case.name for name in args.case)]
    if args.list_cases:
        print("\n".join(case.name for case in selected))
        return 0
    try:
        threads = list(dict.fromkeys(int(value) for value in args.threads.split(",")))
        sorts = list(dict.fromkeys(args.sorts.split(",")))
        if not threads or min(threads) < 0 or not sorts or set(sorts) - {"path", "none"}:
            raise ValueError("threads must be nonnegative and sorts must be path/none")
        if args.repetitions < 1 or not math.isfinite(args.timeout) or args.timeout <= 0 or not selected:
            raise ValueError("repetitions and timeout must be positive and at least one case selected")
    except ValueError as exc:
        parser.error(str(exc))
    report = {"schema_version": 1, "kind": "zgrep-stdout-identity-differential", "started_at_utc": utc_now(),
              "methodology": {"fixture": "fresh filesystem tree for each executable invocation",
                              "stdout": "real append-opened disk file; compare only bytes beyond original prefix",
                              "bounded": {"max_count_per_input": 1, "stdout_file_limit_bytes": FILE_LIMIT,
                                          "timeout_seconds": args.timeout, "timeout_cleanup": "terminate, then kill if needed, always reap"},
                              "comparison": "exact sorted bytes; unsorted complete file blocks/count records/JSON groups",
                              "configuration": "isolated HOME/XDG/Git; no rg config or RIPGREP_THREADS",
                              "timings_collected": False, "runtime_platform": os.uname().sysname},
              "common_args": list(COMMON), "base_cases": len(selected), "cases": []}
    status = 0
    try:
        rg = executable(args.rg)
        zgrep = rg if args.self_check else executable(args.zgrep)
        report["reference_self_check"] = zgrep == rg
        report["zgrep_parity_proven"] = False
        report["executables"] = {"rg": {"path": rg}, "zgrep": {"path": zgrep}}
        for binary in report["executables"].values():
            binary["sha256_start"] = file_sha256(binary["path"])
        report["sources"] = source_metadata()
        with tempfile.TemporaryDirectory(prefix="zgrep-stdout-identity-") as temporary:
            root = Path(temporary)
            report["versions"] = {name: version(binary, root, args.timeout) for name, binary in (("rg", rg), ("zgrep", zgrep))}
            for name, value in report["versions"].items():
                if value["timed_out"] or value["returncode"] != 0 or value["stderr"]:
                    raise ValueError(f"{name} --version failed or timed out")
            if not report["versions"]["rg"]["stdout"].startswith("ripgrep 16."):
                raise ValueError("reference must report ripgrep 16.x")
            index = 0
            for thread_count in threads:
                for sorting in sorts:
                    for case in selected:
                        for repetition in range(args.repetitions):
                            command = [*COMMON, "-j", str(thread_count), f"--sort={sorting}", *case.args]
                            reference, expected_fixture = invoke(rg, command, case, root / f"rg-{index}", args.timeout)
                            actual, actual_fixture = invoke(zgrep, command, case, root / f"zgrep-{index}", args.timeout)
                            paths, aliases = display_paths(expected_fixture, case)
                            expected = normalized(reference, case, paths, sorting == "path")
                            observed = normalized(actual, case, paths, sorting == "path")
                            expected_issues = contract_issues(reference, expected, case, aliases)
                            actual_issues = contract_issues(actual, observed, case, aliases)
                            passed = (expected["valid"] and observed["valid"] and not expected_issues and not actual_issues
                                      and reference["returncode"] == actual["returncode"]
                                      and reference["stderr"] == actual["stderr"]
                                      and expected["canonical"] == observed["canonical"])
                            record = {"name": case.name, "threads": thread_count, "sort": sorting, "repetition": repetition,
                                      "args": command, "cwd": case.cwd, "fixture": case.fixture, "contract": case.contract,
                                      "required_paths_base64": [encoded(path) for path in case.required],
                                      "stdout_alias_paths_base64": [encoded(path) for path in aliases], "passed": passed,
                                      "rg": result_description(reference, not passed), "zgrep": result_description(actual, not passed),
                                      "rg_validation": validation_report(expected, not passed),
                                      "zgrep_validation": validation_report(observed, not passed),
                                      "rg_contract_issues": expected_issues, "zgrep_contract_issues": actual_issues}
                            if not passed:
                                record["fixture_manifest"] = expected_fixture.manifest
                                status = 1
                            report["cases"].append(record)
                            # Retain only bounded report descriptions, never an
                            # entire sequence of fixture trees until the end.
                            shutil.rmtree(expected_fixture.root)
                            shutil.rmtree(actual_fixture.root)
                            index += 1
    except (OSError, ValueError) as exc:
        report["error"], status = str(exc), 2
    integrity_errors = finish_metadata(report) + finish_sources(report)
    if integrity_errors:
        report["integrity_errors"], status = integrity_errors, 2
    records = report["cases"]
    report.update(summary={"total": len(records), "passed": sum(record["passed"] for record in records),
                           "failed": sum(not record["passed"] for record in records)},
                  failures=[record for record in records if not record["passed"]], success=status == 0)
    report["zgrep_parity_proven"] = status == 0 and not report.get("reference_self_check", True)
    emit(report, args.output)
    return status


if __name__ == "__main__":
    raise SystemExit(main())
