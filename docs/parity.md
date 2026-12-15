# ripgrep parity and measurement

`zgrep` aims to reproduce ripgrep's search output and exit status for the options
below. `tools/differential.py` is the executable specification: it constructs a
temporary corpus, invokes both programs with identical arguments, and compares
stdout as bytes and the process exit status. Error wording on stderr is recorded
for diagnosis and is not required to be identical.
Both tools run without `RIPGREP_CONFIG_PATH` so a local ripgrep configuration
cannot silently change the reference behavior. Reports record tool versions.
Both tools also hash each executable before and after the run and record UTC
start/end timestamps. A changed or unreadable executable invalidates the report
and makes the script exit with `2`, even if the search outputs agreed.

## Targeted command surface

The table describes behavior exercised by the differential suite. Suite 9
retains all 1893 suite 8 cases and adds 200 seeded multi-pattern cases. The
current [serial report](evidence/rust-pattern-serial-final.json.gz),
[parallel report](evidence/rust-pattern-parallel-final.json.gz) and
[validation record](evidence/rust-pattern-validation.md) identify the tested build.
Earlier reports remain separate from final evidence. The additional Rust regex matrix passes 2096/2096 cases, and the ordered pattern-source/stdin matrix passes 244/244; their complete reports and source fingerprints are retained in the validation record.

| Area | Options and behavior |
| --- | --- |
| Patterns | Positional `PATTERN`, ordered `-e PATTERN`, `-f FILE` and `-f -`, first-duplicate retention, strict pattern UTF-8, late explicit-source path allocation, regular expressions, `-F` fixed strings |
| Matching | `-i`, `-s`, `-S`, `-w`, `-x`, `-v`; scoped byte/Unicode, Rust flags, ASCII POSIX classes, source syntax validation and capture ordering |
| Output | Matching lines, `-n`, `-b`, `--column`, `-o`, `-c`, `--count-matches`, `-q`, `-l`, `--files-without-match` |
| Replacement and structured output | `-r` / `--replace`, capture references, `--json`, `--stats`, mode ordering and complete JSON/statistics contracts |
| File names | Multiple paths, `--no-filename` / `-I`, `--with-filename` / `-H`, `-0` NUL filename delimiters |
| Context and limits | `-A N`, `-B N`, `-C N`, `-m N`, `--context-separator`, `--no-context-separator`; overlapping context is emitted once |
| Traversal | Directory recursion, `.gitignore` / `.ignore` (literal basename index), `-g GLOB`, `--hidden`, `--no-ignore`, `--files`, `-L` / `--follow`, explicit symlink paths |
| Record handling | LF, CRLF, missing final newline, UTF-8 byte offsets, `-a`, `--crlf`, `--null-data`, `-U`, `--multiline-dotall` |
| Encoding | UTF-8/UTF-16 BOM, `-E` / `--encoding`, `--no-encoding`, all 39 selectable WHATWG encodings and 222 labels, malformed bytes and decoder boundaries |
| Thread and deterministic controls | `--color=never`, `--no-heading`, `-j1/2/4/0`, `RIPGREP_THREADS`, `--sort=path/none`, `--no-mmap`, `--mmap` |
| Streaming | Explicit `-` and implicit stdin, mixed stdin/file paths, `--no-mmap` file reads and pipes |
| Binary handling | Default explicit-file/stdin and traversal policies, `--binary`, `-a`, NUL detection before/after 64 KiB, summary modes, context, raw bytes and NUL patterns |
| Ignore sources | `.rgignore`, `.ignore`, Git ignore/info-exclude/global rules, ancestors, nested repositories, gitfile/commondir worktrees, explicit `--ignore-file` |
| Filter controls | `--no-ignore-parent`, `--no-ignore-vcs`, `--no-ignore-global`, `--no-ignore-dot`, `--no-ignore-exclude`, `--no-require-git`, `--ignore-file-case-insensitive` |
| Types and overrides | `-t` / `-T`, `--type-add`, `--type-clear`, complete `--type-list`, `--iglob`, brace alternatives, POSIX classes, Unicode glob ranges |

