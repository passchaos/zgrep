# ripgrep binary reference

Audit date: 2026-12-14. Experiments use the installed `ripgrep 15.0.0` on Linux, with `--no-config --color=never --threads=1`. Owning sources were read from `~/Work/ripgrep`, HEAD `3e85c6c148fdce38a99ceeb9d2780dc7b03b4a4f`. This document records reference behavior and implementation advice; it does not claim that zgrep already implements every case.

## Policy selection

The search library defaults to **None**. The CLI selects a policy independently for each subject:

| CLI configuration | Explicit file | stdin | File found by directory traversal |
| --- | --- | --- | --- |
| Default / `--no-binary` / `--no-text` | Convert NUL | Convert NUL | Quit on NUL |
| `--binary` | Convert NUL | Convert NUL | Convert NUL |
| `-a` / `--text` | None | None | None |
| `--null-data` | None | None | None |

`--binary` and `-a` set the same low-level enum; the last flag wins. `--no-binary` and `--no-text` restore Auto rather than forcing every subject to Quit. `--null-data` disables binary detection regardless of that enum.

Explicit means stdin or a nondirectory entry at traversal depth zero. A directory supplied on the CLI is a traversal root; its files are implicit. Files produced by shell expansion, such as `rg hit dir/*`, are explicit because ripgrep sees file arguments. Explicit symlink files also use the explicit policy.

Sources: `crates/core/flags/lowargs.rs:235`, `crates/core/flags/hiargs.rs:1317`, `crates/core/haystack.rs:132`, `crates/core/search.rs:250`.

## Reader and slice semantics

The default line-buffer capacity is **65,536 bytes**. Binary detection belongs to buffer filling, before match or context callbacks for that fill.

**Reader + Quit:** scan newly read bytes for the first NUL, record its original absolute offset and truncate the line buffer there. The search glue immediately stops when it sees that offset. It does **not** search the prefix of the current fill, even if the prefix contains complete matching lines. Match events from earlier fills remain delivered. A long incomplete line can make one fill perform several reads or grow its buffer; “the fill containing NUL” is more precise than “the line containing NUL.”

**Reader + Convert:** replace every newly read NUL with the configured single-byte line terminator, recording only the first NUL offset. CRLF uses LF for replacement. Notify the sink about binary data before searching the fill. Conversion preserves byte lengths and absolute byte offsets; it can change line boundaries and line numbers. The search core continues until EOF or the sink asks it to stop.

**Reader + None:** leave every byte unchanged and issue no binary callback.

**Slice/mmap:** scan the prefix `[0, min(length, 65536))` for both Quit and Convert. Later binary detection is limited to matching lines and requested context lines. An unmatched, unrequested line containing a later NUL can be skipped without observation. Convert does not replace mapped bytes, although detection and sink suppression still apply. A mapped `x\0hit\n` therefore fails `^hit`; a Convert reader turns it into `x\nhit\n` and finds `^hit`.

Sources: `crates/searcher/src/line_buffer.rs:6`, `:405`; `crates/searcher/src/searcher/glue.rs:58`, `:114`, `:162`; `crates/searcher/src/searcher/core.rs:201`, `:514`; public contract in `crates/searcher/src/searcher/mod.rs:45`.

## Standard printer and exact messages

Binary observation is not an I/O error. The standard printer records `binary_data`, then applies the following behavior:

| Policy | Match callback after binary observation | Context callback after binary observation | Finish |
| --- | --- | --- | --- |
| Convert | Increment official match count, then suppress output and stop | Suppress output and stop | Print binary message only if an official match callback was delivered |
| Quit | Current fill or current binary match/context is stopped by the core | Stopped by the core | Retain older output and print warning only if an official match callback was delivered earlier |
| None | Print normally | Print normally | No binary message |

Before-context precedes the match callback. If Convert stops during before-context, the internally found match has never been delivered to the printer: official match count stays zero, no binary message is printed, and standard search exits 1. This occurs for `ctx\0\nhit\n` searched with `-B1`, including an explicit file.

Exact colorless stdout formats, where `N` is a decimal original byte offset:

```text
binary file matches (found "\0" byte around offset N)\n
WARNING: stopped searching binary file after match (found "\0" byte around offset N)\n
```

The displayed `\n` at the end denotes one actual LF. The quoted `"\0"` contains a backslash followed by zero, not an actual NUL. If filename printing is active, prepend `PATH: `; for stdin under `-H`, PATH is `<stdin>`. The default explicit single-file and stdin forms have no path prefix. Traversal normally has a path prefix. `-I` / `--no-filename` remove it.

`-n`, `-o`, `-b` and `--column` do not add line, column or match-offset fields to the binary message. `--heading` still produces the same single-line binary message; an earlier normal match may already have printed its heading. Filename NUL mode is `--null` / `-0` in rg: binary messages still use `PATH: ...` and end with LF. In contrast, `-l -0` emits `PATH` followed by NUL. `--no-messages` does not suppress these stdout messages. Every binary-message experiment here had empty stderr.

