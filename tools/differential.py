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
import re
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
    cwd: str = "."
    env: dict[str, str | None] | None = None
    comparison: str = "bytes"
    note: str | None = None


# Encoding names and aliases are factual data from encoding_rs 0.8.44's
# generated LABELS_SORTED/ENCODINGS_IN_LABEL_SORT tables. Replacement labels
# are excluded by ripgrep's for_label_no_replacement lookup.
ENCODING_SPECS = {
    "big5": ("big5", "中文"), "euc-jp": ("euc_jp", "日本"),
    "euc-kr": ("cp949", "갂한글"), "gb18030": ("gb18030", "中文😀"),
    "gbk": ("gbk", "中文"), "ibm866": ("cp866", "Бя"),
    "iso-2022-jp": ("iso2022_jp", "日本"),
    "iso-8859-2": ("iso8859_2", "ĄŁ"), "iso-8859-3": ("iso8859_3", "Ħħ"),
    "iso-8859-4": ("iso8859_4", "Āĸ"), "iso-8859-5": ("iso8859_5", "Бя"),
    "iso-8859-6": ("iso8859_6", "الع"), "iso-8859-7": ("iso8859_7", "Ωά"),
    "iso-8859-8": ("iso8859_8", "אב"), "iso-8859-8-i": ("iso8859_8", "אב"),
    "iso-8859-10": ("iso8859_10", "Ŋū"), "iso-8859-13": ("iso8859_13", "ĄŪ"),
    "iso-8859-14": ("iso8859_14", "Ŵŷ"), "iso-8859-15": ("iso8859_15", "€Œ"),
    "iso-8859-16": ("iso8859_16", "ȘȚ"), "koi8-r": ("koi8_r", "Бя"),
    "koi8-u": ("koi8_u", "ії"), "macintosh": ("mac_roman", "éΩ"),
    "shift_jis": ("cp932", "日本"), "utf-16be": ("utf-16-be", "猫😀"),
    "utf-16le": ("utf-16-le", "猫😀"), "utf-8": ("utf-8", "猫😀"),
    "windows-1250": ("cp1250", "ĄŁ"), "windows-1251": ("cp1251", "Бя"),
    "windows-1252": ("cp1252", "€é"), "windows-1253": ("cp1253", "€Ωά"),
    "windows-1254": ("cp1254", "€İğ"), "windows-1255": ("cp1255", "€אב"),
    "windows-1256": ("cp1256", "الع"), "windows-1257": ("cp1257", "€ĄŪ"),
    "windows-1258": ("cp1258", "Đơ"), "windows-874": ("cp874", "€ไทย"),
    "x-mac-cyrillic": ("mac_cyrillic", "Бя"),
    "x-user-defined": (None, "\uf780\uf7ff"),
}

ENCODING_LABELS = {
    "big5": "big5 csbig5 cn-big5 x-x-big5 big5-hkscs",
    "euc-jp": "euc-jp x-euc-jp cseucpkdfmtjapanese",
    "euc-kr": "korean euc-kr ksc5601 cseuckr ksc_5601 iso-ir-149 windows-949 csksc56011987 ks_c_5601-1987 ks_c_5601-1989",
    "gb18030": "gb18030", "gbk": "gbk x-gbk gb2312 gb_2312 chinese csgb2312 iso-ir-58 gb_2312-80 csiso58gb231280",
    "ibm866": "866 cp866 ibm866 csibm866", "iso-2022-jp": "iso-2022-jp csiso2022jp",
    "iso-8859-10": "l6 latin6 iso885910 iso8859-10 iso-ir-157 iso-8859-10 csisolatin6",
    "iso-8859-13": "iso885913 iso8859-13 iso-8859-13", "iso-8859-14": "iso885914 iso8859-14 iso-8859-14",
    "iso-8859-15": "l9 iso885915 iso8859-15 iso-8859-15 iso_8859-15 csisolatin9", "iso-8859-16": "iso-8859-16",
    "iso-8859-2": "l2 latin2 iso88592 iso8859-2 iso-ir-101 iso-8859-2 iso_8859-2 csisolatin2 iso_8859-2:1987",
    "iso-8859-3": "l3 latin3 iso88593 iso8859-3 iso-8859-3 iso_8859-3 iso-ir-109 csisolatin3 iso_8859-3:1988",
    "iso-8859-4": "l4 latin4 iso88594 iso8859-4 iso-ir-110 iso-8859-4 iso_8859-4 csisolatin4 iso_8859-4:1988",
    "iso-8859-5": "iso88595 cyrillic iso8859-5 iso-ir-144 iso-8859-5 iso_8859-5 iso_8859-5:1988 csisolatincyrillic",
    "iso-8859-6": "arabic ecma-114 iso88596 asmo-708 iso8859-6 iso-8859-6 iso_8859-6 iso-ir-127 csiso88596e csiso88596i iso-8859-6-e iso-8859-6-i iso_8859-6:1987 csisolatinarabic",
    "iso-8859-7": "greek greek8 iso88597 ecma-118 elot_928 iso8859-7 iso-ir-126 iso-8859-7 iso_8859-7 sun_eu_greek iso_8859-7:1987 csisolatingreek",
    "iso-8859-8": "visual hebrew iso88598 iso8859-8 iso-8859-8 iso_8859-8 iso-ir-138 csiso88598e iso-8859-8-e iso_8859-8:1988 csisolatinhebrew",
    "iso-8859-8-i": "logical csiso88598i iso-8859-8-i", "koi8-r": "koi koi8 koi8-r koi8_r cskoi8r", "koi8-u": "koi8-u koi8-ru",
    "macintosh": "mac macintosh csmacintosh x-mac-roman", "shift_jis": "sjis ms932 x-sjis ms_kanji shift-jis shift_jis csshiftjis windows-31j",
    "utf-16be": "utf-16be unicodefffe", "utf-16le": "ucs-2 utf-16 unicode utf-16le csunicode unicodefeff iso-10646-ucs-2",
    "utf-8": "utf8 utf-8 unicode20utf8 unicode11utf8 x-unicode20utf8 unicode-1-1-utf-8",
    "windows-1250": "cp1250 x-cp1250 windows-1250", "windows-1251": "cp1251 x-cp1251 windows-1251",
    "windows-1252": "l1 cp819 ascii latin1 cp1252 ibm819 iso88591 x-cp1252 us-ascii iso8859-1 iso-ir-100 iso-8859-1 iso_8859-1 csisolatin1 windows-1252 ansi_x3.4-1968 iso_8859-1:1987",
    "windows-1253": "cp1253 x-cp1253 windows-1253",
    "windows-1254": "l5 cp1254 latin5 x-cp1254 iso88599 iso8859-9 iso-ir-148 iso-8859-9 iso_8859-9 csisolatin5 windows-1254 iso_8859-9:1989",
    "windows-1255": "cp1255 x-cp1255 windows-1255", "windows-1256": "cp1256 x-cp1256 windows-1256",
    "windows-1257": "cp1257 x-cp1257 windows-1257", "windows-1258": "cp1258 x-cp1258 windows-1258",
    "windows-874": "tis-620 dos-874 iso885911 iso8859-11 iso-8859-11 windows-874",
    "x-mac-cyrillic": "x-mac-cyrillic x-mac-ukrainian", "x-user-defined": "x-user-defined",
}

REPLACEMENT_LABELS = ("hz-gb-2312", "iso-2022-cn", "iso-2022-kr", "csiso2022kr", "replacement", "iso-2022-cn-ext")


def encode_fixture(encoding: str, text: str) -> bytes:
    codec = ENCODING_SPECS[encoding][0]
    if codec is not None:
        return text.encode(codec)
    output = bytearray()
    for char in text:
        codepoint = ord(char)
        if codepoint < 128:
            output.append(codepoint)
        elif 0xf780 <= codepoint <= 0xf7ff:
            output.append(codepoint - 0xf700)
        else:
            raise ValueError(f"character is not representable in x-user-defined: {char!r}")
    return bytes(output)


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


def isolated_environment(root: Path) -> dict[str, str]:
    """Keep user configuration out of both sides, including legacy cases."""
    home, xdg = root / "isolated/home", root / "isolated/xdg"
    home.mkdir(parents=True, exist_ok=True)
    xdg.mkdir(parents=True, exist_ok=True)
    empty = root / "isolated/empty-gitconfig"
    empty.write_bytes(b"")
    environment = dict(os.environ)
    for name in ("RIPGREP_CONFIG_PATH", "GIT_CONFIG_PARAMETERS", "GIT_DIR", "GIT_WORK_TREE"):
        environment.pop(name, None)
    for name in list(environment):
        if name.startswith("GIT_CONFIG_KEY_") or name.startswith("GIT_CONFIG_VALUE_"):
            environment.pop(name)
    environment.update(HOME=str(home), XDG_CONFIG_HOME=str(xdg),
                       GIT_CONFIG_GLOBAL=str(empty), GIT_CONFIG_SYSTEM=str(empty),
                       GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_COUNT="0")
    return environment


def case_environment(base: dict[str, str], overrides: dict[str, str | None] | None) -> dict[str, str]:
    environment = dict(base)
    for name, value in (overrides or {}).items():
        if value is None:
            environment.pop(name, None)
        else:
            environment[name] = value
    return environment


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