Search exits with `0` when a match is selected, `1` when no match is selected,
and `2` on an error. Output details depend on the selected mode: for example,
`--null-data` uses NUL record terminators, `--files-without-match` selects file
names with no matches, and context lines use different prefix separators from
matching lines. `-L` follows symbolic links; `-h` displays help and is not an
alias for `--no-filename`. Help wording differs between the tools and is not
subject to byte-for-byte output comparison. These
details are checked against the installed ripgrep rather than assumed.

This target surface does not promise PCRE2 features, lookaround, backreferences, every
ripgrep option, Unicode normalization, or identical diagnostics. Changes to the
supported surface should update both the CLI and the deterministic cases. A
passing run demonstrates agreement on its corpus and reference version; it is
not proof of agreement on all possible regexes or files.

An initial run saved in [initial-differential.json](evidence/initial-differential.json)
reported 229 agreements and 65 differences across 294 cases. That suite included
incorrect expectations for `-L` and `-h`. Suite version 2 corrects those arguments
and extends coverage, so its totals cannot be compared directly with that
initial run. The initial valid cases also exposed differences in empty-pattern
occurrence counts, inverted prefixes, NUL counts, context output, glob traversal,
and mixed successful/error paths.

Suite version 3 adds `-o` coverage and executable hashes at both run boundaries.
Its [saved differential report](evidence/differential.json) records 374 agreements
across 374 cases: 174 deterministic cases and 200 random cases. Empty `-o`
matches, `-v -o` output, and byte-offset prefixes for spanning `-U -o` matches
agree on this corpus. Both executable hashes agreed at the start and end.
This establishes agreement on the tested cases; wider regex, filesystem and
binary behavior remains part of the full goal.

Suite version 4 adds 75 stream cases, for 249 deterministic and 200 randomized
cases by default. These additions compare files and real stdin pipes under
`--no-mmap`, including empty input, CRLF, NUL records, UTF-8/UTF-16 BOM decoding,
malformed tails, count/quiet/max-count/only-matching/context modes, input over
64 KiB, a long record, and UTF-8/UTF-16 scalars across a 64 KiB boundary. The new
harness passed a ripgrep-versus-ripgrep self-check, and all 75 additions now
agree with ripgrep in the saved suite version 5 run.

Suite version 5 adds 50 binary cases. Its
[streaming and binary report](evidence/streaming-differential.json) records
499 agreements across 499 cases: 299 deterministic and 200 randomized.
This includes the default mmap choice for a roughly 77 KiB explicit file with
a late NUL on a nonmatching line, as well as pinned `--mmap` and `--no-mmap`
versions. The CLI's Auto choice maps files of any size when there are at most
ten paths and every path is an explicit file; directory traversal uses readers.
The previous 498/499 result is retained in
[streaming-differential-initial.json](evidence/streaming-differential-initial.json).
The final report records matching executable hashes at both boundaries, with
zgrep SHA-256 `07d1cedb00442cefd2eeb57b567fb9e12cf227db962c6060a2657d62e7f4cdae`.

The new binary cases include short stdin supplied in one write, explicit files,
directory traversal, `--binary`, count/quiet/file-list/without-match modes,
before/after context, late NULs, filename suppression/NUL delimiters,
`--no-messages`, raw `-a` bytes, multiline NUL patterns and flag precedence.
See [binary-reference.md](binary-reference.md) for the reference's policy,
callback and backend distinctions. These cases do not establish agreement for
every short-read schedule on an arbitrarily timed binary pipe.

More general ignore/glob syntax remains incomplete; see [ignore.md](ignore.md)
for module boundaries and pending syntax. Automatic BOM decoding and the listed
binary cases and all WHATWG encoding selections are covered on the listed corpus.
The suite also does not
yet cover symlink cycles, inaccessible paths, every output-mode precedence
combination, or platform-specific filesystem behavior.

## Directory filtering additions

Suite version 6 adds 112 filter cases, for 411 deterministic plus 200 randomized
cases by default. Every process runs with an isolated `HOME`, `XDG_CONFIG_HOME`,
`GIT_CONFIG_GLOBAL` and `GIT_CONFIG_SYSTEM`, plus `GIT_CONFIG_NOSYSTEM=1` and
`GIT_CONFIG_COUNT=0`. Inherited Git config key/value overrides and
`RIPGREP_CONFIG_PATH` are removed. Empty baseline config files and directories
prevent fallback to the user's global ignore files. Individual cases can supply
a fixture-relative working directory and explicit environment overrides; both
are recorded in JSON.

