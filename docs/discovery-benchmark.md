# Directory discovery benchmark

[`discovery_benchmark.py`](../tools/discovery_benchmark.py) compares ripgrep,
the current zgrep, and a required zgrep binary from before dynamic discovery.
Every thread request (`1,2,4,0`) samples all three groups, including `-j1`.
The default baseline is `/tmp/zgrep-before-discovery`, preserved from revision
`30b118b`. Its binary hash and caller-supplied build label record that provenance;
the tool does not infer an old source tree from the current checkout.

The tool reuses CPU-affinity validation, isolated configuration, the timed
subprocess runner, per-file count parsing/verification, fixture writing, summary
statistics and six balanced execution permutations from
`parallel_benchmark.py` and its existing helpers. It adds the third executable,
directory-shaped workloads, independent real-corpus oracles, full raw/count
records and source/corpus integrity checks. Correctness-only execution uses a
small separate subprocess wrapper with the same affinity checks and no timer.

## Identical work and independent oracle

All commands use these common search flags:

```text
--color=never --no-heading -H --sort=none --no-ignore --hidden
-a -E none --count-matches -F
```

Each scenario also supplies a suffix glob, one literal pattern, and one
directory root. This makes binary handling, encoding, hidden entries, ignore
rules and selected files identical across rg, current zgrep and the baseline.
Stdin is not part of these directory benchmarks. Every child is pinned to the
same allowed CPU set, default `4,5,6,7`; the tool checks affinity in the child.
The isolated environment removes `RIPGREP_THREADS` and ripgrep configuration and
redirects HOME, XDG and Git configuration. `-j0` therefore uses the executable's
automatic heuristic under that four-CPU affinity.

Python uses `os.walk(..., followlinks=False)` to discover the oracle files,
removes symlink directories and files, includes hidden entries, and selects
the exact case-sensitive suffix. It reads raw bytes, splits on LF and sums
`bytes.count` for the fixed pattern in each line. The literal patterns contain
no newline. CR and NUL remain ordinary bytes; no BOM sniffing or decoding is
performed. Expected counts are never obtained by running rg.

The report retains a count for every selected file, including zero-match files.
The exact expected CLI map contains its nonzero entries, since ordinary
`--count-matches` omits files with zero matches. Every verification, warmup and
timed invocation must match that complete emitted map and its expected status:
0 when the map is nonempty, otherwise 1. The parser rejects duplicate paths and
malformed count records. Only complete count-record order may change; missing,
additional or changed values fail the run. Failed calls remain in the partial
report and prevent a valid performance conclusion.

## Workloads

| Scenario | Default corpus and query |
| --- | --- |
| `hierarchy-small` | 1024 files of exactly 4 KiB under sixteen branches, four rings and four leaf levels; `*.txt`, fixed `needle`. Every seventeenth file has no match. |
| `deep-chain` | 768 files of exactly 4 KiB distributed along four chains up to 24 directories deep; `*.txt`, fixed `needle`. |
| `uneven-hierarchy` | 1021 short files of 4 KiB plus files of 1, 2 and 4 MiB under layered branches; `*.txt`, fixed `needle`. |
| `ripgrep-crates` | Read-only `~/Work/ripgrep/crates`, selected with `*.rs`, fixed `pub fn`. |
| `regexz-src` | Read-only `~/project-z/regexz/src`, selected with `*.zig`, fixed `pub fn`. |

`--generated-files` selects 512 through 1500 total files for the first and third
generated scenarios. The deep-chain scenario uses 75% of that count, with a
minimum of 512. Generated files are created in a temporary tree and removed
after execution. Real source trees are only read. Their actual eligible file
counts, bytes, zero-match files, all count values and content manifests are
recorded rather than assumed.

`--rg-source` defaults to `/home/passchaos/Work/ripgrep` and selects both the
reference source manifest and its `crates` corpus. `--regexz-source` defaults to
`/home/passchaos/project-z/regexz` and selects its source manifest and `src`
corpus. `--zgrep-source` defaults to the repository containing the tool; its
siblings `icuz` and `fsz` are included as dependency sources. These options identify
source roots, not executable paths. `--rg`, `--zgrep` and `--before` independently
select the binaries. Missing `--before` is a hard error; the tool never drops
the baseline group or substitutes the current binary.

## Sampling and retained evidence

The default is seven timed samples per group; fewer than five are rejected.
Before sampling, all three groups pass an untimed correctness check and one
untimed warmup by default. For every sample, the tool rotates/reverses the
same six three-group permutations used by the existing parallel benchmark.
Each cycle of six uses every permutation once, and offsets vary across
scenario/thread comparisons. Seven samples include one repeated permutation;
the report retains every order so this imbalance remains visible.