def filter_cases(root: Path) -> list[Case]:
    """Reference-driven rule sources, search roots, config, types and overrides."""
    project = "filters/parents/project"
    write(root, "filters/parents/.ignore", b"parent-dot.txt\npriority.txt\n")
    write(root, "filters/parents/.rgignore", b"parent-rg.txt\n!priority.txt\n")
    write(root, "filters/parents/.gitignore", b"parent-git.txt\n")
    write(root, f"{project}/.git/config", b"[core]\nexcludesFile = ../../local-config.ignore\n")
    write(root, "filters/local-config.ignore", b"local-config.txt\n")
    write(root, f"{project}/.git/info/exclude", b"repo-exclude.txt\npriority.txt\n")
    write(root, f"{project}/.gitignore", b"repo-git.txt\npriority.txt\n!hidden-keep.txt\nvendor/\n")
    write(root, f"{project}/.ignore", b"repo-dot.txt\n!priority.txt\nshared.txt\ncase.txt\n")
    write(root, f"{project}/.rgignore", b"repo-rg.txt\n!shared.txt\n.hidden-keep.txt\n")
    names = ("visible.txt", "parent-dot.txt", "parent-rg.txt", "parent-git.txt",
             "repo-dot.txt", "repo-rg.txt", "repo-git.txt", "repo-exclude.txt",
             "priority.txt", "shared.txt", "global-ignore.txt", "xdg-ignore.txt",
             "system-ignore.txt", "local-config.txt", "custom-ignore.txt", "Case.TXT", "CustomCase.TXT", "GlobalCase.TXT",
             ".hidden.txt", ".hidden-keep.txt", "vendor/keep.txt")
    for name in names:
        write(root, f"{project}/{name}", b"alpha\n")
        if "/" not in name and not name.startswith("."):
            write(root, f"{project}/src/{name}", b"alpha\n")
    write(root, f"{project}/src/.ignore", b"!repo-dot.txt\nnested-dot.txt\n")
    write(root, f"{project}/src/.rgignore", b"!repo-rg.txt\nnested-rg.txt\n")
    write(root, f"{project}/src/.gitignore", b"!repo-git.txt\nnested-git.txt\n")
    for name in ("nested-dot.txt", "nested-rg.txt", "nested-git.txt"):
        write(root, f"{project}/src/{name}", b"alpha\n")
    write(root, f"{project}/nested-repo/.git/config", b"[core]\nrepositoryformatversion = 0\n")
    write(root, f"{project}/nested-repo/.gitignore", b"inner-git.txt\n")
    for name in ("visible.txt", "repo-git.txt", "repo-dot.txt", "parent-git.txt", "parent-dot.txt", "inner-git.txt", "global-ignore.txt"):
        write(root, f"{project}/nested-repo/{name}", b"alpha\n")
    for base in ("filters/nonrepo", "filters/nonrepo-parent/child"):
        for name in ("visible.txt", "git-only.txt", "dot-only.txt", "rg-only.txt", "parent-git.txt", "parent-dot.txt", "global-ignore.txt"):
            write(root, f"{base}/{name}", b"alpha\n")
        write(root, f"{base}/.gitignore", b"git-only.txt\n")
        write(root, f"{base}/.ignore", b"dot-only.txt\n")
        write(root, f"{base}/.rgignore", b"rg-only.txt\n")
    write(root, "filters/nonrepo-parent/.gitignore", b"parent-git.txt\n")
    write(root, "filters/nonrepo-parent/.ignore", b"parent-dot.txt\n")
    write(root, "filters/worktree/.git", b"gitdir: ../gitdir\n")
    write(root, "filters/gitdir/config", b"[core]\nexcludesFile = ../local-config.ignore\n")
    write(root, "filters/gitdir/commondir", b".\n")
    write(root, "filters/gitdir/info/exclude", b"worktree-exclude.txt\n")
    write(root, "filters/worktree/.gitignore", b"worktree-git.txt\n")
    for name in ("visible.txt", "worktree-exclude.txt", "worktree-git.txt", "local-config.txt", "global-ignore.txt"):
        write(root, f"filters/worktree/{name}", b"alpha\n")
    write(root, "filters/common-worktree/.git", b"gitdir: ../common/worktrees/check\n")
    write(root, "filters/common/worktrees/check/commondir", b"../..\n")
    write(root, "filters/common/config", b"[core]\nrepositoryformatversion = 0\n")
    write(root, "filters/common/info/exclude", b"common-exclude.txt\n")
    for name in ("visible.txt", "common-exclude.txt"):
        write(root, f"filters/common-worktree/{name}", b"alpha\n")
    write(root, "filters/absolute-worktree/.git", f"gitdir: {root}/filters/gitdir\n".encode())
    for name in ("visible.txt", "worktree-exclude.txt"):
        write(root, f"filters/absolute-worktree/{name}", b"alpha\n")
    write(root, "filters/absolute-common-worktree/.git", f"gitdir: {root}/filters/common/worktrees/check\n".encode())
    write(root, "filters/absolute-common-v2/.git", f"gitdir: {root}/filters/common/worktrees/absolute\n".encode())
    write(root, "filters/common/worktrees/absolute/commondir", f"{root}/filters/common\n".encode())
    for base in ("filters/absolute-common-worktree", "filters/absolute-common-v2"):
        for name in ("visible.txt", "common-exclude.txt"):
            write(root, f"{base}/{name}", b"alpha\n")
    write(root, "filters/custom.ignore", b"custom-ignore.txt\npriority.txt\nshared.txt\n")
    write(root, "filters/custom-include.ignore", b"!custom-ignore.txt\n!repo-git.txt\n")
    write(root, "filters/custom-case.ignore", b"customcase.txt\n")
    write(root, "filters/parents/project/cwd.ignore", b"src/visible.txt\n")
    write(root, "filters/invalid-utf8/.git/config", b"[core]\nrepositoryformatversion = 0\n")
    write(root, "filters/invalid-utf8/.gitignore", b"\xef\xbb\xbfskip-before.txt\r\n\xff\xfe\r\nskip-after.txt\r\n")
    for name in ("skip-before.txt", "skip-after.txt", "visible.txt"):
        write(root, f"filters/invalid-utf8/{name}", b"alpha\n")

    config_home, config_xdg = root / "filter-config/home", root / "filter-config/xdg"
    write(root, "filter-config/home/.gitconfig", b"[core]\n excludesFile = ~/global.ignore\n")
    write(root, "filter-config/home/global.ignore", b"global-ignore.txt\npriority.txt\nglobalcase.txt\n")
    write(root, "filter-config/xdg/git/ignore", b"xdg-ignore.txt\n")
    write(root, "filter-config/xdg-default/git/ignore", b"xdg-ignore.txt\n")
    write(root, "filter-config/xdg/custom.ignore", b"xdg-ignore.txt\n")
    write(root, "filter-config/xdg/git/config", f"[core]\nexcludesFile = {config_xdg}/custom.ignore\n".encode())
    write(root, "filter-config/global-env.gitconfig", f"[core]\nexcludesFile = {config_home}/global.ignore\n".encode())
    write(root, "filter-config/override.gitconfig", f"[core]\nexcludesFile = {root}/filter-config/system.ignore\n".encode())
    write(root, "filter-config/system.ignore", b"system-ignore.txt\n")
    write(root, "filter-config/system.gitconfig", f"[core]\nexcludesFile = {root}/filter-config/system.ignore\n".encode())
    write(root, "filter-config/include-home/.gitconfig", b"[include]\npath = child.gitconfig\n")
    write(root, "filter-config/include-home/child.gitconfig", f"[core]\nexcludesFile = {config_home}/global.ignore\n".encode())
    write(root, "filter-config/default-home/.config/git/ignore", b"global-ignore.txt\n")
    write(root, "filter-config/quoted-home/.gitconfig", b'[core]\n ExClUdEsFiLe = "~/global.ignore"\n')
    write(root, "filter-config/quoted-home/global.ignore", b"global-ignore.txt\n")
    home_env = {"HOME": str(config_home), "XDG_CONFIG_HOME": str(config_xdg), "GIT_CONFIG_GLOBAL": None}
    xdg_env = {"HOME": str(root / "isolated/home"), "XDG_CONFIG_HOME": str(config_xdg), "GIT_CONFIG_GLOBAL": None}
    include_env = {"HOME": str(root / "filter-config/include-home"), "GIT_CONFIG_GLOBAL": None}
    default_env = {"HOME": str(root / "filter-config/default-home"), "XDG_CONFIG_HOME": None, "GIT_CONFIG_GLOBAL": None}

    types = "filters/types"
    for name in ("main.rs", "lib.py", "readme.md", "index.html", "main.c", "main.cpp", "header.h",
                 "notes.txt", "custom.foo", "extra.bar", "Makefile", "Cargo.toml", "package.json",
                 "unknown.zzz", "LICENSE", "script", "UPPER.RS", ".hidden.rs", "blocked.rs", "kept.py",
                 "ignored.foo", "dir/folder.rs/inner.py", "dir/noext", "src/lib.rs", "src/test.c",
                 "src/x.h", "lib/code.py", "src/keep.foo", "alpha1.txt", "beta2.txt", "digit7.md",
                 "literal{a}.txt", "space name.txt", "猫.txt", "ÉLAN.txt", "éclair.txt", "foobar", "bar"):
        write(root, f"{types}/{name}", b"alpha\n")
    write(root, f"{types}/.git/config", b"[core]\nrepositoryformatversion = 0\n")
    write(root, f"{types}/.gitignore", b"blocked.rs\nkept.py\n")
    write(root, f"{types}/.ignore", b"ignored.foo\n")
    cases = []

    def add(name: str, *args: str, cwd: str = ".", env: dict[str, str | None] | None = None) -> None:
        cases.append(Case(f"filters-{name}", tuple(args), cwd=cwd, env=env))

    # Source priority and ancestor discovery are observed both as search and file lists.
    add("hierarchy-default", "alpha", project)
    add("hierarchy-files", "--files", project)
    add("hierarchy-from-cwd", "alpha", ".", cwd=project)
    add("ancestor-start-src", "alpha", "src", cwd=project)
    add("ancestor-cwd-src", "--files", ".", cwd=f"{project}/src")
    for flag in ("--no-ignore-parent", "--no-ignore-vcs", "--no-ignore-dot", "--no-ignore-exclude", "--no-ignore-global", "--no-ignore"):
        add(f"hierarchy-{flag[2:]}", flag, "alpha", project)
    add("ancestor-no-parent", "--no-ignore-parent", "alpha", ".", cwd=f"{project}/src")
    add("ancestor-no-git", "--no-ignore-vcs", "alpha", ".", cwd=f"{project}/src")
    add("hierarchy-hidden", "--hidden", "alpha", project)
    add("explicit-ignored", "alpha", f"{project}/repo-git.txt", f"{project}/repo-dot.txt")
    add("explicit-hidden", "alpha", f"{project}/.hidden.txt")
    add("explicit-with-negative-glob", "-g", "!*.txt", "alpha", f"{project}/repo-dot.txt")
    add("nested-git-barrier", "--files", f"{project}/nested-repo")
    add("nested-git-from-cwd", "alpha", ".", cwd=f"{project}/nested-repo")
    add("nonrepo-default", "--files", "filters/nonrepo")
    add("nonrepo-require-disabled", "--no-require-git", "--files", "filters/nonrepo")
    add("nonrepo-no-dot", "--no-ignore-dot", "alpha", "filters/nonrepo")
    add("nonrepo-ancestor", "alpha", ".", cwd="filters/nonrepo-parent/child")
    add("nonrepo-ancestor-require-disabled", "--no-require-git", "alpha", ".", cwd="filters/nonrepo-parent/child")
    add("nonrepo-ancestor-no-parent", "--no-require-git", "--no-ignore-parent", "alpha", ".", cwd="filters/nonrepo-parent/child")
    add("worktree-gitfile", "--files", "filters/worktree")
    add("worktree-no-exclude", "--no-ignore-exclude", "--files", "filters/worktree")
    add("worktree-no-git", "--no-ignore-vcs", "--files", "filters/worktree")
    add("worktree-commondir", "--files", "filters/common-worktree")
    add("worktree-commondir-no-exclude", "--no-ignore-exclude", "--files", "filters/common-worktree")
    add("worktree-relative-gitdir-from-cwd", "--files", ".", cwd="filters/worktree")
    add("worktree-absolute-gitdir", "--files", "filters/absolute-worktree")
    add("worktree-absolute-gitdir-relative-commondir", "--files", "filters/absolute-common-worktree")
    add("worktree-absolute-gitdir-absolute-commondir", "--files", "filters/absolute-common-v2")
    add("global-home-config", "--files", project, env=home_env)
    add("global-home-case-insensitive", "--ignore-file-case-insensitive", "--files", project, env=home_env)
    add("global-home-no-global", "--no-ignore-global", "--files", project, env=home_env)
    add("global-home-no-git", "--no-ignore-vcs", "--files", project, env=home_env)
    add("global-home-nonrepo", "--files", "filters/nonrepo", env=home_env)
    add("global-home-nonrepo-no-require", "--no-require-git", "--files", "filters/nonrepo", env=home_env)
    add("global-home-nested-repo", "--files", f"{project}/nested-repo", env=home_env)
    add("global-home-no-parent", "--no-ignore-parent", "--files", ".", cwd=project, env=home_env)
    add("global-xdg-config", "--files", project, env=xdg_env)
    add("global-env-config", "--files", project, env={"GIT_CONFIG_GLOBAL": str(root / "filter-config/global-env.gitconfig")})
    add("global-env-case-insensitive", "--ignore-file-case-insensitive", "--files", project,
        env={"GIT_CONFIG_GLOBAL": str(root / "filter-config/global-env.gitconfig")})
    add("global-env-overrides-home", "--files", project, env={**home_env, "GIT_CONFIG_GLOBAL": str(root / "filter-config/override.gitconfig")})
    add("global-home-quoted-config", "--files", project, env={"HOME": str(root / "filter-config/quoted-home"), "GIT_CONFIG_GLOBAL": None})
    add("global-system-config", "--files", project, env={"GIT_CONFIG_SYSTEM": str(root / "filter-config/system.gitconfig"), "GIT_CONFIG_NOSYSTEM": "0"})
    add("global-include-config", "--files", project, env=include_env)
    add("global-default-home-ignore", "--files", project, env=default_env)
    add("global-xdg-default-ignore", "--files", project, env={"XDG_CONFIG_HOME": str(root / "filter-config/xdg-default"), "GIT_CONFIG_GLOBAL": None, "HOME": str(root / "isolated/home")})
    add("global-worktree", "--files", "filters/worktree", env=home_env)
    for name, flags in (
        ("custom", ("--ignore-file", "filters/custom.ignore")),
        ("custom-last-include", ("--ignore-file", "filters/custom.ignore", "--ignore-file", "filters/custom-include.ignore")),
        ("custom-last-exclude", ("--ignore-file", "filters/custom-include.ignore", "--ignore-file", "filters/custom.ignore")),
        ("custom-no-ignore", ("--no-ignore", "--ignore-file", "filters/custom.ignore")),
        ("custom-case-sensitive", ("--ignore-file", "filters/custom-case.ignore")),
        ("custom-case-insensitive", ("--ignore-file-case-insensitive", "--ignore-file", "filters/custom-case.ignore")),
    ):
        add(name, *flags, "alpha", project)
    add("custom-relative-cwd", "--ignore-file", "cwd.ignore", "--files", "src", cwd=project)
    add("custom-missing", "--ignore-file", "filters/missing.ignore", "alpha", project)
    add("ignore-case-insensitive", "--ignore-file-case-insensitive", "alpha", project)
    add("ignore-invalid-utf8-partial", "--files", "filters/invalid-utf8")
    add("ignore-invalid-utf8-no-messages", "--no-messages", "alpha", "filters/invalid-utf8")
    add("custom-overridden-glob", "--ignore-file", "filters/custom.ignore", "-g", "custom-ignore.txt", "alpha", project)
    # Types select basenames and preserve ignore/glob priority.
    type_options = [
        ("rust", ("-t", "rust")), ("python", ("-t", "py")), ("multiple", ("-t", "rust", "-t", "py")),
        ("not-rust", ("-T", "rust")), ("all", ("-t", "all")), ("not-all", ("-T", "all")),
        ("last-exclude", ("-t", "rust", "-T", "rust")), ("last-include", ("-T", "rust", "-t", "rust")),
        ("cpp-overlap", ("-t", "c", "-T", "cpp")),
        ("custom", ("--type-add", "mine:*.foo", "-t", "mine")),
        ("custom-multiple", ("--type-add", "mine:*.foo", "--type-add", "mine:*.bar", "-t", "mine")),
        ("custom-include", ("--type-add", "mine:include:rust,py", "-t", "mine")),
        ("clear-replace", ("--type-clear", "rust", "--type-add", "rust:*.foo", "-t", "rust")),
        ("clear-unknown", ("--type-clear", "unknown", "-t", "rust")),
        ("select-before-add", ("-t", "mine", "--type-add", "mine:*.foo")),
        ("snapshot-all", ("-t", "all", "--type-add", "mine:*.foo")),
        ("include-snapshot", ("--type-add", "mine:include:rust", "--type-clear", "rust", "-t", "mine")),
        ("glob-includes-other", ("-t", "rust", "-g", "*.py")),
        ("glob-excludes-rust", ("-t", "rust", "-g", "!main.rs")),
        ("hidden", ("-t", "rust", "--hidden")),
    ]
    for name, options in type_options:
        add(f"type-{name}", *options, "alpha", types)
    add("type-explicit-bypass", "-t", "rust", "alpha", f"{types}/lib.py")
    add("type-unknown-error", "-t", "unknown", "alpha", types)
    add("type-cleared-selection-error", "-t", "rust", "--type-clear", "rust", "alpha", types)
    add("type-invalid-definition-error", "--type-add", "bad-name:*.foo", "alpha", types)
    add("type-include-unknown-error", "--type-add", "mine:include:unknown", "alpha", types)
    add("type-selected-bad-glob-error", "--type-add", "mine:[", "-t", "mine", "alpha", types)
    add("type-unselected-bad-glob-list", "--type-add", "mine:[", "--type-list")
    add("type-empty-alternative", "--type-add", "mine:{foo,}bar", "-t", "mine", "alpha", types)
    add("type-list-complete", "--type-list")
    add("type-list-custom", "--type-add", "mine:*.foo", "--type-add", "mine:*.bar", "--type-list")
    add("type-list-clear", "--type-clear", "rust", "--type-list")
    add("type-list-clear-all", "--type-clear", "all", "--type-list")
    glob_options = [
        ("brace-extensions", ("-g", "*.{rs,py}")),
        ("brace-paths", ("-g", "{src,lib}/**")),
        ("brace-nested", ("-g", "{src,{lib,dir}}/**")),
        ("posix-alpha", ("-g", "[[:alpha:]]*.txt")),
        ("posix-digit", ("-g", "*[[:digit:]]*")),
        ("unicode-question", ("-g", "?.txt")),
        ("unicode-range", ("-g", "[é-猫]*.txt")),
        ("insensitive", ("--iglob", "*.RS")),
        ("insensitive-exclude", ("--iglob", "*.rs", "--iglob", "!MAIN.RS")),
        ("last-exclude", ("-g", "*.txt", "-g", "!alpha1.txt")),
        ("last-include", ("-g", "!*.txt", "-g", "alpha1.txt")),
        ("escaped-braces", ("-g", r"literal\{a\}.txt")),
        ("spaces", ("-g", "space name.txt")),
        ("hidden-override", ("-g", ".hidden.rs")),
        ("ignored-override", ("-g", "blocked.rs")),
        ("empty-alternative", ("-g", "{foo,}bar")),
    ]
    for name, options in glob_options:
        add(f"glob-{name}", *options, "alpha", types)
    return cases


