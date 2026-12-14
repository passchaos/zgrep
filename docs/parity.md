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

The table describes behavior exercised by the differential suite. Implementation
and validation are still in progress; inclusion here is not a claim that every
case currently passes.

| Area | Options and behavior |
| --- | --- |
| Patterns | Positional `PATTERN`, repeated `-e PATTERN`, `-f FILE` with one pattern per line, basic regular expressions, `-F` fixed strings |
| Matching | `-i`, `-s`, `-S`, `-w`, `-x`, `-v` |
| Output | Matching lines, `-n`, `-b`, `--column`, `-o`, `-c`, `--count-matches`, `-q`, `-l`, `--files-without-match` |
| File names | Multiple paths, `--no-filename`, `--with-filename` / `-H` |
| Context and limits | `-A N`, `-B N`, `-C N`, `-m N`; overlapping context is emitted once, disjoint groups use `--` |
| Traversal | Directory recursion, `.gitignore` / `.ignore`, `-g GLOB`, `--hidden`, `--no-ignore`, `--files`, `-L` / `--follow`, explicit symlink paths |
| Record handling | LF, CRLF, missing final newline, UTF-8 byte offsets, `-a`, `--crlf`, `--null-data`, `-U`, `--multiline-dotall` |
| Encoding | UTF-8 BOM, UTF-16 LE/BE BOM, supplementary scalars, malformed UTF-16 surrogate units and odd tails |
| Deterministic controls | `--color=never`, `--no-heading`, `--threads=1`, `--sort=path` |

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

More general ignore/glob syntax remains incomplete; see [ignore.md](ignore.md)
for module boundaries and pending syntax. The differential suite tests binary
input under `-a` and automatic BOM decoding, but does not establish parity for
default binary diagnostics or arbitrary encoding selection. It also does not
yet cover symlink cycles, inaccessible paths, every output-mode precedence
combination, or platform-specific filesystem behavior.

## Differential validation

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