Sources: `crates/printer/src/standard.rs:775`, `:809`, `:832`, `:1397`; official `has_match` at `:667`.

## Summary modes and official exit status

Summary printers never write the standard binary message or warning. Convert summaries can count matching events throughout binary content; they are not subject to standard-printer suppression.

| Mode | Official successful result | Early stop on first matching event without stats? |
| --- | --- | --- |
| `-q` | Official match count > 0 | Yes |
| `-l` | Official match count > 0; print path | Yes |
| `-c` | Official match count > 0; print count | No |
| `--count-matches` | Official match count > 0; print occurrence count | No |
| `--files-without-match` | Official match count == 0; print path unless filtered by Quit | No |
| `--files-without-match -q` | Official match count == 0 | No |

On finish, if **Quit** observed binary data, the summary printer clears the official match count and returns **before printing any summary output**. Consequently:

- `-c`, `-l`, and ordinary `-q` then report no official match and normally exit 1.
- `--files-without-match` and its quiet form then consider the zero count successful and can exit 0 **without printing a path**. This was observed for both an early binary file and a file with a delivered match followed by later binary data.
- `-q` or `-l` can stop in an earlier fill before the later NUL is read. Then no binary offset is known, the match survives, and exit is 0. A later `-c` scan of the same implicitly traversed file can instead exit 1 with no count.
- `--stats` disables the simple early-stop path, so it needs its own difference tests.

Standard and matching summary modes exit 0 for an official match, 1 for no official match, and 2 for an actual error. The binary stdout warning does not set error status. At top level, quiet success can take precedence over an error from another subject; ordinary successful output with an error exits 2.

Sources: `crates/printer/src/summary.rs:128`, `:510`, `:637`, `:724`; `crates/core/main.rs:94`.

## Empirical cases

For the tables below, `B(N)` and `W(N)` abbreviate the exact binary message and warning above. Normal path prefixes are omitted in the cells. All reported stderr is empty.

Fixture **early**:

```python
b"hit-before\nnon\0tail\nhit-after\n"  # 30 bytes; first NUL offset 14
```

| Subject and policy | Standard stdout / exit | `-q` exit | `-l` stdout / exit | `-c` stdout / exit |
| --- | --- | --- | --- | --- |
| Explicit file, default, either backend | `B(14)` / 0 | 0 | path / 0 | `2\n` / 0 |
| stdin, default, either mmap flag | `B(14)` / 0 | 0 | `<stdin>\n` / 0 | `2\n` / 0 |
| Traversed file, default, either backend | empty / 1 | 1 | empty / 1 | empty / 1 |
| Traversed file, `--binary` | `B(14)` / 0 | 0 | path / 0 | `2\n` / 0 |
| Any subject, `-a` | both original matching lines / 0 | 0 | path / 0 | `2\n` / 0 |

Fixture **late**:

```python
b"hit-before\n" + b"x\n" * 40000 + b"non\0tail\nhit-after\n"
# 80,030 bytes; first NUL offset 80,014, in a nonmatching line
```

| Subject / backend | Standard stdout / exit | `-q` / `-l` | `-c` stdout / exit |
| --- | --- | --- | --- |
| Explicit / `--no-mmap` | `hit-before\n` then `B(80014)` / 0 | success / 0 | `2\n` / 0 |
| Traversed / `--no-mmap` | `hit-before\n` then `W(80014)` / 0 | success / 0 | empty / 1 |
| Explicit / `--mmap` | both matching lines / 0 | success / 0 | `2\n` / 0 |
| Traversed / `--mmap` | both matching lines / 0 | success / 0 | path + `2\n` / 0 |

Removing `hit-after\n` preserves the same standard-message distinction: the reader observes the NUL at EOF, while mmap skips its nonmatching line. If the only late line is `hit\0tail\n` after `b"x\n" * 40000`, NUL offset is 80,003. Explicit Convert prints `B(80003)` and succeeds; implicit Quit returns 1 without output for both backends because the binary matching line is checked before its match callback.

The 64 KiB boundary was checked with a prefix matching line, filler nonmatching lines, NUL in a nonmatching line at the requested offset, and a final matching line:

| First NUL offset | Explicit reader | Implicit reader | Explicit mmap | Implicit mmap |
| --- | --- | --- | --- | --- |
| 65,535 | `B(65535)`, exit 0 | empty, exit 1 | `B(65535)`, exit 0 | empty, exit 1 |
| 65,536 | first match + `B(65536)`, exit 0 | first match + `W(65536)`, exit 0 | both matches, exit 0 | both matches, exit 0 |
| 65,537 | first match + `B(65537)`, exit 0 | first match + `W(65537)`, exit 0 | both matches, exit 0 | both matches, exit 0 |