def encoding_cases(root: Path) -> list[Case]:
    """All selectable WHATWG families and labels use non-ASCII known text."""
    malformed = {
        "utf-8": b"\xff\xc0\xaf\xe1\x80A\xf0\x9f alpha\n",
        "utf-16le": b"\x00\xd8A\x00\n\x00\x00\xdcB",
        "utf-16be": b"\xd8\x00\x00A\x00\n\xdc\x00B",
        "big5": b"\x81 \xa4 \xa4\xff\xff alpha\n",
        "euc-jp": b"\x8f\xa1 \x8e \xa1\x7f\xff alpha\n",
        "euc-kr": b"\x81 \xb0\x7f\xff alpha\n",
        "gbk": b"\x81\x30 \x81\x30\x81 \xff alpha\n",
        "gb18030": b"\x81\x30 \x81\x30\x81 \xff alpha\n",
        "shift_jis": b"\x81 \x82\x7f\xff alpha\n",
        "iso-2022-jp": b"\x1b$(\x1b$B\x21 \x1b(B alpha\n",
    }
    paths = {}
    cases = []

    def add(name: str, *args: str, input_data: bytes | None = None) -> None:
        cases.append(Case(f"encoding-{name}", tuple(args), input=input_data))

    for encoding, (_, sample) in ENCODING_SPECS.items():
        known = encode_fixture(encoding, f"head\n{sample} alpha\n{sample} omega\n")
        edge = encode_fixture(encoding, "head\n") + malformed.get(encoding, bytes(range(128, 256)) + b" alpha\n")
        path, edge_path = f"encoding/{encoding}/known.dat", f"encoding/{encoding}/edge.dat"
        write(root, path, known)
        write(root, edge_path, edge)
        paths[encoding] = path
        options = ("-a", "-E", encoding, "-F", "-n", "-b", "--column")
        add(f"canonical-{encoding}-file", "--no-mmap", *options, sample, path)
        add(f"canonical-{encoding}-stdin", "--no-mmap", *options, sample, "-", input_data=known)
        add(f"canonical-{encoding}-mmap", "--mmap", *options, sample, path)
        add(f"canonical-{encoding}-multiline", "-U", *options, f"{sample} alpha\n{sample} omega", path)
        add(f"column-{encoding}", "--no-mmap", *options, "-o", "alpha", path)
        add(f"edge-{encoding}-file", "--no-mmap", "-a", "-E", encoding, "-n", "-b", "--column", "", edge_path)
        add(f"edge-{encoding}-stdin", "--no-mmap", "-a", "-E", encoding, "-n", "-b", "--column", "", "-", input_data=edge)
        add(f"trim-case-{encoding}", "-a", "--encoding", f"\t {encoding.upper()} \r\n", "-F", "-c", sample, path)
        for label in ENCODING_LABELS[encoding].split():
            add(f"label-{label}", "-a", "--encoding", label, "-F", "-c", sample, path)

    # Each representative crosses output modes and resets decoding per subject.
    representatives = ("utf-8", "utf-16le", "windows-1252", "big5", "euc-kr", "gb18030", "shift_jis", "iso-2022-jp")
    for encoding in representatives:
        sample = ENCODING_SPECS[encoding][1]
        other = f"encoding/{encoding}/other.dat"
        write(root, other, encode_fixture(encoding, f"{sample} alpha"))
        for name, flags in (("count", ("-c",)), ("occurrences", ("--count-matches",)),
                            ("quiet", ("-q",)), ("max", ("-m", "1", "-c")),
                            ("context", ("-C", "1", "-n", "-b", "--column"))):
            add(f"mode-{encoding}-{name}", "--no-mmap", "-a", "-E", encoding, "-F", *flags, sample, paths[encoding])
        add(f"multipath-{encoding}", "-a", "-E", encoding, "-F", "-n", "-b", "--column", sample, paths[encoding], other)

    # A UTF-8 source BOM is stripped before explicit legacy decoding; UTF-16
    # BOMs override the requested encoding. Source stripping and decoder BOM
    # stripping are separate, which matters for repeated BOMs.
    u8, le, be = b"\xef\xbb\xbf", b"\xff\xfe", b"\xfe\xff"
    bom_inputs = {
        "utf8-single": u8 + "猫 alpha\n".encode(),
        "utf8-double": u8 * 2 + "猫 alpha\n".encode(),
        "utf8-triple": u8 * 3 + "猫 alpha\n".encode(),
        "utf8-invalid": u8 + b"\xffalpha\n",
        "utf16le-single": le + "猫 alpha\n".encode("utf-16-le"),
        "utf16le-double": le * 2 + "猫 alpha\n".encode("utf-16-le"),
        "utf16le-triple": le * 3 + "猫 alpha\n".encode("utf-16-le"),
        "utf16le-opposite": le + be + "猫 alpha\n".encode("utf-16-le"),
        "utf16be-double": be * 2 + "猫 alpha\n".encode("utf-16-be"),
        "utf16be-opposite": be + le + "猫 alpha\n".encode("utf-16-be"),
    }
    for name, data in bom_inputs.items():
        path = f"encoding/bom/{name}.dat"
        write(root, path, data)
        for label in ("auto", "none", "utf-8", "windows-1252", "utf-16le", "utf-16be"):
            add(f"bom-{name}-{label}", "--no-mmap", "-a", "-E", label, "-n", "-b", "--column", "", path)
        add(f"bom-{name}-no-encoding", "-a", "--no-encoding", "-n", "-b", "--column", "", path)
        for label in ("auto", "windows-1252"):
            add(f"bom-{name}-{label}-stdin", "--no-mmap", "-a", "-E", label, "-n", "-b", "--column", "", "-", input_data=data)
    add("no-encoding-after-none", "--no-mmap", "-a", "-E", "none", "--no-encoding", "-n", "-b", "--column", "", "encoding/bom/utf16le-single.dat")
    add("none-after-no-encoding", "--no-mmap", "-a", "--no-encoding", "-E", "none", "-n", "-b", "--column", "", "encoding/bom/utf8-single.dat")
    add("bom-utf16le-overrides-stateful", "--no-mmap", "-a", "-E", "iso-2022-jp", "-n", "-b", "--column", "", "encoding/bom/utf16le-single.dat")
    add("bom-utf16be-overrides-cjk", "--no-mmap", "-a", "-E", "gb18030", "-n", "-b", "--column", "", "encoding/bom/utf16be-double.dat")

    # PossibleBom encoding recognition needs three bytes, but source BOM
    # stripping independently removes a two-byte UTF-16 marker at EOF.
    short_inputs = {"empty": b"", "ff": b"\xff", "fe": b"\xfe", "ef": b"\xef",
                    "efbb": b"\xef\xbb", "fffe": b"\xff\xfe", "feff": b"\xfe\xff", "utf8-bom": b"\xef\xbb\xbf"}
    for name, data in short_inputs.items():
        path = f"encoding/short/{name}.dat"
        write(root, path, data)
        for label in ("auto", "none", "utf-8", "windows-1252", "utf-16le", "utf-16be"):
            options = ("-a", "-E", label, "-n", "-b", "--column", "")
            add(f"short-{name}-{label}-file", "--no-mmap", *options, path)
            add(f"short-{name}-{label}-stdin", "--no-mmap", *options, "-", input_data=data)
            add(f"short-{name}-{label}-count", "--no-mmap", "-a", "-E", label, "-c", "", path)
            if name in ("efbb", "fffe", "feff", "utf8-bom"):
                add(f"short-{name}-{label}-mmap", "--mmap", *options, path)
                add(f"short-{name}-{label}-multiline", "-U", *options, path)

    curated = [
        ("big5-double-scalars", "big5", bytes.fromhex("8862 8864 88a3 88a5")),
        ("shift-jis-private-invalid", "shift_jis", bytes.fromhex("80 a0 fd fe ff")),
        ("shift-jis-reconsume", "shift_jis", bytes.fromhex("81 20 82 7f ff")),
        ("gbk-four-byte", "gbk", bytes.fromhex("81308130")),
        ("gb18030-four-byte", "gb18030", bytes.fromhex("81308130")),
        ("gb18030-two-byte-eof", "gb18030", bytes.fromhex("8130")),
        ("gb18030-three-byte-eof", "gb18030", bytes.fromhex("813081")),
        ("gb18030-reconsume", "gb18030", bytes.fromhex("813020")),
        ("gb18030-invalid-pointer", "gb18030", bytes.fromhex("8431a530 fe39fe39")),
        ("gb18030-max-scalar", "gb18030", chr(0x10ffff).encode("gb18030")),
        ("gbk-2022-points", "gbk", bytes.fromhex("a6d9 a6da a6db fe59 fe61")),
        ("euc-jp-reconsume-space", "euc-jp", bytes.fromhex("8fa120")),
        ("euc-jp-reconsume-high", "euc-jp", bytes.fromhex("8fa180")),
        ("euc-kr-reconsume", "euc-kr", bytes.fromhex("8180 8140 81ff")),
        ("euc-kr-extended", "euc-kr", bytes.fromhex("8141")),
        ("iso2022-consecutive-escapes", "iso-2022-jp", bytes.fromhex("1b2842 1b2842 41")),
        ("iso2022-jis-newline", "iso-2022-jp", bytes.fromhex("1b2442 0a")),
        ("iso2022-escape-eof", "iso-2022-jp", bytes.fromhex("1b28")),
        ("iso2022-lead-escape", "iso-2022-jp", bytes.fromhex("1b2442 21 1b2842 41")),
        ("iso2022-lead-newline", "iso-2022-jp", bytes.fromhex("1b2442 21 0a 41")),
        ("utf8-prefix-reconsume", "utf-8", bytes.fromhex("e18041")),
        ("utf8-truncated", "utf-8", bytes.fromhex("f09f98")),
        ("utf8-invalid-starts", "utf-8", bytes.fromhex("0001 c080 41 c1bf 42 f5808080 43 feff")),
        ("utf8-scalar-boundaries", "utf-8", bytes.fromhex("e080af 41 eda080 42 f4908080 43 f48fbfbf")),
        ("utf16le-high-eof", "utf-16le", bytes.fromhex("00d8")),
        ("utf16be-low-eof", "utf-16be", bytes.fromhex("dc00")),
        ("utf16le-high-odd-eof", "utf-16le", bytes.fromhex("00d8 41")),
        ("utf16be-high-odd-eof", "utf-16be", bytes.fromhex("d800 41")),
        ("utf16le-low-odd-eof", "utf-16le", bytes.fromhex("00dc 41")),
        ("utf16be-low-odd-eof", "utf-16be", bytes.fromhex("dc00 41")),
    ]
    for name, encoding, body in curated:
        data = encode_fixture(encoding, "head\n") + body
        path = f"encoding/curated/{name}.dat"
        write(root, path, data)
        options = ("--no-mmap", "-a", "-E", encoding, "-n", "-b", "--column", "")
        add(f"curated-{name}-file", *options, path)
        add(f"curated-{name}-stdin", *options, "-", input_data=data)

    # Real decoder carry across a 64 KiB read boundary, including ISO-2022-JP
    # escape bytes and a UTF-16 surrogate pair. No BOM masks the chosen label.
    for encoding in ("utf-8", "utf-16le", "utf-16be", "big5", "euc-jp", "euc-kr", "gbk", "gb18030", "shift_jis", "iso-2022-jp"):
        sample = ENCODING_SPECS[encoding][1]
        prefix = encode_fixture(encoding, "x" * 32766) if encoding.startswith("utf-16") else b"x" * 65535
        data = prefix + encode_fixture(encoding, f"{sample} alpha\n")
        path = f"encoding/boundary/{encoding}.dat"
        write(root, path, data)
        options = ("--no-mmap", "-a", "-E", encoding, "-F", "-o", "-n", "-b", "--column", sample)
        add(f"boundary-{encoding}-file", *options, path)
        add(f"boundary-{encoding}-stdin", *options, "-", input_data=data)

    raw = b"head\n\xff\xc0\xafalpha\n"
    write(root, "encoding/raw-invalid.dat", raw)
    for label in ("auto", "none", "utf-8"):
        add(f"raw-invalid-{label}", "-a", "-E", label, "alpha", "encoding/raw-invalid.dat")
    add("no-encoding-reverts-auto", "-a", "-E", "windows-1252", "--no-encoding", "alpha", "encoding/raw-invalid.dat")
    add("last-encoding-wins", "-a", "-E", "utf-8", "-E", "windows-1252", "alpha", "encoding/raw-invalid.dat")
    for endian, marker in (("le", b"\xff\xfe\0\0"), ("be", b"\0\0\xfe\xff")):
        path = f"encoding/utf32-{endian}.dat"
        write(root, path, marker + "alpha\n".encode(f"utf-32-{endian}"))
        for label in ("auto", "none"):
            add(f"utf32-{endian}-{label}", "-a", "-E", label, "", path)
    for label in REPLACEMENT_LABELS:
        add(f"replacement-label-{label}", "--encoding", label, "alpha", paths["utf-8"])
    invalid = ("", "AUTO", "NONE", " auto ", " none ", "utf_8", "utf--8", "windows1252", "cp-1252", "latin-1",
               "utf-32", "utf-32le", "utf-32be", "ucs-4", "utf-7", "cesu-8", "modified-utf-8",
               "unicode-2-0-utf-8", "iso8859_1", "\vutf-8", "utf-8\v", "\u00a0utf-8\u00a0", "\ufeffutf-8", "UTF‐8", "\t\r\n\f ")
    for index, label in enumerate(invalid):
        add(f"invalid-label-{index:02d}", "--encoding", label, "alpha", paths["utf-8"])

    # Decoder input reads, raw passthrough peeking and expanded UTF-8 output
    # produce different binary-observation batches. Keep these cases on files.
    for offset in (8000, 8194, 8195, 10000, 30000):
        prefix = b"hit-before\n"
        filler = (b"x\n" * offset)[:offset - len(prefix) - 3]
        path = f"encoding/binary/ascii-{offset}.dat"
        write(root, path, prefix + filler + b"non\0tail\nhit-after\n")
        for label in ("auto", "none", "utf-8", "windows-1252"):
            add(f"binary-ascii-{offset}-{label}", "--no-mmap", "--binary", "-E", label, "hit", path)
        if offset == 10000:
            for label in ("auto", "utf-8", "windows-1252"):
                add(f"binary-count-{label}", "--no-mmap", "--binary", "-E", label, "-c", "hit", path)
    short_prefix, offset = b"H\n", 10003
    path = "encoding/binary/short-prefix.dat"
    write(root, path, short_prefix + (b"x\n" * offset)[:offset - len(short_prefix) - 3] + b"non\0tail\nhit-after\n")
    for label in ("auto", "none", "utf-8", "windows-1252"):
        add(f"binary-short-prefix-{label}", "--no-mmap", "--binary", "-E", label, "-e", "H", "-e", "hit", path)
    for offset in (8000, 10000):
        prefix = b"hit-before\n"
        filler = (b"\x80\n" * offset)[:offset - len(prefix) - 3]
        path = f"encoding/binary/expanded-{offset}.dat"
        write(root, path, prefix + filler + b"non\0tail\nhit-after\n")
        for label in ("auto", "none", "utf-8", "windows-1252"):
            add(f"binary-expanded-{offset}-{label}", "--no-mmap", "--binary", "-E", label, "hit", path)
    return cases


