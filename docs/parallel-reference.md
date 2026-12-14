# Parallel search reference and validation

This audit uses ripgrep 16.0.0 at revision
`3e85c6c148fdce38a99ceeb9d2780dc7b03b4a4f` from `~/Work/ripgrep`.
The tools in this document compare the CLI behavior and retain negative results.
Actual runs and their source/binary fingerprints are linked in
[the validation record](evidence/parallel-validation.md).

## Thread selection and ordering

`--threads 0` / `-j0` is the default heuristic, not zero workers. The CLI parser
stores it as no explicit count. `RIPGREP_THREADS` is then consulted: a positive
value supplies the count, zero falls back to the heuristic, and invalid input
is an error. A positive CLI count takes precedence over the environment.
The heuristic is `min(available_parallelism(), 12)`, falling back to one if the
platform query fails. Affinity and the execution environment can affect the
available parallelism.

An active sort mode such as `--sort=path` forces one thread; a single explicit
file or stdin alone also forces one thread. Mixed stdin/directory roots retain
the requested parallel output/statistics behavior. `--sort=none` clears sorting and allows
parallel execution. Environment parsing occurs before the forced-serial choice,
so invalid `RIPGREP_THREADS` still errors with `-j0 --sort=path`, whereas a
positive CLI count bypasses that environment lookup.

Path sorting means sorted entries during directory traversal, not sorting all
output lines or sorting complete paths as byte strings. Explicit roots retain
argument order. Unsorted parallel searches may emit complete file results in
any completion order.

Sources: `crates/core/flags/defs.rs:7114`, `hiargs.rs:172`, `:934`, `:1367`;
dispatch in `crates/core/main.rs:87`.

## Output blocks, separators and cancellation

Each parallel worker owns a cloned search worker and an independent output
buffer. It clears the buffer, searches one file, accumulates that file's stats,
then asks `BufferWriter` to print the complete buffer. `BufferWriter.print`
locks stdout across the separator and entire buffer write, so other file
buffers cannot interleave. Empty buffers return without acquiring the print
lock or changing the "already printed" flag. JSON begin/match/context/end
records therefore stay together within their file. Aggregate statistics are
written after all workers finish.

For standard context output, the same context separator is also used between
nonempty file buffers. In serial mode the Standard printer inserts it before
the next file and includes it in that file's `bytes_printed`. In parallel mode
BufferWriter owns the separator; it is outside per-file statistics. BufferWriter
also inserts a separator before the final nonempty human-statistics buffer.
It does not add such separators for JSON or summary/count modes.
BufferWriter always appends LF to the external separator, including CRLF and
NUL search records; serial and internal context separators use the configured
search terminator.

A three-file `-C1 --stats` experiment printed 117 bytes of file content. Serial
stats reported 123 bytes including two `--\n` separators. Parallel stats reported
117, while stdout contained three external separators, including one before the
stats footer. These differences are part of the reference contract and are not
normalized away across thread requests.

Quiet cancellation is enabled only when quiet is requested and statistics are
absent. A matching worker sets a shared atomic match flag; workers seeing it
request traversal cancellation after their current search/output step. Work
already in flight may finish. JSON implies statistics, so JSON quiet searches
do not use this global early cancellation; they emit a final summary with full
statistics. Quiet with human stats likewise finishes its required statistics.
Broken stdout pipes request graceful termination without a diagnostic.
Serial search preserves the matched state of completed files, so a write error
during its first large file may leave exit 1; parallel search has established
the matching result before printing its completed buffer and normally keeps exit 0.
The final statistics write is a separate stage whose errors do not change the
search exit status; a footer-only broken pipe with no matches therefore keeps
exit 1. Tests close stdout after one received byte or before the child writes,
checking exit status and diagnostic suppression rather than complete output.

Final status is 0 if a match exists and either quiet is active or no error was
recorded; otherwise it is 2 for a recorded error, or 1 for no match. Thus quiet
success can override a missing-path error, while ordinary matching output with
an error exits 2. JSON quiet's official match state still follows the binary
summary rules; an earlier match followed by Quit-mode binary data can yield 1.

Sources: `crates/core/main.rs:94`, `:165`, `:196`, `:222`, `:231`;
`crates/core/flags/hiargs.rs:197`, `:350`, `:658`; termcolor's
`BufferWriter.print` at `src/lib.rs:1140`.

## Parallel differential tool

```sh
python3 tools/parallel_differential.py --zgrep zig-out/bin/zgrep \
  --rg /home/passchaos/Work/ripgrep/target/release/rg \
  --output parallel-differential.json
```