The new corpus checks source priority, parent discovery, the default Git
requirement outside repositories, nested Git barriers, worktree gitfiles and
relative/absolute commondir paths, HOME/XDG/global/system exclude selection,
quoted tilde paths, custom ignore ordering, case-insensitive automatic and global ignore files,
explicit-file bypass, type selections and glob overrides. `--no-ignore` disables
automatic `.rgignore`, `.ignore` and Git sources while retaining explicit
`--ignore-file`. `--no-ignore-dot` disables both `.rgignore` and `.ignore`, with
Git and explicit sources retained. The reference Git-source control is
`--no-ignore-vcs`.
The reference applies case-insensitive matching to automatic and global rules,
but keeps explicit `--ignore-file` rules case-sensitive. HOME and
`GIT_CONFIG_GLOBAL` regression cases verify the positive global behavior.

Rule sources are checked in this order: `.rgignore`, `.ignore`, `.gitignore`,
Git info/exclude, global excludes, then explicit `--ignore-file` rules. Within
one source, a deeper scope and then a later rule wins. A nested Git root cuts off
older Git-local rules while parent `.ignore` and `.rgignore` rules still apply.

Reference checks also preserve less obvious behavior: a missing custom ignore
file produces a diagnostic but matching searches still exit successfully;
Git include chains and repository-local `core.excludesFile` are not expanded by
the reference's lightweight global-config parser. Relative gitdir values in
worktree files are interpreted from the process working directory, so the corpus
also uses absolute gitdir values to exercise effective linked-worktree excludes.

Type tests compare the complete `--type-list` output, not a subset. The formal
reference is ripgrep 16.0.0 revision `3e85c6c148fdce38a99ceeb9d2780dc7b03b4a4f`,
whose table has 231 names and aliases and 647 glob entries; see
[types.md](types.md) for its imported source and lifecycle. Tests include `all`
snapshots, delayed selection validation, include copies, unknown/cleared types,
selected versus unselected malformed globs, and empty-alternative
handling for type globs and CLI overrides. Ignore-file cases also include BOM,
CRLF, an invalid UTF-8 line, later valid rules and `--no-messages`; the reference
silently skips that invalid line while retaining the valid rules. Earlier reports used ripgrep 15.0.0
and remain historical evidence for their listed cases.

For the current filter phase, use the explicit reference executable:

```sh
python3 tools/differential.py --zgrep zig-out/bin/zgrep \
  --rg /home/passchaos/Work/ripgrep/target/release/rg \
  --random-cases 200 --case filters- --output filters-differential.json
```

Omit `--case filters-` to run the complete 611-case suite. A reference-versus-
reference run checks the harness; it does not establish that zgrep already
implements these additions.
The initial zgrep run is preserved in
[filters-differential-initial.json](evidence/filters-differential-initial.json):
599 of the previous 609 cases passed, with nine output-order differences and
one explicit-ignore case-sensitivity difference. Two positive global regression
cases were added afterward. The
[final filter report](evidence/filters-differential.json) passes all 611 cases:
411 deterministic, including 112 filter cases, plus 200 randomized. Output
ordering preserves explicit root argument order and directory component order;
case-insensitive global rules and case-sensitive explicit ignore files agree.
The reference is ripgrep 16.0.0 revision `3e85c6c148`, and both executable hashes
were unchanged at the start and end. The tested zgrep SHA-256 is
`9805e31684fd6e6f455c3560f3232610eae9b22d05eb9507d1f00dd4c4303f0b`;
the reference SHA-256 is
`b34d842ed953e640337d17e5ab29530713d76cdc446172f311617e47beea720d`.
The complete 611-case suite passed an rg 16-versus-rg 16 harness self-check.

## Named encoding additions