def output_cases(root: Path) -> list[Case]:
    write(root, "output/captures.txt", "ab c\na b\na ab abc\nfoo-12 foo-34\nbar-7\nalpha alpha\nALPHA\n猫 café α 123\n\nEND\n".encode())
    write(root, "output/plain.txt", b"alpha beta\nalpha alpha\nno\n\nlast alpha")
    write(root, "output/other.txt", b"no\nalpha\n")
    write(root, "output/empty.txt", b"")
    write(root, "output/newline.txt", b"\n")
    write(root, "output/unicode.txt", "猫 café α\n猫猫\n".encode())
    write(root, "output/crlf.txt", b"alpha beta\r\nalpha alpha\r\nno\r\n")
    write(root, "output/nul.dat", b"alpha beta\0alpha alpha\0no\0")
    write(root, "output/multiline.txt", b"pre\nfoo\nbar\nmid\nfoo\nbar\nend\n")
    write(root, "output/invalid.dat", b"\xffA\nalpha\x80x\n")
    write(root, "output/binary.dat", b"alpha\0tail\nalpha\n")
    write(root, "output/walk/binary.dat", b"alpha\0tail\nalpha\n")
    write(root, "output/walk/plain.txt", b"alpha\n")
    write(root, "output/late.dat", b"alpha\n" + b"x\n" * 40000 + b"non\0tail\nalpha\n")
    write(root, "output/late-walk/a.dat", b"alpha\n" + b"x\n" * 40000 + b"non\0tail\n")
    invalid_path = "output/path-\udcff.txt"
    write(root, invalid_path, b"alpha alpha\n")
    cases = []

    def add(name: str, *args: str, mode: str = "bytes", input_data: bytes | None = None, note: str | None = None) -> None:
        cases.append(Case(f"output-{name}", tuple(args), input=input_data, comparison=mode, note=note))

    templates = ("<$0>", "$2:$1", "${1}a:$1a", "${missing}", "$99", "$", "$$", "$$$1", "$${1}",
                 "${}", "${missing", r"\1", r"\n", r"\\", "X\nY", "", "猫$1é", "$1_$2", "${1}_$2", "$0$0")
    replace_modes = (("line", ()), ("only", ("-o",)), ("prefix", ("-o", "-n", "-b", "--column")),
                     ("inverted-context", ("-v", "-C", "1", "-n")))
    for index, template in enumerate(templates):
        for name, flags in replace_modes:
            add(f"replace-{index:02d}-{name}", *flags, "-r", template, "(a)(b)?", "output/captures.txt")
    for name, patterns, replacement in (
        ("global-numeric", ("(a)(b)", "(c)"), "$0:$1:$2:$3"),
        ("global-named", ("(?P<x>ab)", "(?P<y>c)"), "${x}/${y}/$0"),
    ):
        for mode, flags in (("line", ()), ("only", ("-o",)), ("prefix", ("-o", "-n", "-b", "--column")), ("count", ("-c",))):
            add(f"replace-{name}-{mode}", *flags, "-r", replacement, "-e", patterns[0], "-e", patterns[1], "output/captures.txt")
    for name, pattern, replacement in (
        ("named", "(?P<word>foo)-(?P<num>[0-9]+)", "$num:${word}:$0"),
        ("optional", "(?P<word>foo)?(?P<tail>bar)", "[${word}][${tail}][$9]"),
        ("nested", "((foo)-([0-9]+))", "$3/$2/$1/$0"),
        ("noncapturing", "(?:foo)(-[0-9]+)?", "$1:$2:$0"),
        ("name-case", "(?P<Word>foo)", "$word:${Word}:${word}"),
        ("rich-name-dot", "(?P<name.part>foo)", "${name.part}"),
        ("rich-name-unicode", "(?P<名>猫)", "${名}"),
        ("rich-name-brackets", "(?P<a[0]>foo)", "${a[0]}"),
        ("empty-regex", "", "X"),
        ("empty-capture", "(a*)", "[$0][$1]"),
        ("empty-after-nonempty", "(alpha)|$", "[$0][$1]"),
        ("numeric-overflow", "(alpha)", "$123456789012345678901234567890"),
    ):
        add(f"replace-{name}", "-r", replacement, pattern, "output/captures.txt")
    add("replace-duplicate-name-error", "-r", "$x", "-e", "(?P<x>alpha)", "-e", "(?P<x>beta)", "output/plain.txt")
    add("replace-fixed-global", "-F", "-r", "[$0][$1]", "-e", "alpha", "-e", "beta", "output/plain.txt")
    add("replace-invalid-replacement-bytes", "-r", "\udcff", "alpha", "output/plain.txt")
    for index, pattern in enumerate((r"(foo)\n(bar)", "(foo)\n(bar)")):
        for replacement_index, replacement in enumerate(("$2\n$1", "LONG-$0-$1")):
            for name, flags in (("line", ()), ("prefix", ("-o", "-n", "-b", "--column"))):
                add(f"replace-multiline-{index}-{replacement_index}-{name}", "-U", *flags, "-r", replacement, pattern, "output/multiline.txt")
    add("replace-crlf", "--crlf", "-o", "-n", "-b", "--column", "-r", "LONGER", "alpha", "output/crlf.txt")
    add("replace-null-data", "--null-data", "-o", "-n", "-b", "--column", "-r", "LONGER", "alpha", "output/nul.dat")
    add("replace-stdin", "-o", "-n", "-b", "--column", "-r", "$2$1", "(a)(b)?", "-", input_data=(root / "output/captures.txt").read_bytes())
    add("replace-path-invalid", "-H", "-r", "X", "alpha", invalid_path)

    # The JSON comparator validates every record, exact counters and the byte
    # length of the actual begin/match/context serialization, not selected fields.
    json_variants = [
        ("basic", ()), ("stats", ("--stats",)), ("quiet", ("-q",)), ("quiet-stats", ("-q", "--stats")),
        ("no-line-number", ("-N",)), ("number-before-no-number", ("-n", "-N")),
        ("no-number-before-number", ("-N", "-n")), ("only", ("-o",)),
        ("prefix", ("-o", "-n", "-b", "--column")), ("invert", ("-v",)),
        ("after", ("-A", "1")), ("before", ("-B", "1")), ("context", ("-C", "2")),
        ("invert-context", ("-v", "-C", "1")), ("max", ("-m", "1")),
        ("max-context", ("-m", "1", "-A", "2")), ("replace", ("-r", "LONG")),
        ("replace-empty", ("-r", "")), ("replace-newline", ("-r", "X\nY")),
        ("replace-prefix", ("-r", "LONG", "-o", "-n", "-b", "--column")),
        ("replace-invert-context", ("-r", "X", "-v", "-C", "1")),
        ("force-filename", ("-H",)), ("suppress-filename", ("-I",)), ("null-filename", ("-0",)),
    ]
    for name, flags in json_variants:
        add(f"json-{name}", "--json", *flags, "alpha", "output/plain.txt", mode="json")
    for name, paths in (("multiple", ("output/plain.txt", "output/other.txt")),
                        ("multiple-empty", ("output/plain.txt", "output/empty.txt")),
                        ("explicit-order", ("output/other.txt", "output/plain.txt")),
                        ("invalid-path", (invalid_path,)), ("path-mixed", (invalid_path, "output/plain.txt")),
                        ("missing-path", ("output/missing.txt",)), ("match-and-error", ("output/plain.txt", "output/missing.txt"))):
        add(f"json-{name}", "--json", "alpha", *paths, mode="json")
    add("json-quiet-multiple", "--json", "-q", "alpha", "output/plain.txt", "output/other.txt", mode="json")
    add("json-quiet-error", "--json", "-q", "alpha", "output/plain.txt", "output/missing.txt", mode="json")
    add("regression-json-late-walk", "--json", "alpha", "output/late-walk", mode="json")
    add("regression-json-late-walk-quiet", "--json", "-q", "alpha", "output/late-walk", mode="json")
    add("json-invalid-regex", "--json", "[", "output/plain.txt", mode="json")
    add("json-no-match", "--json", "absent", "output/plain.txt", mode="json")
    add("json-empty-file", "--json", "", "output/empty.txt", mode="json")
    add("json-empty-line", "--json", "", "output/newline.txt", mode="json")
    add("json-empty-unicode", "--json", "", "output/unicode.txt", mode="json")
    add("json-empty-replacement", "--json", "-r", "X", "", "output/unicode.txt", mode="json")
    add("json-crlf", "--json", "--crlf", "alpha", "output/crlf.txt", mode="json")
    add("json-null-data", "--json", "--null-data", "-C", "1", "alpha", "output/nul.dat", mode="json")
    add("json-unicode", "--json", "猫|café", "output/unicode.txt", mode="json")
    add("json-unicode-replacement", "--json", "-r", "$1$0", "(猫)", "output/unicode.txt", mode="json")
    add("json-invalid-lines", "--json", "-a", "A|alpha", "output/invalid.dat", mode="json")
    add("json-invalid-replacement", "--json", "-r", "\udcff", "alpha", "output/plain.txt", mode="json")
    note = "Retained gate for invalid-byte matching with Unicode disabled; no expected-field reduction."
    add("json-no-unicode-invalid-dot", "--json", "-a", "--no-unicode", ".", "output/invalid.dat", mode="json", note=note)
    add("json-no-unicode-invalid-capture", "--json", "-a", "--no-unicode", "-r", "$1", r"(\xFF)", "output/invalid.dat", mode="json", note=note)
    add("json-local-no-unicode-invalid-dot", "--json", "-a", r"(?-u:.)", "output/invalid.dat", mode="json", note=note)
    add("json-local-no-unicode-invalid-capture", "--json", "-a", "-r", "$1", r"(?-u:(\xFF))", "output/invalid.dat", mode="json", note=note)
    for name, pattern, replacement in (("numeric", "(a)(b)?", "$2$1"),
                                       ("named", "(?P<word>foo)-(?P<num>[0-9]+)", "$num/${word}"),
                                       ("optional", "(?P<word>foo)?(?P<tail>bar)", "[${word}][${tail}]")):
        add(f"json-captures-{name}", "--json", "-r", replacement, pattern, "output/captures.txt", mode="json")
    add("json-global-captures", "--json", "-r", "$1:$2:$3", "-e", "(a)(b)", "-e", "(c)", "output/captures.txt", mode="json")
    add("json-stdin", "--json", "alpha", "-", mode="json", input_data=(root / "output/plain.txt").read_bytes())
    add("json-stdin-no-number", "--json", "-N", "-H", "alpha", "-", mode="json", input_data=(root / "output/plain.txt").read_bytes())
    for name, flags, pattern in (("spanning", (), r"(foo)\n(bar)"),
                                 ("only", ("-o",), r"(foo)\n(bar)"),
                                 ("replace", ("-r", "$2\n$1"), r"(foo)\n(bar)"),
                                 ("dotall", ("--multiline-dotall",), "foo.*bar"),
                                 ("invert", ("-v",), r"foo\nbar"),
                                 ("context", ("-C", "1"), r"foo\nbar"),
                                 ("empty", (), "")):
        add(f"json-multiline-{name}", "--json", "-U", *flags, pattern, "output/multiline.txt", mode="json")
    for name, flags, path in (("explicit-default", (), "output/binary.dat"),
                              ("explicit-convert", ("--binary", "--no-mmap"), "output/binary.dat"),
                              ("raw", ("-a",), "output/binary.dat"),
                              ("walk-quit", (), "output/walk"),
                              ("walk-convert", ("--binary",), "output/walk"),
                              ("late-reader", ("--no-mmap",), "output/late.dat"),
                              ("late-map", ("--mmap",), "output/late.dat")):
        add(f"json-binary-{name}", "--json", *flags, "alpha", path, mode="json")
    for name, flags, path in (("utf8-bom", (), "encoding/bom/utf8-single.dat"),
                              ("utf16-bom", (), "encoding/bom/utf16le-single.dat"),
                              ("named-windows", ("-E", "windows-1252"), "encoding/windows-1252/known.dat")):
        add(f"json-encoding-{name}", "--json", *flags, "alpha", path, mode="json")
    for flag in ("-c", "-l", "--files-without-match", "--count-matches"):
        add(f"json-mode-before-{flag.lstrip('-')}", flag, "--json", "alpha", "output/plain.txt", mode="adaptive")
        add(f"json-mode-after-{flag.lstrip('-')}", "--json", flag, "alpha", "output/plain.txt", mode="adaptive")
    add("json-mode-count-stats", "--json", "-c", "--stats", "alpha", "output/plain.txt", mode="adaptive")
    add("json-mode-files", "--json", "--files", "output/walk", mode="adaptive")

    for name, flags, pattern, path in (
        ("basic", (), "alpha", "output/plain.txt"), ("quiet", ("-q",), "alpha", "output/plain.txt"),
        ("count", ("-c",), "alpha", "output/plain.txt"), ("occurrences", ("--count-matches",), "alpha", "output/plain.txt"),
        ("only", ("-o",), "alpha", "output/plain.txt"), ("replace", ("-r", "LONG"), "alpha", "output/plain.txt"),
        ("replace-only", ("-r", "LONG", "-o"), "alpha", "output/plain.txt"),
        ("invert", ("-v",), "alpha", "output/plain.txt"), ("context", ("-C", "1", "-n"), "alpha", "output/plain.txt"),
        ("no-match", (), "absent", "output/plain.txt"), ("empty-file", (), "", "output/empty.txt"),
        ("empty-pattern", (), "", "output/unicode.txt"), ("max", ("-m", "1"), "alpha", "output/plain.txt"),
        ("crlf", ("--crlf",), "alpha", "output/crlf.txt"), ("null", ("--null-data",), "alpha", "output/nul.dat"),
        ("binary", ("--binary",), "alpha", "output/binary.dat"),
        ("encoding", ("-E", "windows-1252"), "alpha", "encoding/windows-1252/known.dat"),
        ("multiline", ("-U",), r"foo\nbar", "output/multiline.txt"),
    ):
        add(f"stats-{name}", "--stats", *flags, pattern, path, mode="stats")
    add("stats-multiple", "--stats", "alpha", "output/plain.txt", "output/other.txt", mode="stats")
    add("stats-missing-path", "--stats", "alpha", "output/missing.txt", mode="adaptive")
    add("stats-match-and-error", "--stats", "alpha", "output/plain.txt", "output/missing.txt", mode="stats")
    add("stats-list-disabled", "--stats", "-l", "alpha", "output/plain.txt", mode="adaptive")

    # Additional regressions from the first actual output gate. Preserve all
    # preceding cases; these pin ordinary versus true-multiline strategies.
    write(root, "output/adjacent-spanning.txt", b"a\nb\na\nb\n")
    write(root, "output/after-match.txt", b"alpha\nalpha alpha\nno\n")
    write(root, "output/dollar-terminated.txt", b"a\nlonger\n")
    write(root, "output/dollar-unterminated.txt", b"a\nlonger")
    for name, flags in (("full", ("-n", "-b", "--column")), ("only", ("-o", "-n", "-b", "--column"))):
        add(f"regression-lf-replacement-{name}", *flags, "-r", "X\nY", "alpha", "output/plain.txt")
    for pattern_name, pattern in (("literal", "alpha"), ("star", "a*"), ("empty", "")):
        for replacement_name, replacement in (("single", "X"), ("lf", "X\nY")):
            for mode_name, flags in (("full", ("-n", "-b", "--column")), ("only", ("-o", "-n", "-b", "--column"))):
                add(f"regression-u-ordinary-{pattern_name}-{replacement_name}-{mode_name}", "-U", *flags,
                    "-r", replacement, pattern, "output/plain.txt")
    for replacement_name, replacement in (("single", "X"), ("lf", "X\nY")):
        for mode_name, flags in (("full", ("-n", "-b", "--column")), ("only", ("-o", "-n", "-b", "--column"))):
            add(f"regression-u-dollar-group-{replacement_name}-{mode_name}", "-U", *flags, "-r", replacement,
                "$", "output/dollar-terminated.txt")
    add("regression-u-only-empty-replacement", "-U", "-o", "-r", "", r"foo\nbar", "output/multiline.txt")
    add("regression-u-only-empty-replacement-prefix", "-U", "-o", "-n", "-b", "--column", "-r", "", r"foo\nbar", "output/multiline.txt")
    add("regression-json-adjacent-spanning", "--json", "-U", r"a\nb", "output/adjacent-spanning.txt", mode="json")
    add("regression-json-adjacent-spanning-max", "--json", "-U", "-m", "1", r"a\nb", "output/adjacent-spanning.txt", mode="json")
    add("regression-replace-adjacent-spanning", "-U", "-n", "-b", "--column", "-r", "[$0]", r"a\nb", "output/adjacent-spanning.txt")
    add("regression-replace-adjacent-spanning-max", "-U", "-m", "1", "-n", "-b", "--column", "-r", "[$0]", r"a\nb", "output/adjacent-spanning.txt")
    add("regression-json-after-match-count", "--json", "-m", "1", "-A", "2", "alpha", "output/after-match.txt", mode="json")
    add("regression-stats-after-match-count", "--stats", "-m", "1", "-A", "2", "alpha", "output/after-match.txt", mode="stats")
    for name, flags in (("json", ("--json",)), ("json-quiet", ("--json", "-q")),
                        ("json-stats", ("--json", "--stats")), ("stats", ("--stats",))):
        add(f"regression-max-zero-{name}", *flags, "-m", "0", "alpha", "output/plain.txt", mode="adaptive")
    for ending in ("terminated", "unterminated"):
        for scope, flags in (("line", ()), ("u", ("-U",))):
            for mode_name, output_flags in (("full", ("-n", "-b", "--column")), ("only", ("-o", "-n", "-b", "--column"))):
                add(f"regression-dollar-eof-{ending}-{scope}-{mode_name}", *flags, *output_flags, "-r", "X",
                    "$", f"output/dollar-{ending}.txt")
    return cases