Timing is process wall time, including startup, child affinity setup, directory
discovery, search and output capture. Oracle generation, source hashing,
version calls, verification, warmups and ending integrity checks are outside
the timed samples. Reading the oracle and warming each group creates a warm
page cache. The tool does not evict caches or isolate pure library search cost.

Every call retains raw stdout/stderr as base64, complete parsed count values,
exit status, timeout status, issues, output/count hashes, iteration and host
load before invocation. Timed calls also retain their raw duration. Successful
comparisons include all group summaries and current-zgrep ratios against both
rg and before. Slower results are retained in `negative_findings`, including
when discovery regresses the preserved zgrep baseline.

Reports also retain UTC boundaries, host/platform/CPU affinity, start/end load,
caller-supplied build labels, every executable version and start/end SHA256.
Source manifests list relative source filenames as base64, byte sizes and
SHA256 for zgrep/regexz/icuz Zig sources and build manifests, rg Rust sources
and Cargo manifests/lockfiles, and the reused Python tools. Paths are ordered
lexically; the aggregate hash covers path bytes, a NUL and each binary file
hash. These are the declared source inputs, with build/cache/Git trees and
symlinks excluded. External compiler/toolchain and dependency details belong
in the supplied build labels; the manifest is not a proof that a given binary
was compiled from that checkout.

All selected corpus files are hashed again after the search calls. Source lists
and hashes are also compared at both boundaries, so additions, removals or
content changes invalidate the report. A changed binary invalidates the run.
Freeze the binaries and owning sources before a performance run, and preserve
the baseline binary separately. The current zgrep build label is mandatory for
timed execution.

## Running after the release build is frozen

```sh
python3 tools/discovery_benchmark.py \
  --zgrep=zig-out/bin/zgrep \
  --rg=/home/passchaos/Work/ripgrep/target/release/rg \
  --before=/tmp/zgrep-before-discovery \
  --rg-source=/home/passchaos/Work/ripgrep \
  --cpus=4,5,6,7 --threads=1,2,4,0 --samples=7 --warmups=1 \
  --build-label='zig 0.16.0 ReleaseFast native; frozen discovery revision' \
  --before-build-label='zig 0.16.0 ReleaseFast native; preserved 30b118b' \
  --rg-build-label='ripgrep 16.0.0 release; record rustc and target flags' \
  --output=/tmp/zgrep-discovery-benchmark.json
```

Replace the example labels with the actual compiler, optimization, target and
revision descriptions. Repeatable `--scenario` substrings narrow the corpus;
for example, `--scenario=hierarchy` selects the two layered workloads and
`--scenario=ripgrep-crates` selects that real tree alone. `--threads`,
`--samples`, `--warmups` and `--timeout` can narrow a diagnostic run while
retaining every selected group.

Correctness-only validation performs no performance clock reads, warmups or samples:

```sh
python3 tools/discovery_benchmark.py \
  --verify-only \
  --zgrep=/home/passchaos/Work/ripgrep/target/release/rg \
  --rg=/home/passchaos/Work/ripgrep/target/release/rg \
  --before=/home/passchaos/Work/ripgrep/target/release/rg \
  --output=/tmp/zgrep-discovery-reference-selfcheck.json
```

This explicitly passes rg for each group and is marked
`reference_selfcheck: true`. It validates the oracle, flags, count parser and
execution/report plumbing. It does not prove current zgrep parity, dynamic
execution or performance. A verification-only report has zero timed samples,
no duration records and no speedup fields. The full default matrix has twenty
scenario/thread comparisons; a real timed run produces 420 raw timed calls,
plus its verification and warmup calls. No performance result is established
by preparing this tool or running its untimed self-checks.

On 2026-12-15, the untimed reference self-check passed all twenty comparisons
and sixty search invocations, with unchanged binary, source and corpus
manifests. The local report is
`/tmp/zgrep-discovery-reference-selfcheck.json`. That snapshot selected 91 Rust
files from ripgrep crates and 102 Zig files from regexz; later runs record their
actual current counts. Oracle checks also covered hidden files, raw malformed
bytes, CRLF, NUL, BOM/UTF-16 bytes, zero matches, suffix case and symlink
exclusion. Mock sampling verified seven samples for all three groups at `-j1`,
six rotating permutations, exact affinity, complete raw/count records and both
negative comparisons. Missing-baseline and malformed/count/exit failures were
checked without running a timed benchmark.