Suite version 7 retains all 611 earlier cases and adds 1023 encoding cases,
for 1434 deterministic plus 200 randomized cases. Every canonical family uses
representable non-ASCII text, with supplementary UTF-16/GB18030 characters,
extended Korean text, and currency characters that distinguish Windows encodings
from related ISO encodings. The corpus checks file/stdin, pinned reader/mmap,
multiline search, decoded byte offsets and columns after non-ASCII text,
counts/quiet/max/context/multiple paths, and high-byte or malformed edge input.

The complete label data comes from `encoding_rs` 0.8.44's paired
`LABELS_SORTED` and `ENCODINGS_IN_LABEL_SORT` tables. All 222 accepted label-to-
family pairs were checked against that source. Its six replacement labels are
rejected by ripgrep's `for_label_no_replacement`; see
[encoding-reference.md](encoding-reference.md) for the source and retained
notices. Ordinary labels use ASCII case folding and trim only ASCII space,
tab, LF, CR and form feed. The CLI controls `auto` and `none` must be exactly
lowercase; uppercase or padded forms are rejected. `--no-encoding` resets to
auto. `ascii` and `iso-8859-1` select Windows-1252, not an ASCII-only decoder.

Auto leaves unmarked bytes and malformed UTF-8 raw, stripping a source UTF-8
BOM where present. Explicit UTF-8 replaces malformed input. A source UTF-8 BOM
does not override an explicit legacy encoding, while UTF-16 BOMs override the
requested encoding. Source BOM removal and a decoder's matching-BOM removal are
separate, so repeated and opposite-endian BOMs have dedicated cases. The short
matrix includes empty, one-byte, incomplete `EF BB`, two-byte UTF-16 BOM-only,
and three-byte UTF-8 BOM-only input. Encoding recognition needs three bytes,
but source stripping independently removes a two-byte UTF-16 BOM at EOF;
`none` preserves those bytes. UTF-32 labels are rejected, and auto does not add
UTF-32 sniffing.

Curated cases check Big5's four double-scalar sequences, Shift_JIS invalid/private
bytes, GBK four-byte decoding and 2022 mapping points, GB18030 truncated and
out-of-range sequences, ASCII-trail reconsumption in CJK, ISO-2022-JP escapes
and state changes, and UTF-16 high-surrogate/odd tails at EOF. The decoder binary
cases distinguish the three-byte peeker, 8192-byte raw decoder batches, expanded
UTF-8 offsets, and short-prefix delivery. Binary diagnostics use decoded UTF-8
offsets after transcoding.

The initial [encoding report](evidence/encoding-differential-initial.json)
records 1616 agreements across the previous 1630 cases, with unchanged executable
hashes. All earlier 611 cases agree. Eleven differences concern `--no-encoding`
resetting to raw `none` rather than auto; three concern invalid UTF-8 byte `C0`
being emitted as `U+0001` instead of a replacement character. Four regression
cases were added afterward for malformed UTF-8 leads and scalar boundaries,
including legitimate NUL/SOH controls that must remain intact. The complete
1634-case corpus passes the final zgrep build. The 118 Debug/ReleaseFast tests
and 900 independent malformed-byte checks also pass; see
[encoding-validation.md](evidence/encoding-validation.md). Run the
full suite or use `--case encoding-` for the affected cases:

```sh
python3 tools/differential.py --zgrep zig-out/bin/zgrep \
  --rg /home/passchaos/Work/ripgrep/target/release/rg \
  --random-cases 200 --output encoding-differential.json
```

## Replacement, JSON and statistics additions

Suite version 8 retains all 1634 earlier cases and adds 259 output cases, for
1693 deterministic plus 200 randomized cases. The additions include 115
replacement cases, 82 JSON/mode cases, 22 human-statistics cases, and 40
regressions added after the first output run. Replacement coverage includes
numbered and named captures, numbering across repeated `-e` patterns, optional
and missing groups, empty matches, dollar/backslash grammar, actual LF in the
replacement, variable-length `-o` output with transformed replacement offsets/columns,
multiline matching, inverted context, invalid bytes and invalid Unix paths.

Replacement references use the longest ASCII word after `$`: `$1a` looks up
`1a`, while `${1}a` appends `a` to group 1. `$$` is a literal dollar, and
backslash sequences remain literal. Empty or malformed braced references stay
literal; valid but absent references expand to empty text. Rich capture names
containing periods, brackets or non-ASCII characters are accepted by the
reference regex parser, but their corresponding braced replacement strings are
not ASCII word references and remain literal.