def multiliteral_cases(seed: int, count: int) -> list[Case]:
    rng = random.Random(seed + 1)
    words = ["a", "ab", "needle", "x", "猫", "é", "ÉLAN", "σ", "ς", "K", "unused", ""]
    choices = ["a", "ab", "needle", "x", "猫", "é", "élan", "σ", "k", ""]
    cases = []
    for index in range(count):
        lines = [" ".join(rng.choices(words, k=rng.randint(0, 8))) for _ in range(rng.randint(0, 15))]
        data = "\n".join(lines).encode() + (b"\n" if rng.choice([0, 1]) else b"")
        if index % 7 == 0:
            data = b"\xff" + data + b"\x80"
        patterns = rng.choices(choices, k=rng.randint(2, 6))
        args = ["-a", "-F"]
        if rng.choice([0, 1]): args.append("-i")
        if rng.randint(0, 3) == 0: args.append("-w")
        if rng.randint(0, 7) == 0: args.append("-x")
        if rng.randint(0, 4) == 0: args.append("-v")
        args += rng.choice([["--count-matches"], ["-o", "-n", "-b", "--column"], ["-n"], ["-o", "-n", "-C", "1"]])
        for pattern in patterns: args += ["-e", pattern]
        args.append("-")
        cases.append(Case(f"multi-random-{index:05d}", tuple(args), "multi-randomized", input=data))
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


