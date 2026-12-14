# Stdout identity benchmark

`tools/stdout_identity_benchmark.py` compares RG16 and the new zgrep binary while
stdout is a regular append-opened file inside the search tree. Every invocation
must exclude that file, its hard links and its followed symlink alias, and must
return the complete independently generated ordinary-input count oracle.

The frozen release binary passed all twelve timed scenario/thread combinations,
with complete count and integrity checks and measured RG/new median speedups
of 1.29–2.28. The raw samples, limits and ordinary-pipe comparison are retained
in the [acceptance record](evidence/stdout-identity-validation.md).
Syntax, generator/oracle and report-flow mocks validate the harness. The default
untimed RG16 self-check passed **24/24** calls across the three scenarios and
four thread requests. Binary, all six Python tools, zgrep and fsz fingerprints
were unchanged; every prefix, identity and ordinary-input check passed. Its
local report is `/tmp/zgrep-stdout-identity-benchmark-selfcheck.json`, with
`timings_collected` and `performance_claim_available` both false. This confirms
disk redirection and verification, while candidate timing acceptance remains
pending.

## Running against the frozen binaries

```sh
python3 -B tools/stdout_identity_benchmark.py \
  --zgrep zig-out/bin/zgrep \
  --rg /home/passchaos/Work/ripgrep/target/release/rg \
  --cpus 4,5,6,7 --threads 1,2,4,0 --samples 7 --warmups 1 \
  --build-label 'frozen Zig 0.16 ReleaseFast native' \
  --output /tmp/zgrep-stdout-identity-benchmark.json \
  > /tmp/zgrep-stdout-identity-benchmark.log
```

The default reference is the RG16 path shown above. The tool requires ripgrep
16.x and verifies the available CPU set before starting. The default matrix has
three scenarios, four thread requests and exactly two groups, `rg` and `zgrep`.
Each comparison has seven timed samples per group, one untimed verification
and one untimed warmup per group. Fewer than five timed samples are rejected.
`j0` uses each program's normal heuristic under the same four-CPU affinity with
`RIPGREP_THREADS` removed.

The groups alternate order for every timed iteration. An offset rotates which
program goes first across scenarios and thread requests. There is no third
baseline group. All raw sample durations and outputs remain in the report,
along with medians, throughput and any slower zgrep results. Ratios use
`zgrep_over_rg` (lower is faster) and `speedup_rg_over_zgrep` (higher is faster).

The old zgrep binary lacks stdout identity filtering and searches additional
stdout target/alias inputs. That changes both file discovery and search work,
so it cannot serve as a comparable baseline for this benchmark. Its extra
count records are correctness failures. Adding that binary and ignoring those
errors would invalidate the comparison; this tool supports only RG16 and the
new candidate, and aborts on any count or fixture failure.

## Generated scenarios and oracle

| Scenario | Ordinary inputs | Structure | Stdout aliases |
| --- | --- | --- | --- |
| `flat-small` | 512 files × 8 KiB | One directory | One hard link and one symlink |
| `layered-deep-small` | 512 files × 8 KiB | Eight layers, eight branches, five further directory components | One hard link and one symlink |
| `many-aliases` | 512 files × 8 KiB | Flat inputs plus alias directory | 128 hard links and one symlink |

Each default scenario searches 4 MiB of ordinary ASCII input. Generation reuses
the exact-size bounded writer and ASCII records from `parallel_benchmark.py`.
Files whose index is divisible by 17 contain no matches, so the oracle includes
zero values. Other files mix matching and ordinary lines. Counts are derived
after generation by reading each completed file, splitting on LF and applying
`bytes.count(b"needle")` to every record, including an unterminated tail. A
second whole-file byte count must agree. The oracle does not use either search
program or assume the generator's intended match count.

The common search options are:

```text
--no-config --color=never --no-heading -H --sort=none
-a -E none -F --count-matches --no-ignore --hidden -g '*.txt' -L
```

The query is `needle` and the only root is `tree`. `-L` ensures the stdout
symlink is actually considered for traversal; all target and alias paths match
the `.txt` glob. The default count printer omits zero-valued records. Validation
therefore checks the entire positive-count record map, rejects duplicates and
unexpected paths, requires zero-count files to have no record, then reconstructs
the full map with zeros and checks it against every generated input. Exit status
is 0 if the oracle contains a positive count, otherwise 1. This remains correct
for tiny diagnostic fixtures containing only zero-count files.