JSON cases check all five record types, ordered subjects/records/submatches,
text versus base64 byte objects, line-number nullability, original match ranges,
replacement metadata, context/inversion, quiet statistics, adjacent spanning
matches, max-count, binary offsets, errors, decoding/BOMs, invalid paths and
global/scoped Unicode-disabled byte matching. The byte-mode cases remain gates
for the reusable matcher. `--json -r` adds a replacement byte
object to each submatch and preserves original lines and match offsets; `-o`
does not trim JSON records. Quiet JSON emits only its summary with complete
statistics. Count/list modes and JSON follow argument order.

JSON comparison parses every JSON Lines object, rejects duplicate keys and
non-JSON numeric constants, validates all record/statistics types, and compares
the complete records with object-key order ignored. Only `stats.elapsed` and
summary `data.elapsed_total` are removed, after validating their typed shapes.
Record, path, base64, submatch and counter data remain intact in comparison and
the saved normalized records. Submatch bytes must agree with their original
line byte ranges.

At each end record, `bytes_printed` is independently checked against the actual
serialized byte lengths of that subject's begin/match/context records, including
their LF terminators. Summary `bytes_printed` must equal the total across those
records. End/summary records are excluded from that count, and reported values
are never rewritten or normalized. Equivalent object-key order changes do not
alter these lengths. Human statistics preserve the entire preceding stdout and
all six integer counters, validate the complete reference footer shape, and
ignore only the two elapsed-time numbers.

The first [output report](evidence/printer-output-initial.json) recorded 212
agreements across the original 217 output cases. Further regressions preserve
ordinary versus true-multiline replacement behavior, adjacent spanning JSON
records, after-context matching counters, m0's completely empty output, and
terminated/unterminated dollar-anchor fallback. A complete reference-versus-
reference run checks the new harness; it does not substitute for the final
zgrep gate.
The two additional late-binary directory cases distinguish normal JSON success
after an emitted match from quiet JSON's binary-quit result, while retaining
the same complete statistics.
The complete 1891-case corpus and two additional late-binary JSON regressions passed rg 16-versus-rg 16 self-checks. Comparator
mutation checks accept duration/key-order changes and reject altered counters,
paths, submatches, extra fields, duplicate keys and malformed human statistics.

```sh
python3 tools/differential.py --zgrep zig-out/bin/zgrep \
  --rg /home/passchaos/Work/ripgrep/target/release/rg \
  --random-cases 200 --output output-differential.json
```

Use `--case output- --random-cases 0` for the 259 focused output cases.
The final ReleaseFast zgrep gate passed 1893/1893, with unchanged executable
hashes. Debug and ReleaseFast each passed 170/170 unit tests; see
[printer validation](evidence/printer-validation.md) for results and limits.

## Differential validation

Suite 9 retains the complete suite 8 corpus and adds 200 seeded multi-pattern
stdin cases. They combine ordered fixed-string patterns, Unicode case folding,
empty patterns, word/line boundaries, inversion, only-matching/context output
and malformed UTF-8 neighbours. Unicode word constraints reject continuation
positions and undecodable adjacent scalars; ordinary empty matching keeps byte
positions. The default total is 2093 (1693 deterministic, 200 earlier random,
200 multi-pattern random). `--multi-random-cases 0` reproduces the earlier 1893
case surface; `--case multi-random` isolates the new corpus.

Build `zgrep` first, then run:

```sh
python3 tools/differential.py --zgrep zig-out/bin/zgrep --rg rg \
  --random-cases 200 --seed 20261214 --output differential.json
```