def run(command: list[str], cwd: Path, timeout: float, input_data: bytes | None = None,
        environment: dict[str, str] | None = None) -> dict:
    started = time.perf_counter()
    try:
        environment = dict(os.environ if environment is None else environment)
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


STAT_COUNTERS = ("searches", "searches_with_match", "bytes_searched", "bytes_printed", "matched_lines", "matches")
HUMAN_STATS = re.compile(
    rb"\n([0-9]+) matches\n([0-9]+) matched lines\n([0-9]+) files contained matches\n"
    rb"([0-9]+) files searched\n([0-9]+) bytes printed\n([0-9]+) bytes searched\n"
    rb"([0-9]+(?:\.[0-9]+)?) seconds spent searching\n([0-9]+(?:\.[0-9]+)?) seconds total\n\Z")


def json_comparison(data: bytes, returncode: int | None) -> dict:
    """Validate complete JSONL and its byte counters before removing durations."""
    issues, records, checks = [], [], []
    active_path = None
    active_printed = total_printed = summaries = 0

    def integer(value: object) -> bool:
        return type(value) is int and value >= 0

    def byte_object(value: object, field: str) -> bytes:
        if not isinstance(value, dict) or len(value) != 1 or not ("text" in value or "bytes" in value):
            raise ValueError(f"{field} must contain exactly one text or bytes field")
        if "text" in value:
            if not isinstance(value["text"], str):
                raise ValueError(f"{field}.text must be a string")
            return value["text"].encode("utf-8", errors="strict")
        if not isinstance(value["bytes"], str):
            raise ValueError(f"{field}.bytes must be base64 text")
        decoded = base64.b64decode(value["bytes"], validate=True)
        if base64.b64encode(decoded).decode("ascii") != value["bytes"]:
            raise ValueError(f"{field}.bytes is not canonical base64")
        return decoded

    def duration(value: object, field: str) -> None:
        if not isinstance(value, dict) or set(value) != {"secs", "nanos", "human"}:
            raise ValueError(f"{field} must contain secs/nanos/human")
        if not integer(value["secs"]) or not integer(value["nanos"]) or value["nanos"] >= 1_000_000_000 or not isinstance(value["human"], str):
            raise ValueError(f"{field} has invalid duration types or ranges")

    def stats(value: object) -> None:
        if not isinstance(value, dict) or set(value) != {"elapsed", *STAT_COUNTERS}:
            raise ValueError("stats must contain every reference counter and elapsed")
        for key in STAT_COUNTERS:
            if not integer(value[key]):
                raise ValueError(f"stats.{key} must be a nonnegative integer")
        duration(value["elapsed"], "stats.elapsed")

    def object_pairs(pairs: list[tuple[str, object]]) -> dict:
        obj = {}
        for key, value in pairs:
            if key in obj:
                raise ValueError(f"duplicate JSON key: {key}")
            obj[key] = value
        return obj

    def reject_constant(value: str) -> None:
        raise ValueError(f"non-JSON numeric constant: {value}")

    for index, raw in enumerate(data.splitlines(keepends=True)):
        try:
            record = json.loads(raw.decode("utf-8", errors="strict"), object_pairs_hook=object_pairs, parse_constant=reject_constant)
            if not isinstance(record, dict) or set(record) != {"type", "data"} or not isinstance(record["data"], dict):
                raise ValueError("record must contain type and object data")
            kind, body = record["type"], record["data"]
            if kind not in ("begin", "match", "context", "end", "summary"):
                raise ValueError(f"unknown JSON record type: {kind}")
            if kind == "summary":
                if set(body) != {"elapsed_total", "stats"} or active_path is not None:
                    raise ValueError("summary shape or unclosed subject")
                duration(body["elapsed_total"], "data.elapsed_total")
                stats(body["stats"])
                summaries += 1
                checks.append({"record": index, "type": kind, "actual_serialized_bytes": total_printed,
                               "reported_bytes_printed": body["stats"]["bytes_printed"]})
            else:
                byte_object(body.get("path"), "path")
                if kind == "begin":
                    if set(body) != {"path"} or active_path is not None or summaries:
                        raise ValueError("begin shape or subject/summary ordering")
                    active_path, active_printed = body["path"], len(raw)
                    total_printed += len(raw)
                elif kind in ("match", "context"):
                    if set(body) != {"path", "lines", "line_number", "absolute_offset", "submatches"} or body["path"] != active_path:
                        raise ValueError("match/context shape or subject path")
                    line_bytes = byte_object(body["lines"], "lines")
                    length = len(line_bytes)
                    if body["line_number"] is not None and (not integer(body["line_number"]) or body["line_number"] == 0):
                        raise ValueError("line_number must be null or a positive integer")
                    if not integer(body["absolute_offset"]) or not isinstance(body["submatches"], list):
                        raise ValueError("invalid absolute_offset/submatches types")
                    for submatch in body["submatches"]:
                        if not isinstance(submatch, dict) or set(submatch) not in ({"match", "start", "end"}, {"match", "replacement", "start", "end"}):
                            raise ValueError("invalid submatch shape")
                        match_bytes = byte_object(submatch["match"], "submatch.match")
                        if "replacement" in submatch:
                            byte_object(submatch["replacement"], "submatch.replacement")
                        if not integer(submatch["start"]) or not integer(submatch["end"]) or not submatch["start"] <= submatch["end"] <= length:
                            raise ValueError("invalid submatch byte range")
                        if match_bytes != line_bytes[submatch["start"]:submatch["end"]]:
                            raise ValueError("submatch bytes disagree with the original lines byte range")
                    active_printed += len(raw)
                    total_printed += len(raw)
                elif kind == "end":
                    if set(body) != {"path", "binary_offset", "stats"} or body["path"] != active_path:
                        raise ValueError("end shape or subject path")
                    if body["binary_offset"] is not None and not integer(body["binary_offset"]):
                        raise ValueError("binary_offset must be null or a nonnegative integer")
                    stats(body["stats"])
                    checks.append({"record": index, "type": kind, "actual_serialized_bytes": active_printed,
                                   "reported_bytes_printed": body["stats"]["bytes_printed"]})
                    active_path, active_printed = None, 0
            records.append(record)
        except (ValueError, TypeError, UnicodeError) as exc:
            issues.append(f"record {index}: {exc}")
    if data and (summaries != 1 or not records or records[-1].get("type") != "summary" or active_path is not None):
        issues.append("JSON must end in exactly one summary with every begun subject closed")
    if not data and returncode != 2:
        issues.append("non-error JSON invocation must emit its summary")
    for check in checks:
        if check["actual_serialized_bytes"] != check["reported_bytes_printed"]:
            issues.append(f"record {check['record']}: bytes_printed disagrees with actual begin/match/context serialization")
    normalized = json.loads(json.dumps(records, ensure_ascii=True))
    for record in normalized:
        body = record["data"]
        if isinstance(body.get("stats"), dict):
            body["stats"].pop("elapsed", None)
        if record["type"] == "summary":
            body.pop("elapsed_total", None)
    canonical = json.dumps(normalized, ensure_ascii=True, sort_keys=True, separators=(",", ":"))
    return {"kind": "json", "valid": not issues, "issues": issues, "canonical": canonical,
            "records": normalized, "serialized_byte_checks": checks}


