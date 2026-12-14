# Dynamic directory discovery reference and validation

This gate uses ripgrep 16.0.0, revision
`3e85c6c148fdce38a99ceeb9d2780dc7b03b4a4f`, from `~/Work/ripgrep`.
It checks the observable CLI contract when file discovery becomes concurrent
with search. It does not measure performance or establish the implementation's
queue bounds, cancellation cleanup, or overlap between discovery and search.
Those properties require the library gates below.

The existing [parallel reference](parallel-reference.md) defines thread
selection, complete file output blocks, separators, JSON statistics and final
exit status. Dynamic discovery must retain those contracts. `--sort=path`
forces the serial path, sorts entries at each directory level and retains
explicit root argument order. `--sort=none` permits parallel completion order.
Stdin alone and a single explicit file retain their serial dispatch rules. Mixed
stdin/directory roots may search other files concurrently while stdin callbacks
are exclusive, and use the output/statistics mode selected by the requested
thread count. A quiet
match without statistics can cancel discovery and search; quiet JSON and quiet
human statistics must finish their required counts.

## Reuse and corpus

[`dynamic_differential.py`](../tools/dynamic_differential.py) imports
`differential.filter_cases` instead of copying its filtering fixtures. It keeps
107 directory/search cases and excludes the five `--type-list` cases, which
remain in the original gate. These cases cover ancestor discovery from different
working directories, nested Git barriers, non-repository `--require-git`
behavior, Git worktrees and `commondir`, HOME/XDG/system/environment/includes
configuration, `.git/info/exclude`, `.gitignore`, `.ignore`, `.rgignore`, explicit
ignore files and their priority, invalid rule lines, hidden paths, positive and
negative globs, type selections, custom types, and explicit file filter bypass.
Invalid filter selections remain in the dynamic matrix because initialization
must reject them without starting traversal.

The additional corpus has these directory scenarios:

| Corpus | Purpose |
| --- | --- |
| `forest` | Twelve branches, four rings per branch, three leaf directories per ring and six files per leaf; intermediate files and a twelve-level chain prevent discovery from behaving like a flat list. Three large matching files each produce more than 256 KiB of plain output while sharing roots with small files. Empty selections, distinct line markers and repeated matches distinguish matched lines from match counts. |
| `scoped` | Sixteen siblings have contradictory `.ignore` rules for the same filenames, with nested `.rgignore` reversals. Shared Git, dot-ignore and rg-ignore rules exercise source priority while sibling jobs run concurrently. |
| `forest/order` | A `lib` directory beside `lib.py` and `lib0.txt` distinguishes per-directory sorted traversal from global full-path sorting. Reversed roots and explicit files exercise argument order. |
| `links` | File and directory aliases, a dangling link, an ancestor loop and a self-loop exercise follow/no-follow behavior, distinct lexical aliases and continued search after errors. |
| Missing and empty roots | Missing roots before/after a valid large directory must retain every expected count and exit 2. Empty roots cannot suppress later matching roots. Quiet success retains the reference error/match priority. |
| Stdin with directories | Both root orders, JSON, context/statistics and quiet exercise exclusive stdin ownership and the serial dispatch fallback. |

The large-file output is also checked through replacement continuations, JSON,
context and statistics. `--files`, `-l`, `--files-without-match`, NUL-terminated
lists, `-c` and `--count-matches` cover discovery without ordinary line printing.
`RIPGREP_THREADS` valid/invalid cases exercise automatic thread selection and
explicit CLI precedence. No unreadable-file claim is made from `chmod` fixtures:
such tests are unreliable for privileged users. Missing roots and dangling links
provide deterministic error-continuation cases here; injected directory/read
errors belong in the library tests.

The forest and scoped count cases have independent per-file models generated
from fixture bytes and explicit scoped selections. Both executables must match
the model, including every path and its exact value. This catches missing or
duplicate discovered files even in a reference-versus-reference run. The model
distinguishes the forest's line count from its occurrence count and verifies
that errors at other roots do not truncate completed work.