The deterministic cases cover empty files and patterns, unterminated lines,
LF and CRLF, Unicode, binary input treated as text, NUL records, UTF-8 and UTF-16
BOM input, malformed UTF-16 and odd tails, empty-pattern counts over multibyte
UTF-8, multiple patterns, patterns containing newlines, pattern files with empty
contents, blank lines, CRLF and missing final newlines, case mode precedence,
word and line boundaries, inverted line and
occurrence counts, byte offsets and columns, filename prefixes, context merging,
match limits, `-o` occurrence output with prefixes, empty and inverted matches,
CRLF and NUL records, multiline spanning and `-o` output, ignored and hidden
paths, globs, file listing,
symbolic-link following, explicit symlink paths, and errors. A literal newline
inside a pattern argument requires `-U`, including with `-F`; it matches across
records. A regex such as `alpha\nbeta` can also use an escaped newline under
`-U`. Pattern files supply one pattern per line. The multiline fixture includes
standalone `alpha` and `beta` lines, which distinguish a spanning pattern from
two separate patterns.
`--multiline-dotall` changes dot behavior when `-U` is enabled and does not enable
multiline search by itself. Random cases use a fixed seed, short files, basic regexes, and
combinations of supported flags. `--random-cases 0` runs only the deterministic
suite. `--case context` selects case names containing `context`; repeat `--case`
to select additional groups.

The script emits JSON to stdout and optionally writes the same JSON with
`--output`. Its own exit status is `0` for complete agreement, `1` for observed
differences, and `2` for setup or execution errors. Failures include arguments,
both exit statuses, stdout in readable and base64 forms, and stderr. Base64
preserves NUL and arbitrary bytes. All temporary input files are removed after
the run; the seed and case arguments make randomized failures reproducible.
Stream cases provide bounded fixture bytes through `subprocess.run(input=...)`,
which uses a pipe, and record stdin size and SHA-256. These fixtures are small;
the large memory check below uses incremental production instead. The reference
label for `-H` with stdin is the literal lowercase `<stdin>`.

## Streaming memory and early exit

```sh
python3 tools/stream_memory.py --zgrep zig-out/bin/zgrep --rg rg \
  --size-mib 256 --max-rss-mib 64 --output stream-memory.json
```

This Linux tool generates repeated matching records without keeping the entire
input in Python memory. The producer retains at most a 64 KiB block and writes
through a nonblocking pipe. Finite cases run `-a -c`, `-a -q`, and `-a -m 1 -c`
under `--no-mmap`. Ripgrep's result is checked against the known generated row
count before zgrep's stdout bytes and exit status are accepted. Stream size is
rounded down to complete records after the optional BOM; actual bytes and rows
are recorded.

Two further cases keep supplying data through a slow infinite pipe. Both `-q`
and `-m 1` must exit successfully before producer EOF within `--early-timeout`
(default 5 seconds). A reader that waits for EOF times out. The script kills and
reaps timed-out children, joins the producer thread, and reports bytes written,
whether EOF was reached, elapsed time, and cleanup status. Finite invocations
have a separate `--timeout`, default 30 seconds.

`wait4` supplies peak RSS for each child, including process startup, independently
of the Python parent's RSS. `--max-rss-mib` is an explicit optional measured RSS
budget. `--limit-as-mib 64` can additionally apply a 64 MiB address-space limit to
zgrep; it first checks a one-record invocation under that limit. A failed probe
means the requested budget is not validated for that build, rather than proving
a streaming regression. Address space and resident memory are different measures,
so the script does not infer one from the other.

Repeat `--encoding ascii --encoding utf-16-le --encoding utf-16-be` to check
automatic BOM decoding with each wire format; ASCII is the default. `--scenario`
selects case names, and `--build-label` records a caller-supplied description.
Reports include executable hashes at both boundaries, UTC timestamps, host load,
count verification and per-case raw memory/process/producer measurements. A
successful ripgrep self-check validates the harness independently of zgrep.
The [saved zgrep memory report](evidence/stream-memory.json) passed all 15 cases
across ASCII, UTF-16 LE and UTF-16 BE at about 256 MiB per finite input, with an
explicit 64 MiB RSS budget. Peak child RSS was about 24.32 MiB, including
startup. Counts matched ripgrep, and all quiet/max-count cases exited before EOF;
the slow infinite-pipe cases completed without timeout. Both executable hashes
were unchanged. This report establishes the measured behavior for repeated short
records and these modes. It did not apply `RLIMIT_AS` and does not establish a
constant memory bound for arbitrary long records or multiline regexes.
The memory and differential reports tested the same zgrep executable hash.
The earlier successful memory run remains in
[stream-memory-initial.json](evidence/stream-memory-initial.json).