The default matrix has 66 semantic cases, four thread requests (`1,2,4,0`), two
sort modes (`path,none`) and two repetitions: 1056 comparisons. `--threads`,
`--repetitions`, `--case` and `--timeout` can select a smaller diagnostic run.
Fixtures include early-closed stdout pipes, two roots, large outputs, multiple context groups, only-matching
ordinary/inverted contexts and empty-output files, replacement
continuations, counts/file lists/quiet, full JSON and human stats, missing paths,
stdin, UTF-16, binary data, and thread-environment precedence. Plain, JSON and
full replacement fixtures each exceed 256 KiB of output per large file, with
small files mixed into JSON/replacement searches to exercise transitions from
buffering to streaming under contention.
Quiet JSON inversion and unterminated dollar-anchor fixtures retain their full
statistics. Normal JSON can report zero raw submatches, while quiet summary
statistics count at least one per selected block; those counters are compared
without any normalization.

Sorted plain output must match byte for byte, apart from the human elapsed-time
numbers. Unsorted output is parsed into complete labelled file blocks. A file
cannot reappear after another file starts; replacement continuation bytes and
within-file context separators remain in their block and retain order. External
file separators are counted separately. Count/file-list blocks and their
terminators are validated. The tool does not sort individual output lines.

JSON reuses the full schema, original submatch-byte checks and independent
`bytes_printed` validation from `differential.py`. Only duration objects are
removed. Unsorted comparisons may permute whole begin-through-end file groups;
every record/submatch within a group, path byte object, counter and final summary
remains exact. Sorted comparisons retain the original group order. Object keys
are compared semantically, as in the existing JSON gate.

All subprocesses use isolated HOME/XDG/Git config. The baseline removes
`RIPGREP_THREADS` and `RIPGREP_CONFIG_PATH`; dedicated cases override the thread
environment. Reports retain raw failed stdout/stderr, full validated blocks or
JSON groups, versions, unchanged executable hashes at both boundaries and UTC
timestamps. A changed binary invalidates the run. Self-checks against two
ripgrep invocations validate the parser; they do not prove zgrep parity.
Successful records retain block/group lengths and hashes rather than copying
large payloads into the report. Failed records preserve full bodies. File-list
`-0` uses NUL terminators explicitly; the current plain cases use LF record and
colon/hyphen filename prefixes, while raw NUL within binary-as-text content is
preserved in its LF-delimited block.
The final expanded matrix passed all 1056 reference-versus-reference comparisons
in [the saved self-check](evidence/parallel-reference-selfcheck.json).
Mutation checks accept whole-file permutations and reject within-file reorder,
reappearing/interleaved file blocks, missing separators, malformed terminators,
duplicate count records and lost replacement continuations. Large successful
reports retain hashes; full failure payloads remain available for diagnosis.

## Parallel benchmark tool

```sh
python3 tools/parallel_benchmark.py --zgrep zig-out/bin/zgrep \
  --rg /home/passchaos/Work/ripgrep/target/release/rg \
  --threads 1,2,4,0 --cpus 4,5,6,7 --samples 7 --warmups 1 \
  --build-label 'zig 0.16.0 ReleaseFast native' \
  --output parallel-benchmark.json
```

Every child is pinned to the requested allowed CPU set. With `-j0`, this affinity
affects the reference heuristic; explicit thread requests are retained.
The tool requires at least five timed samples. It alternates rg-jN and zgrep-jN
and rotates a nearby zgrep-j1 self-baseline through six balanced orders. For
N=1 the same zgrep samples serve as the baseline, avoiding duplicate work.

Workloads cover 1024 small files, sixteen 4 MiB files, dense regular expressions,
eight 4 MiB UTF-16 files, and three large files mixed with many small ones. The
default generated corpus is 124 MiB. File counts and sizes are configurable,
and `--scenario` selects workloads. The generator uses bounded blocks and
records corpus manifests and independent expected counts.

Every verification, warmup and timed call uses `--sort=none --count-matches`
and checks canonical per-file counts and exit status against those generated
expectations. Only whole count-record order may vary. Reports retain every raw
sample, median, throughput, comparison to rg-jN and to zgrep-j1, CPU affinity,
host load, build label, UTC timestamps and binary hashes. Slower results remain
listed as negative findings. Timing includes startup, affinity setup and output
capture with a warm page cache. No performance claim is made before a successful
saved run on the intended build and host.
The benchmark implementation passed syntax, command help, generator/count
models, affinity/version mocks, balanced-order mocks and partial-failure/hash-
change checks. Actual zgrep comparisons and timed samples are saved in
[parallel-differential.json](evidence/parallel-differential.json) and
[parallel-benchmark.json](evidence/parallel-benchmark.json), with earlier
negative results retained separately.