## Comparison rules and reports

The tool reuses `parallel_differential.normalize`, `canonical_counts` and
`validation_description`, plus the existing environment, subprocess, executable
fingerprint and report helpers from `differential.py`. It adds only directory
path identification, the generated count oracle and fixture-specific exit/error
checks. Lexical paths are enumerated with per-branch ancestor checks to recognize
finite symlink aliases without looping; that inventory identifies printed file
owners and does not choose the expected search results.

Sorted plain stdout is exact after removal of elapsed human-statistics values.
Unsorted stdout can permute complete file blocks; lines and replacement
continuations within each block keep their original bytes and order. A file
cannot reappear after another block begins. File lists retain terminators and
reject duplicate entries; count records use the established count parser and
retain every value. Context separators are validated and counted separately,
including the extra parallel separator before a human statistics footer.

JSON reuses the complete schema, submatch byte checks and independent serialized
`bytes_printed` validation from the original tool. Only duration objects are
removed. Unsorted comparisons permute whole begin-through-end groups; every
record inside a group and every final summary counter remain exact. Sorted JSON
retains file group order. Serial and parallel context statistics are compared
against the reference at the same thread and sort request, because their
separator accounting legitimately differs.

All six human counters and the full JSON statistics remain in successful
reports. Count maps and the independent expected maps are retained in full on
success and failure. Large successful file/JSON blocks retain sizes and hashes;
failures retain complete blocks, raw stdout bytes and stderr. Exit status and
timeouts are exact. Stderr wording and ordering can differ between executables,
so it is diagnostic evidence; designated error cases also require a nonempty
diagnostic. Quiet success does not require one, since cancellation may precede
discovery of the bad root.

Reports record UTC boundaries, source-tool hashes, executable versions and
executable hashes before and after the run. A changed executable invalidates
the report. HOME, XDG and Git configuration are isolated; the baseline removes
`RIPGREP_THREADS` and `RIPGREP_CONFIG_PATH`, with explicit per-case overrides.
The report records no duration samples, throughput or speedup. Subprocess
timeouts limit hangs, and durations printed by searched executables are removed
only for semantic comparison.

## Running the gate

The default matrix is 157 semantic cases, four thread requests (`1,2,4,0`), two
sort modes (`path,none`) and two repetitions: 2512 comparisons. The corpus
metadata reports the actual file, directory, byte and oracle counts rather than
assuming that every fixture file is eligible for search.

```sh
python3 tools/dynamic_differential.py \
  --zgrep=zig-out/bin/zgrep \
  --rg=/home/passchaos/Work/ripgrep/target/release/rg \
  --output=/tmp/zgrep-dynamic-differential.json
```

The reference parser and corpus can be checked independently before the dynamic
CLI implementation is ready:

```sh
python3 tools/dynamic_differential.py \
  --zgrep=/home/passchaos/Work/ripgrep/target/release/rg \
  --rg=/home/passchaos/Work/ripgrep/target/release/rg \
  --output=/tmp/zgrep-dynamic-reference-selfcheck.json
```

`--threads`, `--sorts`, `--repetitions` and repeatable `--case` substrings select
a narrower diagnostic run. For example, `--case=scoped --threads=2,4
--sorts=none --repetitions=1` focuses on inherited rule state. A reference
self-check is explicitly marked `reference_selfcheck: true`; it validates the
tool, fixtures and count models and does not prove zgrep parity or dynamic
execution. Existing zgrep results must not be presented as evidence that the
new discovery pipeline ran. Run the full CLI gate on the binary containing the
dynamic dispatch, and link that report with the corresponding library evidence.