stdin remains a reader even under `--mmap`. Its complete-input tests at offsets 32,768 and 65,535 produced only a binary message; offsets 65,536 and 80,014 retained the first match before that message. A controlled stdin experiment supplied a complete 65,536-byte clean first buffer before later binary data: `--line-buffered` delivered `hit-before\n` before the later NUL, and `-q` exited 0 after the first buffer without needing the later bytes.

Context cases use `b"x\n" * 40000` for the late prefix:

| Body / context | Explicit reader | Explicit mmap | Implicit reader | Implicit mmap |
| --- | --- | --- | --- | --- |
| `ctx\0\nhit\n`, `-B1`, early or late | empty / 1 | empty / 1 | empty / 1 | empty / 1 |
| `hit\nctx\0\n`, `-A1`, early | `B(7)` / 0 | `B(7)` / 0 | empty / 1 | empty / 1 |
| `hit\nctx\0\n`, `-A1`, late | `B(80007)` / 0 | `hit\n` + `B(80007)` / 0 | empty / 1 | `hit\n` + `W(80007)` / 0 |

## mmap choice

The search library defaults to Never. The CLI's Auto choice tries mapping when there are at most ten paths and every path is a file; a directory traversal normally selects the reader. `--mmap` requests mapping where possible and `--no-mmap` disables it. stdin and streams always use readers; a failed mapping falls back to reading. The checked source also avoids mmap on macOS.

Even a mapped file falls back to a decoder reader when explicit encoding or detected BOM requires transcoding. Multiline search may use a map or a whole-file heap buffer, both of which use the prefix-plus-match/context detection strategy. Therefore binary policy and backend must be separate options, and reader tests must pin `--no-mmap` to avoid default-heuristic drift.

Sources: `crates/core/flags/hiargs.rs:239`, `crates/searcher/src/searcher/mmap.rs:94`, `crates/searcher/src/searcher/mod.rs:711`, `:780`, `:844`.

## Matcher restrictions

When any CLI binary detection is active, the Rust matcher separately bans literal NUL and a singleton NUL class, including in `-U`. `--binary` still bans literal NUL; it enables Convert rather than raw text. `-a` removes this binary-byte ban. `--null-data` also removes it, while its ordinary line-terminator restriction independently rejects literal NUL until `-U` is enabled.

The binary-byte ban and line-terminator restriction must remain independent checks:

| Pattern | Binary-byte ban 0 | Nonmultiline LF restriction |
| --- | --- | --- |
| `\x00`, `[\x00]`, `\x00|ab` | reject | otherwise allow |
| `\x00|a`, `[\x00a]`, `[^\x00]` | allow | allow |
| `[\n\x00]` | allow: class has another character | allow: class has another character |

Combining both forbidden bytes into one set would incorrectly reject `[\n\x00]`. ripgrep's `ban.rs` checks normalized HIR, and the complete one-character alternation `\x00|a` becomes a class. This is distinct from runtime binary observation.

Sources: `crates/core/flags/hiargs.rs:522`, `crates/regex/src/ban.rs:9`, `crates/regex/src/strip.rs:65`.

## Implementation and difference-test priorities

1. Carry `subject_kind`, `binary_policy`, `first_binary_offset`, and backend separately. Select policy per file; preserve explicit arguments and stdin through traversal.
2. Have the reader scan and convert newly read bytes before handing the current batch to shared line state. Issue binary notification before current-batch match/context events. Quit discards the current fill from matching, while previously delivered events remain.
3. Let the printer track delivered match callbacks independently of regex candidates and core statistics. A suppressed Convert match callback counts officially; a before-context stop before that callback does not.
4. Finish should carry the first original binary offset. Standard emits one message only after official matching events. Summary under known Quit clears official matching state and emits no count or path. Preserve the files-without-match zero-count exit quirk.
5. Keep Convert data replacement confined to reader buffers. A slice must use prefix-plus-match/context observation to reproduce mmap behavior. Never scan every byte of a mapped file before searching if claiming rg parity.
6. Pin and test `--no-mmap`/`--mmap` independently for early binary, offsets 65,535/65,536/65,537, later nonmatching NUL, later matching NUL, and before/after context. Include explicit file, directory traversal, and stdin.
7. Cross standard, `-q`, `-l`, `-c`, `--count-matches`, files-without-match and its quiet form with default, `--binary`, `-a`, and `--null-data`. Add `--stats`, `-m1`, inversion, CRLF, zero matches, a huge unterminated line, and NUL runs as follow-up cases; those combinations were not all experimentally covered here.
8. Compare stdout bytes, stderr bytes and exit code separately. Include `-I`, `-H`, `--heading`, `-n`, `-o`, and `-0`; binary messages ignore match-number fields and filename NUL termination.
9. Verify literal NUL bans independently from runtime policy and line-terminator bans, including `-F` raw NUL, `-U`, multi-character classes, and complete character alternations.

The experiments above covered the listed cases only. They used raw ASCII/NUL data and did not cover transcoding, JSON output, Windows path handling, macOS mmap fallback, or every short-read schedule.
