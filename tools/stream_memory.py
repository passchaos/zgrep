#!/usr/bin/env python3
"""Check streamed search output, child peak RSS, and exit before producer EOF.

The producer writes at most a 64 KiB block at a time. The default finite stream
is 256 MiB; quiet and max-count cases also run against a slow infinite pipe.
Linux wait4 reports each child process's peak RSS independently of this Python
process. Address-space and RSS limits are optional, explicit test parameters.
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import os
from pathlib import Path
import resource
import select
import signal
import subprocess
import sys
import tempfile
import threading
import time
from dataclasses import dataclass

from differential import (ENCODING_SPECS, encode_fixture, emit, executable,
                          file_sha256, finish_metadata, utc_now)


@dataclass(frozen=True)
class Stream:
    encoding: str
    prefix: bytes
    row: bytes
    rows: int
    pattern: str = "alpha"
    search_encoding: str | None = None

    @property
    def bytes(self) -> int:
        return len(self.prefix) + len(self.row) * self.rows


def make_stream(encoding: str, size_bytes: int) -> Stream:
    if encoding == "ascii":
        prefix = b""
        row = b"alpha beta gamma delta epsilon ".ljust(127, b" ") + b"\n"
        pattern, search_encoding = "alpha", None
    elif encoding in ("utf-16-le", "utf-16-be"):
        prefix = b"\xff\xfe" if encoding == "utf-16-le" else b"\xfe\xff"
        row = ("alpha 猫 😀 beta ".ljust(126) + "\n").encode(encoding)
        pattern, search_encoding = "alpha", None
    else:
        canonical = "windows-1252" if encoding == "latin1" else encoding
        pattern = ENCODING_SPECS[canonical][1]
        search_encoding = encoding
        if canonical.startswith("utf-16"):
            # Put a surrogate pair across the 64 KiB fill boundary.
            prefix = encode_fixture(canonical, "x" * 125 + "\n")
            row = encode_fixture(canonical, f"{pattern} alpha beta ".ljust(126) + "\n")
        else:
            # The first multibyte character or stateful escape crosses a fill.
            prefix = b"x" * 126 + b"\n"
            content = encode_fixture(canonical, f"{pattern} alpha beta ")
            row = content.ljust(127, b" ") + b"\n"
    rows = (size_bytes - len(prefix)) // len(row)
    if rows < 1:
        raise ValueError("the requested stream must contain at least one complete row")
    return Stream(encoding, prefix, row, rows, pattern, search_encoding)


def run_pipe(command: list[str], stream: Stream, *, infinite: bool, timeout: float,
             slow_delay: float, limit_as_mib: int | None) -> dict:
    """Own wait4 so no other reaper can discard this child's resource usage."""
    stopped = threading.Event()
    producer = {"bytes_written": 0, "reached_eof": False, "broken_pipe": False,
                "error": None, "block_bytes": max(1, 65536 // len(stream.row)) * len(stream.row)}
    environment = dict(os.environ)
    environment.pop("RIPGREP_CONFIG_PATH", None)

    def limits() -> None:
        if limit_as_mib is not None:
            ceiling = limit_as_mib * 1024 * 1024
            resource.setrlimit(resource.RLIMIT_AS, (ceiling, ceiling))

    started = time.monotonic()
    with tempfile.TemporaryFile() as output, tempfile.TemporaryFile() as errors:
        process = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=output, stderr=errors,
                                   env=environment, preexec_fn=limits if limit_as_mib is not None else None)
        assert process.stdin is not None
        os.set_blocking(process.stdin.fileno(), False)

        def write_all(data: bytes) -> bool:
            pending = memoryview(data)
            while pending and not stopped.is_set():
                _, writable, _ = select.select([], [process.stdin.fileno()], [], 0.05)
                if not writable:
                    continue
                try:
                    written = os.write(process.stdin.fileno(), pending)
                except BlockingIOError:
                    continue
                except BrokenPipeError:
                    producer["broken_pipe"] = True
                    return False
                producer["bytes_written"] += written
                pending = pending[written:]
            return not pending

        def produce() -> None:
            block_rows = max(1, 65536 // len(stream.row))
            block = stream.row * block_rows
            remaining = stream.rows
            try:
                if stream.prefix and not write_all(stream.prefix):
                    return
                while infinite or remaining:
                    amount = block_rows if infinite else min(block_rows, remaining)
                    if not write_all(block if amount == block_rows else stream.row * amount):
                        return
                    if not infinite:
                        remaining -= amount
                    if slow_delay and stopped.wait(slow_delay):
                        return
                producer["reached_eof"] = True
            except (OSError, ValueError) as exc:
                producer["error"] = str(exc)
            finally:
                process.stdin.close()

        thread = threading.Thread(target=produce, name="zgrep-stream-producer", daemon=True)
        thread.start()
        timed_out = False
        status = None
        usage = None
        reaped = False
        try:
            while True:
                waited, status, usage = os.wait4(process.pid, os.WNOHANG)
                if waited:
                    reaped = True
                    break
                if time.monotonic() - started >= timeout:
                    timed_out = True
                    try:
                        os.kill(process.pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                    _, status, usage = os.wait4(process.pid, 0)
                    reaped = True
                    break
                stopped.wait(0.005)
        finally:
            if not reaped:
                try:
                    os.kill(process.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                _, status, usage = os.wait4(process.pid, 0)
            process.returncode = os.waitstatus_to_exitcode(status)
            stopped.set()
            thread.join(timeout=1.0)
        elapsed = time.monotonic() - started
        output_size = os.fstat(output.fileno()).st_size
        error_size = os.fstat(errors.fileno()).st_size
        output.seek(0)
        errors.seek(0)
        stdout, stderr = output.read(65536), errors.read(65536)
        return {"returncode": process.returncode, "stdout": stdout,
                "stderr": stderr, "stdout_bytes": output_size, "stderr_bytes": error_size,
                "output_truncated": output_size > len(stdout) or error_size > len(stderr),
                "seconds": elapsed, "timed_out": timed_out,
                "peak_rss_bytes": usage.ru_maxrss * 1024,
                "user_seconds": usage.ru_utime, "system_seconds": usage.ru_stime,
                "limit_as_mib": limit_as_mib,
                "producer": {**producer, "thread_joined": not thread.is_alive(),
                             "infinite": infinite, "slow_delay_seconds": slow_delay,
                             "planned_finite_bytes": None if infinite else stream.bytes},
                "exited_before_eof": not timed_out and process.returncode == 0 and not producer["reached_eof"]}


def describe(result: dict) -> dict:
    return {**{key: value for key, value in result.items() if key not in ("stdout", "stderr")},
            "stdout": result["stdout"].decode("utf-8", errors="backslashreplace"),
            "stdout_base64": base64.b64encode(result["stdout"]).decode("ascii"),
            "stdout_sha256": hashlib.sha256(result["stdout"]).hexdigest(),
            "stderr": result["stderr"].decode("utf-8", errors="backslashreplace"),
            "peak_rss_mib": result["peak_rss_bytes"] / (1024 * 1024)}


def valid_process(result: dict) -> bool:
    return (not result["timed_out"] and not result["output_truncated"]
            and result["producer"]["thread_joined"] and not result["producer"]["error"])


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--zgrep", default="zig-out/bin/zgrep")
    parser.add_argument("--rg", default="rg")
    parser.add_argument("--build-label", help="caller-supplied description of the zgrep build")
    parser.add_argument("--size-mib", type=int, default=256)
    parser.add_argument("--encoding", action="append", choices=["ascii", "utf-16-le", "utf-16-be", "latin1", *ENCODING_SPECS],
                        help="wire format; named formats automatically pass matching -E; repeatable, default ascii")
    parser.add_argument("-E", "--search-encoding", help="override the CLI decoding label for every selected stream")
    parser.add_argument("--timeout", type=float, default=30, help="seconds per finite child invocation")
    parser.add_argument("--early-timeout", type=float, default=5, help="seconds per infinite-pipe invocation")
    parser.add_argument("--slow-delay", type=float, default=0.02, help="seconds between infinite-producer blocks")
    parser.add_argument("--limit-as-mib", type=int, help="explicit RLIMIT_AS for zgrep children, checked with a short-input probe")
    parser.add_argument("--max-rss-mib", type=float, help="optional measured peak RSS budget for zgrep children")
    parser.add_argument("--scenario", action="append", default=[], help="select case names containing this text; repeatable")
    parser.add_argument("--output", help="also write the JSON report to this path")
    args = parser.parse_args()
    if min(args.size_mib, args.timeout, args.early_timeout, args.slow_delay) <= 0:
        parser.error("size and timeout/delay values must be positive")
    if args.limit_as_mib is not None and args.limit_as_mib <= 0:
        parser.error("--limit-as-mib must be positive")
    if args.max_rss_mib is not None and args.max_rss_mib <= 0:
        parser.error("--max-rss-mib must be positive")
    started = time.monotonic()
    report = {"schema_version": 1, "kind": "zgrep-stream-memory",
              "started_at_utc": utc_now(), "build_label": args.build_label,
              "environment": {"platform": sys.platform, "python": sys.version.split()[0],
                              "load_average_start": list(os.getloadavg()) if hasattr(os, "getloadavg") else None},
              "methodology": {"producer_block_max_bytes": 65536, "rss_source": "Linux wait4 ru_maxrss for each child",
                              "requested_stream_bytes": args.size_mib * 1024 * 1024,
                              "zgrep_limit_as_mib": args.limit_as_mib, "zgrep_max_rss_mib": args.max_rss_mib,
                              "infinite_pipe_check": "child must exit before EOF within early-timeout"},
              "cases": []}
    status = 0
    try:
        if not sys.platform.startswith("linux") or not hasattr(os, "wait4"):
            raise ValueError("this tool requires Linux wait4 for per-child peak RSS")
        zgrep, rg = executable(args.zgrep), executable(args.rg)
        report["executables"] = {"zgrep": {"path": zgrep}, "rg": {"path": rg}}
        for binary in report["executables"].values():
            binary["sha256_start"] = file_sha256(binary["path"])
        common = ["--color=never", "--no-heading", "--threads=1", "--no-mmap", "-a", "-F"]
        report["common_args"] = common
        scenarios = [("count", ("-c",), False), ("quiet", ("-q",), False),
                     ("max-count", ("-m", "1", "-c"), False),
                     ("slow-quiet", ("-q",), True), ("slow-max-count", ("-m", "1", "-c"), True)]
        if args.scenario:
            scenarios = [entry for entry in scenarios if any(text in entry[0] for text in args.scenario)]
            if not scenarios:
                raise ValueError("no scenarios match --scenario")
        for encoding in args.encoding or ["ascii"]:
            stream = make_stream(encoding, args.size_mib * 1024 * 1024)
            decoding = args.search_encoding if args.search_encoding is not None else stream.search_encoding
            encoding_args = ["-E", decoding] if decoding is not None else []
            if args.limit_as_mib is not None:
                probe_stream = Stream(encoding, stream.prefix, stream.row, 1, stream.pattern, decoding)
                probe = run_pipe([zgrep, *common, *encoding_args, "-c", stream.pattern, "-"], probe_stream,
                                 infinite=False, timeout=args.timeout, slow_delay=0, limit_as_mib=args.limit_as_mib)
                described_probe = {"encoding": encoding, "decoding": decoding, **describe(probe)}
                report.setdefault("address_space_probes", []).append(described_probe)
                report.setdefault("address_space_probe", described_probe)
                if not valid_process(probe) or probe["returncode"] != 0 or probe["stdout"] != b"1\n":
                    raise ValueError(f"short-input {encoding} probe failed under the explicit RLIMIT_AS; "
                                     "the chosen address-space budget is not validated for this build and encoding")
            for name, options, infinite in scenarios:
                query = [*common, *encoding_args, *options, stream.pattern, "-"]
                expected = b"" if "quiet" in name else f"{stream.rows if name == 'count' else 1}\n".encode("ascii")
                timeout = args.early_timeout if infinite else args.timeout
                delay = args.slow_delay if infinite else 0
                reference = run_pipe([rg, *query], stream, infinite=infinite, timeout=timeout,
                                     slow_delay=delay, limit_as_mib=None)
                actual = run_pipe([zgrep, *query], stream, infinite=infinite, timeout=timeout,
                                  slow_delay=delay, limit_as_mib=args.limit_as_mib)
                reference_valid = (valid_process(reference) and reference["returncode"] == 0
                                   and reference["stdout"] == expected
                                   and (not infinite or reference["exited_before_eof"]))
                rss_ok = args.max_rss_mib is None or actual["peak_rss_bytes"] <= args.max_rss_mib * 1024 * 1024
                passed = (reference_valid and valid_process(actual) and actual["returncode"] == 0
                          and actual["stdout"] == reference["stdout"] and rss_ok
                          and (not infinite or actual["exited_before_eof"]))
                report["cases"].append({"name": f"{encoding}-{name}", "encoding": encoding,
                                        "decoding": decoding, "pattern": stream.pattern,
                                        "input_bytes": None if infinite else stream.bytes, "row_bytes": len(stream.row),
                                        "finite_rows": None if infinite else stream.rows, "args": query,
                                        "expected_stdout": expected.decode("ascii"), "reference_valid": reference_valid,
                                        "rss_within_limit": rss_ok if args.max_rss_mib is not None else None,
                                        "passed": passed, "rg": describe(reference), "zgrep": describe(actual)})
                if not passed:
                    status = 1 if reference_valid and status != 2 else 2
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        report["error"] = str(exc)
        status = 2
    integrity_errors = finish_metadata(report)
    if integrity_errors:
        report["binary_integrity_errors"] = integrity_errors
        report["error"] = "; ".join(([report["error"]] if "error" in report else []) + integrity_errors)
        status = 2
    report["environment"]["load_average_end"] = list(os.getloadavg()) if hasattr(os, "getloadavg") else None
    report["seconds"] = time.monotonic() - started
    report["summary"] = {"total": len(report["cases"]), "passed": sum(case["passed"] for case in report["cases"]),
                         "failed": sum(not case["passed"] for case in report["cases"])}
    report["success"] = status == 0
    emit(report, args.output)
    return status


if __name__ == "__main__":
    raise SystemExit(main())
