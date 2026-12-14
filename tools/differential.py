#!/usr/bin/env python3
"""Compare zgrep's observable search behavior against ripgrep.

The corpus lives in a temporary directory. Only stdout bytes and exit status
are compared; stderr is retained for diagnostics because executable names and
error wording legitimately differ. No third-party Python modules are needed.
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import json
import os
from pathlib import Path
import random
import shutil
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass
from datetime import datetime, timezone


@dataclass(frozen=True)
class Case:
    name: str
    args: tuple[str, ...]
    category: str = "deterministic"
    input: bytes | None = None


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
    return errors


def write(root: Path, name: str, data: bytes) -> None:
    path = root / name
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data)


def deterministic_cases(root: Path) -> list[Case]:
    write(root, "lf.txt", (
        "alpha\nbeta alpha\nALPHA\nalpha alpha\nwordalpha alpha_word\n"
        "alpha-omega\n\ncafé 猫\n猫 alpha\nlast omega\n"
    ).encode())
    write(root, "crlf.txt", b"alpha\r\nbeta\r\nALPHA\r\nalpha alpha\r\n")
    write(root, "no-final.txt", b"alpha\nomega alpha")
    write(root, "empty.txt", b"")
    write(root, "only-newline.txt", b"\n")
    write(root, "binary.dat", b"before\nalpha\x00omega\nalpha\n")
    write(root, "nul.dat", "alpha\0beta alpha\0ALPHA\0猫 alpha\0omega".encode())
    write(root, "context.txt", b"one\nalpha\ntwo\nthree\nalpha\nfour\nfive\nsix\nalpha\nseven\n")
    write(root, "multiline.txt", b"head\nalpha\nbeta\nomega\nalpha\nbeta\ntail\nalpha\nalone\nbeta\n")
    write(root, "dash.txt", b"-alpha\nalpha\n")
    write(root, "unicode.txt", "ÉLAN\nélan\nÄpfel\näpfel\n猫\n猫a\na猫\n".encode())
    write(root, "unicode-bytes.txt", "猫😀é\n猫 alpha\n".encode())
    write(root, "patterns/basic.txt", b"alpha\nomega\n")
    write(root, "patterns/no-final.txt", b"alpha\nomega")
    write(root, "patterns/empty.txt", b"")
    write(root, "patterns/blank-line.txt", b"alpha\n\nomega\n")
    write(root, "patterns/crlf.txt", b"alpha\r\nomega\r\n")
    write(root, "patterns/multiline.txt", br"alpha\nbeta" + b"\nomega\n")
    encoding_text = "alpha\ncafé 猫 😀 alpha\nomega\nALPHA\n"
    write(root, "bom/utf8.txt", b"\xef\xbb\xbf" + encoding_text.encode())
    write(root, "bom/utf8-empty.txt", b"\xef\xbb\xbf")
    write(root, "bom/utf8-malformed.txt", b"\xef\xbb\xbfalpha\nbad \xff alpha\n")
    for order, codec, marker in (("le", "utf-16-le", b"\xff\xfe"),
                                  ("be", "utf-16-be", b"\xfe\xff")):
        endian = "little" if order == "le" else "big"
        write(root, f"bom/utf16-{order}.txt", marker + encoding_text.encode(codec))
        write(root, f"bom/utf16-{order}-empty.txt", marker)
        write(root, f"bom/utf16-{order}-no-final.txt", marker + "alpha\n猫 alpha".encode(codec))
        write(root, f"bom/utf16-{order}-crlf.txt", marker + "alpha\r\n猫 alpha\r\n".encode(codec))
        write(root, f"bom/utf16-{order}-content-bom.txt", marker + "\ufeffalpha\n".encode(codec))
        malformed_units = (0xd800, 0x0041, 0x000a, 0xdc00, 0x0042, 0x000a,
                           0xd83d, 0xde00, 0x000a)
        malformed = b"".join(unit.to_bytes(2, endian) for unit in malformed_units)
        write(root, f"bom/utf16-{order}-malformed.txt", marker + "alpha\n".encode(codec) + malformed + b"a")
        write(root, f"bom/utf16-{order}-high-odd-tail.txt", marker + (0xd800).to_bytes(2, endian) + b"a")
        write(root, f"bom/utf16-{order}-low-odd-tail.txt", marker + (0xdc00).to_bytes(2, endian) + b"a")
    write(root, "links-target/root.txt", b"alpha\nomega\n")
    write(root, "links-target/nested/child.txt", b"alpha alpha\n")
    write(root, "links/visible.txt", b"alpha\n")
    (root / "links/file-link.txt").symlink_to("../links-target/root.txt")
    (root / "links/dir-link").symlink_to("../links-target/nested", target_is_directory=True)
    (root / "tree/.git").mkdir(parents=True)
    write(root, "tree/.gitignore", b"ignored.txt\nignored_dir/\n*.skip\n")
    write(root, "tree/.ignore", b"ignored_by_ignore.txt\n")
    for name in (
        "visible.txt", "other.log", "nested/child.txt", "ignored.txt",
        "ignored_by_ignore.txt", "ignored_dir/inside.txt", "hidden.skip",
        ".hidden.txt", ".hidden_dir/child.txt", "猫.txt",
    ):
        write(root, f"tree/{name}", b"alpha\nbeta\nalpha alpha\n")
    write(root, "tree/unmatched.txt", b"omega\n")

    cases: list[Case] = []

    def add(name: str, *args: str) -> None:
        cases.append(Case(name, tuple(args)))

    add("literal", "-F", "alpha", "lf.txt")
    add("regex", "a(lpha|lpha-omega)", "lf.txt")
    add("regex-anchors", "^alpha$", "lf.txt")
    add("regex-class-repeat", "[a-z]+ alpha", "lf.txt")
    add("regex-empty", "", "lf.txt")
    add("fixed-empty", "-F", "", "lf.txt")
    add("insensitive", "-i", "alpha", "lf.txt")
    add("sensitive", "-s", "alpha", "lf.txt")
    add("smart-lower", "-S", "alpha", "lf.txt")
    add("smart-upper", "-S", "ALPHA", "lf.txt")
    add("case-last-wins-sensitive", "-i", "-s", "alpha", "lf.txt")
    add("case-last-wins-insensitive", "-s", "-i", "alpha", "lf.txt")
    add("whole-word", "-w", "alpha", "lf.txt")
    add("fixed-whole-word", "-F", "-w", "alpha", "lf.txt")
    add("whole-line", "-x", "alpha", "lf.txt")
    add("fixed-whole-line", "-F", "-x", "alpha", "lf.txt")
    add("unicode", "猫", "lf.txt")
    add("unicode-word", "-w", "猫", "lf.txt")
    add("unicode-case-insensitive", "-i", "élan", "unicode.txt")
    add("unicode-fixed-insensitive", "-F", "-i", "äpfel", "unicode.txt")
    add("unicode-word-boundary", "-w", "猫", "unicode.txt")
    add("unicode-prefix-offsets", "-n", "-b", "--column", "猫", "lf.txt")
    add("line-numbers", "-n", "alpha", "lf.txt")
    add("byte-offsets", "-b", "alpha", "lf.txt")
    add("column", "--column", "alpha", "lf.txt")
    add("all-prefixes", "-n", "-b", "--column", "alpha", "lf.txt")
    add("only-matching-multiple-occurrences", "-o", "alpha", "lf.txt")
    add("only-matching-byte-offsets", "-o", "-b", "alpha", "lf.txt")
    add("only-matching-column", "-o", "--column", "alpha", "lf.txt")
    add("only-matching-all-prefixes", "-o", "-n", "-b", "--column", "alpha", "lf.txt")
    add("only-matching-unicode-prefixes", "-o", "-n", "-b", "--column", "猫", "lf.txt")
    add("only-matching-multiple-patterns", "-o", "-e", "alpha", "-e", "omega", "lf.txt")
    add("only-matching-empty-regex", "-o", "", "unicode-bytes.txt")
    add("only-matching-empty-fixed", "-o", "-F", "", "unicode-bytes.txt")
    add("only-matching-inverted", "-o", "-v", "alpha", "lf.txt")
    add("only-matching-inverted-prefixes", "-o", "-v", "-n", "-b", "--column", "alpha", "lf.txt")
    add("only-matching-crlf", "-o", "--crlf", "-n", "-b", "--column", "alpha", "crlf.txt")
    add("only-matching-null-data", "-o", "--null-data", "-n", "-b", "--column", "alpha", "nul.dat")
    add("only-matching-null-data-empty", "-o", "--null-data", "", "nul.dat")
    add("only-matching-unterminated", "-o", "-b", "alpha", "no-final.txt")
    add("inverted", "-v", "alpha", "lf.txt")
    add("inverted-prefixes", "-v", "-n", "-b", "--column", "alpha", "lf.txt")
    add("count-lines", "-c", "alpha", "lf.txt")
    add("count-occurrences", "--count-matches", "alpha", "lf.txt")
    add("count-inverted-lines", "-v", "-c", "alpha", "lf.txt")
    add("count-inverted-occurrences", "-v", "--count-matches", "alpha", "lf.txt")
    add("count-empty-regex", "--count-matches", "", "lf.txt")
    add("empty-unicode-regex-count", "--count-matches", "", "unicode-bytes.txt")
    add("empty-unicode-fixed-count", "-F", "--count-matches", "", "unicode-bytes.txt")
    add("empty-unicode-bytes-count", "--no-unicode", "--count-matches", "", "unicode-bytes.txt")
    add("empty-unicode-prefixes", "-n", "-b", "--column", "", "unicode-bytes.txt")
    add("no-match", "absent", "lf.txt")
    add("no-match-count", "-c", "absent", "lf.txt")
    add("empty-file", "alpha", "empty.txt")
    add("empty-pattern-empty-file", "", "empty.txt")
    add("empty-pattern-one-newline", "", "only-newline.txt")
    add("unterminated-line", "-n", "-b", "--column", "alpha", "no-final.txt")
    add("crlf-default", "-n", "-b", "alpha", "crlf.txt")
    add("crlf-mode", "--crlf", "-n", "-b", "--column", "alpha", "crlf.txt")
    add("crlf-anchors", "--crlf", "^alpha$", "crlf.txt")
    add("binary-as-text", "-a", "-n", "-b", "alpha", "binary.dat")
    add("nul-records", "--null-data", "alpha", "nul.dat")
    add("nul-record-prefixes", "--null-data", "-n", "-b", "--column", "alpha", "nul.dat")
    add("nul-record-inverted", "--null-data", "-v", "alpha", "nul.dat")
    add("nul-record-count", "--null-data", "--count-matches", "alpha", "nul.dat")
    add("multiple-patterns", "-e", "alpha", "-e", "omega", "lf.txt")
    add("multiple-fixed-patterns", "-F", "-e", "alpha", "-e", "猫", "lf.txt")
    add("multiple-pattern-count", "--count-matches", "-e", "alpha", "-e", "omega", "lf.txt")
    add("literal-newline-pattern-error", "-e", "alpha\nomega", "lf.txt")
    add("literal-newline-fixed-pattern-error", "-F", "-e", "alpha\nomega", "lf.txt")
    add("literal-newline-positional-error", "alpha\nomega", "lf.txt")
    add("literal-newline-pattern-count-error", "--count-matches", "-e", "alpha\nomega", "lf.txt")
    add("literal-newline-pattern-empty-error", "-e", "alpha\n", "lf.txt")
    add("multiple-pattern-literal-newline-error", "-e", "alpha", "-e", "beta\nomega", "lf.txt")
    add("pattern-file-basic", "-f", "patterns/basic.txt", "lf.txt")
    add("pattern-file-no-final", "-f", "patterns/no-final.txt", "lf.txt")
    add("pattern-file-empty", "-f", "patterns/empty.txt", "lf.txt")
    add("pattern-file-empty-inverted", "-v", "-c", "-f", "patterns/empty.txt", "lf.txt")
    add("pattern-file-empty-with-explicit", "-f", "patterns/empty.txt", "-e", "alpha", "lf.txt")
    add("pattern-file-empty-with-file", "-f", "patterns/empty.txt", "-f", "patterns/basic.txt", "lf.txt")
    add("pattern-file-blank-line", "-f", "patterns/blank-line.txt", "lf.txt")
    add("pattern-file-crlf", "-f", "patterns/crlf.txt", "lf.txt")
    add("pattern-file-count", "--count-matches", "-f", "patterns/basic.txt", "lf.txt")
    add("pattern-file-with-explicit", "-f", "patterns/no-final.txt", "-e", "猫", "lf.txt")
    add("pattern-file-fixed", "-F", "-f", "patterns/basic.txt", "lf.txt")
    add("pattern-file-multiline", "-U", "-n", "-f", "patterns/multiline.txt", "multiline.txt")
    add("pattern-file-missing", "-f", "patterns/missing.txt", "lf.txt")
    add("dash-pattern", "-e", "-alpha", "dash.txt")
    add("quiet-match", "-q", "alpha", "lf.txt")
    add("quiet-absent", "-q", "absent", "lf.txt")
    add("files-with-matches", "-l", "alpha", "lf.txt", "empty.txt", "no-final.txt")
    add("files-without-matches", "--files-without-match", "alpha", "lf.txt", "empty.txt", "no-final.txt")
    add("files-without-none", "--files-without-match", "alpha", "lf.txt")
    add("multiple-paths", "alpha", "lf.txt", "no-final.txt")
    add("multiple-prefixes", "-n", "-b", "--column", "alpha", "lf.txt", "no-final.txt")
    add("multiple-count", "-c", "alpha", "lf.txt", "empty.txt", "no-final.txt")
    add("suppress-filename", "--no-filename", "alpha", "lf.txt", "no-final.txt")
    add("suppress-filename-overrides-force", "--with-filename", "--no-filename", "alpha", "lf.txt", "no-final.txt")
    add("force-filename", "--with-filename", "alpha", "lf.txt")
    add("force-filename-short", "-H", "alpha", "lf.txt")
    add("after-context", "-A", "1", "-n", "alpha", "context.txt")
    add("before-context", "-B", "1", "-n", "alpha", "context.txt")
    add("both-context-separated", "-C", "1", "-n", "alpha", "context.txt")
    add("context-deduplicated", "-C", "2", "-n", "-b", "--column", "alpha", "context.txt")
    add("context-inverted", "-v", "-C", "1", "-n", "alpha", "context.txt")
    add("context-multiple-files", "-C", "1", "alpha", "context.txt", "no-final.txt")
    add("maximum-one", "-m", "1", "alpha", "lf.txt")
    add("maximum-count", "-m", "2", "-c", "alpha", "lf.txt")
    add("maximum-occurrences", "-m", "2", "--count-matches", "alpha", "lf.txt")
    add("maximum-after-context", "-m", "1", "-C", "2", "-n", "alpha", "context.txt")
    add("maximum-zero", "-m", "0", "alpha", "lf.txt")
    add("multiline-fixed-literal-newline", "-U", "-F", "alpha\nbeta", "multiline.txt")
    add("multiline-regex-literal-newline", "-U", "-n", "-b", "--column", "alpha\nbeta", "multiline.txt")
    add("multiline-multiple-patterns-with-newline", "-U", "-n", "-e", "alpha\nbeta", "-e", "omega", "multiline.txt")
    add("multiline-regex", "-U", "-n", "-b", "--column", r"alpha\nbeta", "multiline.txt")
    add("multiline-regex-count", "-U", "--count-matches", r"alpha\nbeta", "multiline.txt")
    add("multiline-regex-limit", "-U", "-m", "1", "-n", r"alpha\nbeta", "multiline.txt")
    add("multiline-only-matching-spanning", "-U", "-o", r"alpha\nbeta", "multiline.txt")
    add("multiline-only-matching-prefixes", "-U", "-o", "-n", "-b", "--column", r"alpha\nbeta", "multiline.txt")
    add("multiline-only-matching-literal-newline", "-U", "-F", "-o", "-n", "-b", "--column", "alpha\nbeta", "multiline.txt")
    add("multiline-only-matching-dotall", "-U", "--multiline-dotall", "-o", "-n", "-b", "--column", "alpha.*omega", "multiline.txt")
    add("multiline-only-matching-empty", "-U", "-o", "", "multiline.txt")
    add("multiline-only-matching-inverted", "-U", "-o", "-v", r"alpha\nbeta", "multiline.txt")
    add("multiline-dotall", "-U", "--multiline-dotall", "-n", "alpha.*omega", "multiline.txt")
    add("multiline-dotall-needs-U", "--multiline-dotall", "-n", "alpha.*omega", "multiline.txt")
    add("directory-default-ignore", "alpha", "tree")
    add("directory-hidden", "--hidden", "alpha", "tree")
    add("directory-no-ignore", "--no-ignore", "alpha", "tree")
    add("directory-all", "--hidden", "--no-ignore", "alpha", "tree")
    add("directory-glob", "-g", "*.txt", "alpha", "tree")
    add("directory-glob-exclude", "-g", "*.txt", "-g", "!nested/**", "alpha", "tree")
    add("directory-glob-unignores", "-g", "ignored.txt", "alpha", "tree")
    add("directory-explicit-ignored", "alpha", "tree/ignored.txt")
    add("directory-counts", "-c", "alpha", "tree")
    add("directory-files-without", "--files-without-match", "alpha", "tree")
    add("list-files", "--files", "tree")
    add("list-files-all", "--files", "--hidden", "--no-ignore", "tree")
    add("list-files-glob", "--files", "-g", "*.txt", "tree")
    add("symlink-directory-default", "alpha", "links")
    add("symlink-directory-follow-short", "-L", "alpha", "links")
    add("symlink-directory-follow-long", "--follow", "alpha", "links")
    add("symlink-file-explicit", "alpha", "links/file-link.txt")
    add("symlink-directory-explicit", "alpha", "links/dir-link")
    add("symlink-list-files-follow", "--files", "-L", "links")
    add("bom-utf8-prefixes", "-n", "-b", "--column", "alpha", "bom/utf8.txt")
    add("bom-utf8-empty", "", "bom/utf8-empty.txt")
    add("bom-utf8-malformed", "-a", "-n", "-b", "alpha", "bom/utf8-malformed.txt")
    for order in ("le", "be"):
        add(f"bom-utf16-{order}-prefixes", "-n", "-b", "--column", "alpha", f"bom/utf16-{order}.txt")
        add(f"bom-utf16-{order}-unicode", "猫", f"bom/utf16-{order}.txt")
        add(f"bom-utf16-{order}-empty-count", "--count-matches", "", f"bom/utf16-{order}.txt")
        add(f"bom-utf16-{order}-empty-file", "", f"bom/utf16-{order}-empty.txt")
        add(f"bom-utf16-{order}-no-final", "-n", "-b", "alpha", f"bom/utf16-{order}-no-final.txt")
        add(f"bom-utf16-{order}-crlf", "--crlf", "-n", "-b", "^alpha$", f"bom/utf16-{order}-crlf.txt")
        add(f"bom-utf16-{order}-content-bom", "\ufeffalpha", f"bom/utf16-{order}-content-bom.txt")
        add(f"bom-utf16-{order}-malformed", "-n", "-b", "--column", "�", f"bom/utf16-{order}-malformed.txt")
        add(f"bom-utf16-{order}-malformed-count", "--count-matches", "�", f"bom/utf16-{order}-malformed.txt")
        add(f"bom-utf16-{order}-malformed-empty-count", "--count-matches", "", f"bom/utf16-{order}-malformed.txt")
        add(f"bom-utf16-{order}-high-odd-tail", "--count-matches", "�", f"bom/utf16-{order}-high-odd-tail.txt")
        add(f"bom-utf16-{order}-low-odd-tail", "--count-matches", "�", f"bom/utf16-{order}-low-odd-tail.txt")
    add("missing-path-error", "alpha", "missing.txt")
    add("missing-path-with-match", "alpha", "lf.txt", "missing.txt")
    add("invalid-regex-error", "[", "lf.txt")
    return cases


def stream_cases(root: Path) -> list[Case]:
    """Exercise real pipes and explicit file reads with the same query options."""
    write(root, "stream/large-line.txt", b"x" * 65534 + b"alpha" + b"y" * 131072 + b" alpha\nomega\n")
    write(root, "stream/many-lines.txt", b"alpha beta\n" * 9000)
    write(root, "stream/large-nul.dat", b"omega\0" * 12000 + b"alpha alpha\0last")
    write(root, "stream/utf8-boundary.txt", b"x" * 65535 + "猫 alpha\n".encode())
    for order in ("le", "be"):
        marker = b"\xff\xfe" if order == "le" else b"\xfe\xff"
        text = "x" * 32766 + "😀 alpha\n猫 alpha\n"
        write(root, f"stream/utf16-{order}-boundary.txt", marker + text.encode(f"utf-16-{order}"))
    variants = [
        ("lf-prefixes", "lf.txt", ("-n", "-b", "--column", "alpha")),
        ("lf-count", "lf.txt", ("-c", "alpha")),
        ("lf-max-count", "lf.txt", ("-m", "1", "-c", "alpha")),
        ("lf-quiet", "lf.txt", ("-q", "alpha")),
        ("lf-only-matching", "lf.txt", ("-o", "-n", "-b", "--column", "alpha")),
        ("lf-inverted-count", "lf.txt", ("-v", "-c", "alpha")),
        ("lf-filename", "lf.txt", ("-H", "alpha")),
        ("empty", "empty.txt", ("alpha",)),
        ("no-final", "no-final.txt", ("-n", "-b", "--column", "alpha")),
        ("crlf", "crlf.txt", ("--crlf", "-n", "-b", "--column", "alpha")),
        ("null-records", "nul.dat", ("--null-data", "-n", "-b", "--column", "alpha")),
        ("null-count", "nul.dat", ("--null-data", "--count-matches", "alpha")),
        ("null-context", "nul.dat", ("--null-data", "-A", "1", "-n", "alpha")),
        ("unicode", "unicode.txt", ("-i", "-w", "élan")),
        ("utf8-bom", "bom/utf8.txt", ("-n", "-b", "--column", "alpha")),
        ("utf8-malformed", "bom/utf8-malformed.txt", ("-a", "-n", "-b", "alpha")),
        ("utf16-le", "bom/utf16-le.txt", ("-n", "-b", "--column", "alpha")),
        ("utf16-be", "bom/utf16-be.txt", ("-n", "-b", "--column", "alpha")),
        ("utf16-le-malformed", "bom/utf16-le-malformed.txt", ("--count-matches", "�")),
        ("utf16-be-malformed", "bom/utf16-be-malformed.txt", ("-n", "-b", "�")),
        ("utf16-high-odd", "bom/utf16-le-high-odd-tail.txt", ("--count-matches", "�")),
        ("utf16-low-odd", "bom/utf16-be-low-odd-tail.txt", ("--count-matches", "�")),
        ("utf16-empty", "bom/utf16-le-empty.txt", ("--count-matches", "")),
        ("context", "context.txt", ("-C", "2", "-n", "-b", "--column", "alpha")),
        ("max-after-context", "context.txt", ("-m", "1", "-A", "2", "-n", "alpha")),
        ("large-line-occurrences", "stream/large-line.txt", ("-a", "-F", "-o", "-n", "-b", "--column", "alpha")),
        ("large-line-count", "stream/large-line.txt", ("-a", "-c", "alpha")),
        ("large-null-count", "stream/large-nul.dat", ("--null-data", "--count-matches", "alpha")),
        ("many-lines-count", "stream/many-lines.txt", ("-c", "alpha")),
        ("many-lines-max-count", "stream/many-lines.txt", ("-m", "1", "-c", "alpha")),
        ("utf8-boundary", "stream/utf8-boundary.txt", ("-o", "-n", "-b", "--column", "猫")),
        ("utf16-le-boundary", "stream/utf16-le-boundary.txt", ("-o", "-n", "-b", "--column", "😀")),
        ("utf16-be-boundary", "stream/utf16-be-boundary.txt", ("-o", "-n", "-b", "--column", "😀")),
        ("pattern-file", "lf.txt", ("-f", "patterns/no-final.txt")),
        ("pattern-file-empty", "lf.txt", ("-f", "patterns/empty.txt")),
        ("multiline", "multiline.txt", ("-U", "-o", "-n", "-b", "--column", r"alpha\nbeta")),
    ]
    cases = []
    for name, path, options in variants:
        cases.append(Case(f"stream-file-{name}", ("--no-mmap", *options, path)))
        cases.append(Case(f"stream-stdin-{name}", ("--no-mmap", *options, "-"), input=(root / path).read_bytes()))
    cases.append(Case("stream-stdin-implicit", ("--no-mmap", "-n", "-e", "alpha"), input=(root / "lf.txt").read_bytes()))
    cases.append(Case("stream-stdin-implicit-filename", ("--no-mmap", "-H", "-e", "alpha"), input=(root / "lf.txt").read_bytes()))
    cases.append(Case("stream-stdin-and-file", ("--no-mmap", "-H", "alpha", "-", "lf.txt"), input=(root / "lf.txt").read_bytes()))
    return cases


def binary_cases(root: Path) -> list[Case]:
    """Keep late-NUL checks on files; short stdin payloads fit one pipe write."""
    small = b"before\nalpha\0omega\nalpha\n"
    late = b"alpha\n" + b"filler\n" * 11000 + b"after\0tail\nalpha\n"
    write(root, "binary/explicit-small.dat", small)
    write(root, "binary/implicit/small.dat", small)
    write(root, "binary/nomatch.dat", b"before\nomega\0tail\n")
    write(root, "binary/late.dat", late)
    write(root, "binary/implicit-late/late.dat", late)
    write(root, "binary/context.dat", b"head\nalpha\nctx-before\ndata\0tail\nctx-after\nalpha\nend\n")
    write(root, "binary/raw.dat", b"\xffalpha\0omega\n\xfealpha\n")
    write(root, "binary/multiline.dat", b"head\nalpha\nbeta\0omega\nend\n")
    cases = []

    def add(name: str, *args: str, input_data: bytes | None = None) -> None:
        cases.append(Case(f"binary-{name}", tuple(args), input=input_data))

    explicit, implicit = "binary/explicit-small.dat", "binary/implicit"
    add("explicit-default", "alpha", explicit)
    add("explicit-no-mmap", "--no-mmap", "alpha", explicit)
    add("explicit-mmap", "--mmap", "alpha", explicit)
    add("implicit-default", "alpha", implicit)
    add("implicit-no-mmap", "--no-mmap", "alpha", implicit)
    add("implicit-mmap", "--mmap", "alpha", implicit)
    add("stdin-default", "alpha", "-", input_data=small)
    add("stdin-no-mmap", "--no-mmap", "alpha", "-", input_data=small)
    add("explicit-convert", "--binary", "alpha", explicit)
    add("implicit-convert", "--binary", "alpha", implicit)
    add("stdin-convert", "--binary", "alpha", "-", input_data=small)
    add("explicit-convert-mmap", "--binary", "--mmap", "alpha", explicit)
    add("explicit-count", "-c", "alpha", explicit)
    add("explicit-convert-count", "--binary", "-c", "alpha", explicit)
    add("implicit-count", "-c", "alpha", implicit)
    add("implicit-convert-count", "--binary", "-c", "alpha", implicit)
    add("stdin-count", "-c", "alpha", "-", input_data=small)
    add("explicit-quiet", "-q", "alpha", explicit)
    add("implicit-quiet", "-q", "alpha", implicit)
    add("stdin-quiet", "-q", "alpha", "-", input_data=small)
    add("explicit-list", "-l", "alpha", explicit)
    add("implicit-list", "-l", "alpha", implicit)
    add("explicit-convert-list-null", "--binary", "-l", "-0", "alpha", explicit)
    add("explicit-without", "--files-without-match", "alpha", explicit)
    add("implicit-without", "--files-without-match", "alpha", implicit)
    add("nomatch-without-null", "--files-without-match", "-0", "alpha", "binary/nomatch.dat")
    add("after-context", "-A", "2", "-n", "alpha", "binary/context.dat")
    add("before-context", "-B", "2", "-n", "alpha", "binary/context.dat")
    add("convert-context", "--binary", "-C", "2", "-n", "alpha", "binary/context.dat")
    add("late-implicit", "--no-mmap", "alpha", "binary/implicit-late")
    add("late-explicit-default", "alpha", "binary/late.dat")
    add("late-explicit-default-count", "-c", "alpha", "binary/late.dat")
    add("late-explicit-no-mmap", "--no-mmap", "alpha", "binary/late.dat")
    add("late-explicit-mmap", "--mmap", "alpha", "binary/late.dat")
    add("late-convert", "--binary", "--no-mmap", "alpha", "binary/late.dat")
    add("late-implicit-count", "--no-mmap", "-c", "alpha", "binary/implicit-late")
    add("late-implicit-quiet", "--no-mmap", "-q", "alpha", "binary/implicit-late")
    add("late-implicit-without", "--no-mmap", "--files-without-match", "alpha", "binary/implicit-late")
    add("late-explicit-count", "--no-mmap", "-c", "alpha", "binary/late.dat")
    add("suppress-filename", "-I", "alpha", implicit)
    add("null-filename-convert", "-0", "--binary", "alpha", implicit)
    add("late-no-messages", "--no-mmap", "--no-messages", "alpha", "binary/implicit-late")
    add("raw-text-bytes", "-a", "-n", "-b", "alpha", "binary/raw.dat")
    add("multiline-raw-nul", "-a", "-U", "-n", "-b", r"alpha\nbeta\x00omega", "binary/multiline.dat")
    add("nul-pattern-forbidden", r"\x00", explicit)
    add("nul-pattern-convert-forbidden", "--binary", r"\x00", explicit)
    add("nul-pattern-text", "-a", "-o", "-b", r"\x00", explicit)
    add("nul-pattern-null-data", "-a", "-U", "--null-data", r"\x00", explicit)
    add("text-then-convert", "-a", "--binary", "alpha", explicit)
    add("convert-then-text", "--binary", "-a", "alpha", explicit)
    return cases


def randomized_cases(root: Path, seed: int, count: int) -> list[Case]:
    rng = random.Random(seed)
    words = ["alpha", "ALPHA", "Alpha", "beta", "needle", "NEEDLE", "omega",
             "alpha_word", "wordalpha", "123", "42", "猫", "café", "é", "x"]
    literals = ["alpha", "ALPHA", "beta", "needle", "猫", "é", "absent", "a"]
    regexes = ["alpha", "alpha|beta", "n[eE]+dle", "^alpha", "beta$", "[0-9]+",
               "a.*a", "^$", "a(lpha)?", "猫|beta"]
    cases: list[Case] = []
    for index in range(count):
        nul = rng.randrange(12) == 0
        crlf = not nul and rng.randrange(4) == 0
        separator = b"\0" if nul else b"\r\n" if crlf else b"\n"
        lines = []
        for _ in range(rng.randrange(0, 41)):
            line = " ".join(rng.choice(words) for _ in range(rng.randrange(0, 8)))
            if rng.randrange(4) == 0:
                line = rng.choice(["-", "(", " "]) + line + rng.choice(["!", ")", " "])
            lines.append(line.encode())
        data = separator.join(lines)
        if lines and rng.randrange(4) != 0:
            data += separator
        path = f"random/{index:05d}.txt"
        write(root, path, data)
        fixed = rng.choice([True, False])
        pattern = rng.choice(literals if fixed else regexes)
        args: list[str] = ["-F"] if fixed else []
        if nul:
            args.append("--null-data")
        elif crlf and rng.choice([True, False]):
            args.append("--crlf")
        case_mode = rng.choice([None, "-i", "-s", "-S"])
        if case_mode:
            args.append(case_mode)
        boundary = rng.choice([None, None, "-w", "-x"])
        if boundary:
            args.append(boundary)
        if rng.randrange(4) == 0:
            args.append("-v")
        output_mode = rng.choice(["lines", "lines", "count", "occurrences", "quiet", "list", "unmatched", "context"])
        mode_flag = {"count": "-c", "occurrences": "--count-matches", "quiet": "-q",
                     "list": "-l", "unmatched": "--files-without-match"}.get(output_mode)
        if mode_flag:
            args.append(mode_flag)
        if output_mode == "context":
            args += [rng.choice(["-A", "-B", "-C"]), str(rng.randrange(1, 4))]
        if rng.randrange(5) == 0:
            args += ["-m", str(rng.randrange(0, 5))]
        for flag in ["-n", "-b", "--column", "-H"]:
            if rng.randrange(3) == 0:
                args.append(flag)
        args += ["-e", pattern]
        if rng.randrange(8) == 0:
            args += ["-e", rng.choice(literals if fixed else regexes)]
        args.append(path)
        cases.append(Case(f"random-{index:05d}", tuple(args), "randomized"))
    return cases


def run(command: list[str], cwd: Path, timeout: float, input_data: bytes | None = None) -> dict:
    started = time.perf_counter()
    try:
        environment = dict(os.environ)
        environment.pop("RIPGREP_CONFIG_PATH", None)
        result = subprocess.run(command, cwd=cwd, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, timeout=timeout, check=False,
                                env=environment, input=input_data)
        return {"returncode": result.returncode, "stdout": result.stdout,
                "stderr": result.stderr, "seconds": time.perf_counter() - started,
                "timed_out": False}
    except subprocess.TimeoutExpired as exc:
        return {"returncode": None, "stdout": exc.stdout or b"", "stderr": exc.stderr or b"",
                "seconds": time.perf_counter() - started, "timed_out": True}


def describe_result(result: dict, include_bytes: bool = False) -> dict:
    out = result["stdout"]
    described = {"returncode": result["returncode"], "stdout_bytes": len(out),
                 "stdout_sha256": hashlib.sha256(out).hexdigest(),
                 "seconds": result["seconds"], "timed_out": result["timed_out"]}
    if include_bytes:
        described.update(stdout=out.decode("utf-8", errors="backslashreplace"),
                         stdout_base64=base64.b64encode(out).decode("ascii"),
                         stderr=result["stderr"].decode("utf-8", errors="backslashreplace"))
    return described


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
    parser.add_argument("--random-cases", type=int, default=200)
    parser.add_argument("--seed", type=int, default=20261214)
    parser.add_argument("--timeout", type=float, default=15.0, help="seconds per process")
    parser.add_argument("--output", help="also write the JSON report to this path")
    parser.add_argument("--case", action="append", default=[], help="run only case names containing this text; repeatable")
    args = parser.parse_args()
    if args.random_cases < 0 or args.timeout <= 0:
        parser.error("--random-cases must be nonnegative and --timeout must be positive")
    started = time.perf_counter()
    report = {"schema_version": 1, "suite_version": 5, "kind": "zgrep-ripgrep-differential",
              "started_at_utc": utc_now()}
    try:
        zgrep, rg = executable(args.zgrep), executable(args.rg)
        report.update(zgrep=zgrep, rg=rg)
        report["executables"] = {"zgrep": {"path": zgrep}, "rg": {"path": rg}}
        for binary in report["executables"].values():
            binary["sha256_start"] = file_sha256(binary["path"])
        with tempfile.TemporaryDirectory(prefix="zgrep-differential-") as temporary:
            root = Path(temporary)
            versions = {}
            for name, path in (("rg", rg), ("zgrep", zgrep)):
                version = run([path, "--version"], root, args.timeout)
                versions[name] = {"returncode": version["returncode"],
                                  "stdout": version["stdout"].decode("utf-8", errors="backslashreplace"),
                                  "stderr": version["stderr"].decode("utf-8", errors="backslashreplace")}
            cases = (deterministic_cases(root) + stream_cases(root) + binary_cases(root)
                     + randomized_cases(root, args.seed, args.random_cases))
            if args.case:
                cases = [case for case in cases if any(text in case.name for text in args.case)]
                if not cases:
                    raise ValueError("no case names match --case")
            common = ["--color=never", "--no-heading", "--threads=1", "--sort=path"]
            results = []
            failures = []
            for case in cases:
                reference = run([rg, *common, *case.args], root, args.timeout, case.input)
                actual = run([zgrep, *common, *case.args], root, args.timeout, case.input)
                passed = (not reference["timed_out"] and not actual["timed_out"]
                          and actual["returncode"] == reference["returncode"]
                          and actual["stdout"] == reference["stdout"])
                record = {"name": case.name, "category": case.category,
                          "args": list(case.args), "passed": passed,
                          "rg": describe_result(reference, not passed),
                          "zgrep": describe_result(actual, not passed)}
                if case.input is not None:
                    record["stdin"] = {"bytes": len(case.input), "sha256": hashlib.sha256(case.input).hexdigest()}
                results.append(record)
                if not passed:
                    failures.append(record)
            report.update({"seed": args.seed,
                      "versions": versions,
                      "environment": {"python": sys.version.split()[0], "platform": sys.platform},
                      "comparison": "exact stdout bytes and exit status; stderr diagnostic only",
                      "common_args": common,
                      "summary": {"total": len(cases), "passed": len(cases) - len(failures),
                                  "failed": len(failures),
                                  "deterministic": sum(c.category == "deterministic" for c in cases),
                                  "stream": sum(c.name.startswith("stream-") for c in cases),
                                  "binary": sum(c.name.startswith("binary-") for c in cases),
                                  "randomized": sum(c.category == "randomized" for c in cases),
                                  "seconds": time.perf_counter() - started},
                      "failures": failures, "cases": results})
            status = 1 if failures else 0
    except (OSError, ValueError) as exc:
        report["error"] = str(exc)
        status = 2
    integrity_errors = finish_metadata(report)
    if integrity_errors:
        report["binary_integrity_errors"] = integrity_errors
        report["error"] = "; ".join(([report["error"]] if "error" in report else []) + integrity_errors)
        status = 2
    report["success"] = status == 0
    if "summary" in report:
        report["summary"]["seconds"] = time.perf_counter() - started
    emit(report, args.output)
    return status


if __name__ == "__main__":
    raise SystemExit(main())