The memory tool also generates all 39 named WHATWG wire formats, plus `latin1`.
`--encoding` selects the generated format; named formats automatically pass the
matching `-E` label to each child. `-E` / `--search-encoding` overrides that label.
Each named stream searches its non-ASCII sample rather than a common ASCII word,
and the generated prefix puts multibyte text or stateful escapes across read
boundaries. The existing ASCII and hyphenated UTF-16 auto formats retain their
original behavior. For example:

```sh
python3 tools/stream_memory.py --zgrep zig-out/bin/zgrep \
  --rg /home/passchaos/Work/ripgrep/target/release/rg --size-mib 256 \
  --encoding iso-8859-2 --encoding windows-1252 --encoding gb18030 \
  --encoding big5 --encoding euc-kr --encoding iso-2022-jp \
  --max-rss-mib 64 --output encoding-memory.json
```

Reference-only 1 MiB self-checks cover all 43 generated formats, including the
three original auto formats and `latin1`, plus explicit label overrides.
These checks validate generated counts, byte output and exit-before-EOF behavior.
The final zgrep build passed 205 all-format 1 MiB cases and 60 representative
256 MiB cases, with 64 MiB RSS limits and EOF-before-exit checks; all report
hashes match the final differential binary. Optional
address-space limits now run a one-record probe for each chosen encoding.

Useful library gates should verify the same properties below the CLI:

- Inject a reader that counts refills and fails on an extra refill after the
  first chunk contains a match and all requested after-context. Quiet and
  max-count searches must finish without reading further or waiting for EOF.
- Scan many MiB of short records with a fixed allocator budget of about 1 MiB.
  Count/stats-only searches and small context windows should retain the current
  record and necessary context, rather than all input.
- Feed the same BOM and UTF-16 samples in 1-, 2-, 3- and 65536-byte chunks and
  compare events, stats and decoded UTF-8 offsets with `searchSlice`, including
  split surrogate pairs, malformed units, odd tails and split UTF-8 scalars.
- Check records longer than 64 KiB followed by many short records. Memory may
  scale with the longest live record and required context; this does not imply
  a constant bound for a single arbitrarily long record.
- Keep any `-U` fallback explicit. A multiline path that buffers all input does
  not establish the bounded behavior of ordinary line-based streaming.

## Performance measurement

Run a release build. Keep the host quiet and pin both tools to an allowed CPU
when comparing changes:

```sh
python3 tools/benchmark.py --zgrep zig-out/bin/zgrep --rg rg \
  --build-label 'zig 0.16.0 ReleaseFast native' \
  --samples 7 --size-mib 32 --cpu 4 --output benchmark.json
```

Choose an available CPU; `--cpu` is optional and the tool checks the process's
allowed CPU set. The default suite generates a 32 MiB ASCII file and 512 small
files of 8 KiB each. It measures rare, dense, and absent fixed-string searches,
a basic dense regex, and directory traversal across many small files. Corpus
sizes and hashes appear in the report. `--size-mib`, `--small-files`, and
`--small-file-bytes` can increase the working set. `--scenario ascii-rare` selects
a workload by name.

Every invocation uses `--count-matches` and must produce the same stdout and
exit status as ripgrep before its timing is accepted. Setup includes a
verification pair and the configured warmups. At least five timed samples per
tool are required; order alternates for each sample. Timing includes process
startup and captured output. The page cache remains warm, so this measures
search and startup rather than cold disk throughput.

Reports contain raw samples, medians, throughput, match totals, corpus bytes,
the alternating order, host load at start and end, CPU affinity, UTC timestamps,
and executable SHA-256 hashes at start and end. `--build-label` records a
caller-supplied build description; it does not infer compiler settings from the
binary. Hash verification checks that the executable bytes at the two run
boundaries agree. `zgrep_over_rg` is zgrep's
median divided by ripgrep's median: values below `1` mean zgrep was faster in
that run. `speedup_rg_over_zgrep` is the reciprocal. Results apply to the listed
corpus, build, host and execution conditions. No performance claim should be
made until a saved report has completed successfully.