def output_comparison(result: dict, mode: str) -> dict:
    data = result["stdout"]
    if mode == "json" or (mode == "adaptive" and data.lstrip().startswith(b"{")):
        return json_comparison(data, result["returncode"])
    match = HUMAN_STATS.search(data)
    if mode == "stats" or (mode == "adaptive" and match):
        if match is None:
            if result["returncode"] == 2 and not data:
                return {"kind": "stats", "valid": True, "issues": [], "canonical": "error-empty"}
            return {"kind": "stats", "valid": False, "issues": ["missing complete human stats block"], "canonical": ""}
        counters = [int(value) for value in match.groups()[:6]]
        prefix = data[:match.start()]
        canonical = json.dumps({"prefix_base64": base64.b64encode(prefix).decode("ascii"), "counters": counters}, sort_keys=True)
        return {"kind": "stats", "valid": True, "issues": [], "canonical": canonical,
                "counters": dict(zip(("matches", "matched_lines", "files_with_matches", "files_searched", "bytes_printed", "bytes_searched"), counters))}
    return {"kind": "bytes", "valid": True, "issues": [], "canonical": base64.b64encode(data).decode("ascii")}


def comparison_description(value: dict) -> dict:
    described = {key: item for key, item in value.items() if key not in ("canonical", "records")}
    described["normalized_sha256"] = hashlib.sha256(value["canonical"].encode("utf-8")).hexdigest()
    if "records" in value:
        described["normalized_records"] = value["records"]
    return described