On 2026-12-15, the reference self-check with `--repetitions=1` passed all 1256
comparisons across the full case/thread/sort matrix, with unchanged executable
hashes. The complete raw report is retained without loss in
[`dynamic-reference-selfcheck.json.gz`](evidence/dynamic-reference-selfcheck.json.gz).
Focused mutation checks also accepted whole-file permutations and rejected
within-file reorder, interleaving, lost replacement continuations, missing or
duplicate counts, changed counts, malformed terminators, wrong exit status and
absent required error diagnostics. These results validate the corpus and tool;
the dynamic zgrep implementation and library invariants still need their own
evidence.

## Required library gates for dynamic execution

The owning dynamic traversal/search API should expose or allow test-only
observation of queue occupancy, outstanding jobs, active search workers and
resource cleanup. Names and exact interface shape belong to the implementation;
these are required invariants, not a proposed public API.

| Gate | Required evidence |
| --- | --- |
| Discovery overlaps search | A controlled visitor blocks before finishing discovery while a search callback completes a previously discovered file. Synchronization barriers establish causality; wall-clock speed or CLI output alone is insufficient. |
| Bounded directory and file work | Fill queues with many layered directories and mixed large files; record high-water marks against configured capacities. Include producer/consumer saturation and a single-worker run. Prevent deadlock when a directory worker discovers more children than available slots. Record bounds for queued paths and live per-job ignore/ancestor state as well as output storage. |
| Work is neither lost nor duplicated | Count every accepted lexical path and every completed/skipped/failed search. Compare the selected set and aggregate counters with serial `walk.collect` plus serial search. Run with one, two and four workers and automatic selection; use paths with nonmatching files and oversized outputs. |
| Scope isolation and Git barriers | Force sibling jobs with contradictory rules to overlap. Retain parent `.gitignore`/`.ignore`/`.rgignore`, global/explicit sources and Git boundary state until each descendant finishes. Verify nested repository barriers, custom ignore filenames and inherited source priority against the existing walker tests. |
| Symlink ancestor ownership | Inject concurrent traversal of distinct aliases to one target. Permit both lexical aliases; detect self/ancestor cycles using each job's ancestry rather than a global visited set. Release ancestor state on success, skipped entries, errors and cancellation. |
| Errors continue, initialization errors stop | Inject stat/open/read/ignore-load errors and a vanished entry. Valid sibling roots finish with exact counters; fatal issues and nonfatal rule warnings retain their path/line/severity. Reject invalid globs/types/options before launching work. |
| Quiet and external cancellation | Cancel while producers wait for capacity, consumers wait for work and callbacks are active. Wake every wait, join all started tasks and release queued paths and scoped state. Quiet without stats can stop; quiet JSON/human stats complete counts. A parent cancellation propagates without altering unrelated parent tokens. |
| Graceful stdout closure | Close stdout while discovery and a large streaming file are active. Ensure cancellation reaches both stages, no diagnostic appears for the broken pipe, and all locks/tasks/resources finish. Retain the existing serial/parallel exit-status distinctions. |
| Worker initialization and launch failure | Inject allocation failures at each owning allocation and a concurrent-task launch failure after some workers start. The documented fallback completes accepted work or returns the documented error after joining workers; use the testing allocator to prove cleanup. |
| Aggregate lifetime and memory | Join workers before deinitializing matcher/workspace/allocator wrappers, queues, shared rule contexts and cancellation tokens. Verify counters are accumulated exactly once, diagnostics stay owned until report destruction, and workspace state resets between files. Run affected tests in Debug and the intended release mode, serializing heavy builds with other workers. |
| Dispatch fallbacks | Exercise sorted roots, stdin, a single explicit file and automatic thread environment handling through the CLI dispatcher. Assert which implementation ran through a test hook or library call, while the differential gate checks its observable behavior. |

Reuse the affected `walk`, ignore/Git, parallel cancellation/workspace and
printer tests for these checks. Extend the owning dynamic module with narrowly
scoped tests and deterministic injection points; no new directory, regex or
comparison engine is needed. The CLI differential gate and these library
invariants together form the acceptance gate for dynamic discovery. Performance
validation is a separate subsequent task.