`--scenario` and its `--case` alias select scenario-name substrings; either can
be repeated. `--files`, `--file-bytes` and `--hardlinks` reduce diagnostic
fixtures or vary the many-aliases workload. `--threads`, `--cpus`, `--samples`,
`--warmups` and `--timeout` control the matrix. Every change is recorded and
limits the resulting claim to that exact workload.

## Stdout lifecycle, timing and bounds

Each scenario has a fresh generated tree. Before every program invocation,
the harness resets stdout to the original matching prefix by truncating and
writing the same inode. It checks that all hard links and the symlink still
resolve to that identity. Ordinary inputs are read and hashed before and after
each invocation; they must remain unchanged. Thus both programs receive the
same inputs and prefix despite sharing the scenario tree between samples.

The child gets a real stdout descriptor opened in append mode. After the child
is reaped, only bytes beyond the known original prefix enter count validation.
The prefix must remain byte-for-byte intact, and stdout's device/inode must
remain equal to its original identity. All alias identities are checked again.
The shared [stdout identity harness](stdout-identity.md) provides prefix/raw-byte
descriptions, a 4 MiB child file-size limit and timeout cleanup. A timeout sends
terminate, escalates to kill if necessary and always reaps the process before
reading/resetting the fixture.

Count output contains only generated paths, numeric counts and separators;
every generated path is checked to contain no `needle` bytes. Consequently a
faulty program that includes stdout cannot create additional matching bytes
through its own output. Its target/alias records fail the oracle immediately.
The finite inputs, output file-size limit and timeout bound that failure path
without introducing a per-file match limit that would change the workload.

Timing covers child startup, affinity/resource-limit setup, search and append
writes through process exit. Fixture generation/reset, independent oracle
calculation, every input read/hash, stdout disk reads, output parsing, version
calls and fingerprint checks are outside that interval. Input reads before
every invocation provide a warm page cache. The benchmark includes no cache
eviction, fsync or durable-storage latency claim.

The process runner adapts `parallel_benchmark.run` because its ordinary runner
captures a stdout pipe. It keeps the same subprocess interval and CPU-affinity
checks while replacing that pipe with the append descriptor. The tool reuses
the existing isolation, affinity validation, generation, count verification,
execution-order and summary helpers. All raw stdout/stderr are preserved as
base64 for every verification, warmup and timed invocation, including failures.

## Untimed checks and integrity

To run RG16 twice with no clock collection:

```sh
python3 -B tools/stdout_identity_benchmark.py --self-check \
  --output /tmp/zgrep-stdout-identity-benchmark-selfcheck.json \
  > /tmp/zgrep-stdout-identity-benchmark-selfcheck.log
```

Self-check mode performs one verified call per group/scenario/thread combination
and records no warmups, timed samples, summaries or speed ratios. It validates
the harness, including real disk redirection, and cannot establish candidate
parity or performance. Using the same executable for both roles outside
`--self-check` is rejected. `--verify-only` similarly checks the actual candidate
without collecting timings and is useful before a timed run.

Reports retain the complete ordinary-input manifest, each file's original
byte size/hash/LF record count/oracle count, the aggregate manifest hash, alias
paths, stdout prefix and identity, and input hashes at both boundaries of every
invocation. They also record binary versions, CPU affinity, host load and a
caller-supplied build label.

Both executable hashes are checked before any invocation and again after all
comparisons. The six Python tool sources are checked at both boundaries, as
are complete `src/**/*.zig`, `build.zig` and `build.zig.zon` manifests for zgrep
and sibling fsz. Added, removed or changed source files invalidate the run.
These fingerprints describe the source state present during measurement; the
caller must supply the frozen binary built from that state. If a binary/source
changes, a child times out, any count/exit/prefix/identity check fails, or an
unexpected diagnostic appears, the tool returns failure and preserves partial
records. It never treats those samples as an accepted timing comparison.

`performance_claim_available` is false for self-checks, verify-only runs and
failed/integrity-invalid runs. A successful timed report supports comparison
only for its exact binaries, source fingerprints, selected inputs and host.