def emit(report: dict, output: str | None) -> None:
    rendered = json.dumps(report, ensure_ascii=False, indent=2) + "\n"
    # argv can round-trip an invalid Unix path via surrogateescape. Keep the
    # report valid UTF-8 JSON while preserving those surrogate code units.
    rendered = rendered.encode("utf-8", errors="backslashreplace").decode("utf-8")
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
    parser.add_argument("--multi-random-cases", type=int, default=200)
    parser.add_argument("--seed", type=int, default=20261214)
    parser.add_argument("--timeout", type=float, default=15.0, help="seconds per process")
    parser.add_argument("--output", help="also write the JSON report to this path")
    parser.add_argument("--case", action="append", default=[], help="run only case names containing this text; repeatable")
    args = parser.parse_args()
    if args.random_cases < 0 or args.multi_random_cases < 0 or args.timeout <= 0:
        parser.error("--random-cases must be nonnegative and --timeout must be positive")
    started = time.perf_counter()
    report = {"schema_version": 1, "suite_version": 9, "kind": "zgrep-ripgrep-differential",
              "started_at_utc": utc_now()}
    try:
        zgrep, rg = executable(args.zgrep), executable(args.rg)
        report.update(zgrep=zgrep, rg=rg)
        report["executables"] = {"zgrep": {"path": zgrep}, "rg": {"path": rg}}
        for binary in report["executables"].values():
            binary["sha256_start"] = file_sha256(binary["path"])
        with tempfile.TemporaryDirectory(prefix="zgrep-differential-") as temporary:
            root = Path(temporary)
            base_environment = isolated_environment(root)
            versions = {}
            for name, path in (("rg", rg), ("zgrep", zgrep)):
                version = run([path, "--version"], root, args.timeout, environment=base_environment)
                versions[name] = {"returncode": version["returncode"],
                                  "stdout": version["stdout"].decode("utf-8", errors="backslashreplace"),
                                  "stderr": version["stderr"].decode("utf-8", errors="backslashreplace")}
            cases = (deterministic_cases(root) + stream_cases(root) + binary_cases(root) + filter_cases(root) + encoding_cases(root) + output_cases(root)
                     + randomized_cases(root, args.seed, args.random_cases) + multiliteral_cases(args.seed, args.multi_random_cases))
            if args.case:
                cases = [case for case in cases if any(text in case.name for text in args.case)]
                if not cases:
                    raise ValueError("no case names match --case")
            common = ["--color=never", "--no-heading", "--threads=1", "--sort=path"]
            results = []
            failures = []
            for case in cases:
                environment = case_environment(base_environment, case.env)
                reference = run([rg, *common, *case.args], root / case.cwd, args.timeout, case.input, environment)
                actual = run([zgrep, *common, *case.args], root / case.cwd, args.timeout, case.input, environment)
                reference_comparison = output_comparison(reference, case.comparison)
                actual_comparison = output_comparison(actual, case.comparison)
                passed = (not reference["timed_out"] and not actual["timed_out"]
                          and actual["returncode"] == reference["returncode"]
                          and reference_comparison["valid"] and actual_comparison["valid"]
                          and actual_comparison["kind"] == reference_comparison["kind"]
                          and actual_comparison["canonical"] == reference_comparison["canonical"])
                record = {"name": case.name, "category": case.category,
                          "args": list(case.args), "passed": passed,
                          "cwd": case.cwd, "env_overrides": case.env or {},
                          "comparison": {"requested": case.comparison,
                                         "rg": comparison_description(reference_comparison),
                                         "zgrep": comparison_description(actual_comparison)},
                          "rg": describe_result(reference, not passed),
                          "zgrep": describe_result(actual, not passed)}
                if case.input is not None:
                    record["stdin"] = {"bytes": len(case.input), "sha256": hashlib.sha256(case.input).hexdigest()}
                if case.note:
                    record["note"] = case.note
                results.append(record)
                if not passed:
                    failures.append(record)
            report.update({"seed": args.seed,
                      "versions": versions,
                      "environment": {"python": sys.version.split()[0], "platform": sys.platform,
                                      "configuration_isolation": {name: base_environment[name] for name in
                                          ("HOME", "XDG_CONFIG_HOME", "GIT_CONFIG_GLOBAL", "GIT_CONFIG_SYSTEM", "GIT_CONFIG_NOSYSTEM", "GIT_CONFIG_COUNT")}},
                      "comparison": "exact bytes or complete JSON/human stats with only durations removed; exit status exact; stderr diagnostic only",
                      "common_args": common,
                      "summary": {"total": len(cases), "passed": len(cases) - len(failures),
                                  "failed": len(failures),
                                  "deterministic": sum(c.category == "deterministic" for c in cases),
                                  "stream": sum(c.name.startswith("stream-") for c in cases),
                                  "binary": sum(c.name.startswith("binary-") for c in cases),
                                  "filters": sum(c.name.startswith("filters-") for c in cases),
                                  "encoding": sum(c.name.startswith("encoding-") for c in cases),
                                  "output": sum(c.name.startswith("output-") for c in cases),
                                  "randomized": sum(c.category == "randomized" for c in cases),
                                  "multi_randomized": sum(c.category == "multi-randomized" for c in cases),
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
