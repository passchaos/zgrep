# In-process library search benchmark

This benchmark separates the search engines from CLI startup, file loading,
pattern compilation and result formatting. Both executables read the same
prepared UTF-8 corpus, construct their matcher/searcher once, perform one
untimed warmup, and then time at least five searches in the same process.
The Python runner checks every iteration against independent generated counts.
Measured results and their limits are retained in
[the final report](evidence/library-benchmark.json) and
[the validation record](evidence/parallel-validation.md).

## Build separately and serially

The main thread owns every Zig/Cargo build and runs them one at a time with one
build job. The new Zig target is independent of the default CLI/test graph:

```sh
zig build bench-lib -Doptimize=ReleaseFast -Dcpu=native -j1
```

This installs `zig-out/bin/zgrep-library-bench`. It does not install the benchmark
through the default `zig build` step or add it to existing tests.

Prepare and build the Rust reference as a separate explicit action:

```sh
python3 tools/library_benchmark.py \
  --rg-source ~/Work/ripgrep --build-reference /tmp/zgrep-library-reference \
  --rust-flags='-C target-cpu=native' --output /tmp/zgrep-library-reference-build.json
```

The action generates `Cargo.toml`, `Cargo.lock` and `src/main.rs` in that temporary
directory, then runs `cargo build --release --locked --offline -j 1`. It performs
no benchmark. `--prepare-reference DIR` instead generates and resolves the
manifest/lock without compiling. A direct Cargo command for an already prepared
directory is:

```sh
RUSTFLAGS='-C target-cpu=native' CARGO_TARGET_DIR=/tmp/zgrep-library-reference/target \
  cargo build --manifest-path /tmp/zgrep-library-reference/Cargo.toml \
  --release --locked --offline -j 1
```

Use the explicit Python build action before the runner: it writes `build.json`
with binary, source, compiler, flags and lock fingerprints. A raw Cargo build
alone does not create that provenance stamp.

The reference imports the owning `grep-matcher`, `grep-regex` and `grep-searcher`
crates by path from `--rg-source`, default `~/Work/ripgrep`. It first copies the
source workspace's lock and adds its own root package. If locked metadata rejects
that graph, it resolves the copied lock offline. Direct exact-version pins and a final
comparison require the reference versions, registry sources and checksums for
every transitive package in the graph, including `regex`, `regex-automata`,
`regex-syntax`, `memchr`, `encoding_rs` and `encoding_rs_io`.
A different cached engine is rejected. The three crate sources,
workspace manifest, original lock, generated manifest, benchmark source and
compiled binary all have retained SHA-256 fingerprints.

## Run only the search samples

```sh
python3 tools/library_benchmark.py --rg-source ~/Work/ripgrep \
  --reference-dir /tmp/zgrep-library-reference \
  --zgrep zig-out/bin/zgrep-library-bench --cpu 4 \
  --iterations 7 --runs 5 --size-mib 32 \
  --zig-build-label 'zig 0.16.0 ReleaseFast native' \
  --output /tmp/zgrep-library-benchmark.json
```

The runner verifies that CPU 4 is allowed and pins both child processes to it.
For each mode it alternates zgrep/rust and rust/zgrep across five process runs by
default. Each process supplies seven inner samples by default; `--iterations`
must be at least five. The runner retains complete binary JSON, raw inner
nanoseconds, process order, counts, corpus hashes, compiler/binary versions and
hashes, compile flags, source/lock provenance and host load. Subprocess wall time
is recorded as excluded information and never becomes the search sample.

Both binaries implement `FILE MODE ITERATIONS` and emit:

```json
{"mode":"literal-rare","bytes":8192,"samples":[{"ns":123,"matched_lines":4,"matches":4}],"warmup":{"matched_lines":4,"matches":4},"expected":{"matched_lines":4,"matches":4},"error":null}
```

The values above illustrate the format, not measured results. Before a binary
is timed, the runner exports `ZGREP_BENCH_EXPECTED_LINES` and
`ZGREP_BENCH_EXPECTED_MATCHES`. Each binary checks its warmup and every iteration
against them and reports a partial result on a count mismatch. Standalone runs
without these variables use their warmup counts as the repeatability baseline;
the Python oracle is required for the independent correctness check.

## Search paths and oracle

Zig calls `zgrep.Searcher.searchDecodedSlice` with `count_matches=true`,
`binary=.text`, `bom_sniffing=false`, `line_number=false`, no context and no
formatting sink. Rust uses `RegexMatcherBuilder` with a LF terminator and the
same fixed-string/case settings, then `Searcher.search_slice` with binary
detection disabled, BOM sniffing disabled and line numbers off. A custom Rust
sink counts matched lines and calls `Matcher.find_iter` to count occurrences;
it does not use a printer or serialize during search.

| Mode | Patterns | Corpus |
| --- | --- | --- |
| `literal-rare` | fixed `needle` | ASCII |
| `literal-dense` | fixed `alpha` | ASCII |
| `literal-absent` | fixed absent marker | ASCII |
| `literal-multi` | fixed `needle`, `token` | ASCII |
| `multi-absent-first` | fixed `__absent_marker__`, `needle` in that order | same ASCII |
| `regex-dense` | `token[0-9]+` | ASCII |
| `unicode-literal` | fixed `猫` | UTF-8 |
| `unicode-regex` | `猫` or `café` | UTF-8 |
| `unicode-fold` | fixed `élan`, `σ`, `k`, ignore case | UTF-8 |

The ASCII unit contains 64 records of 128 bytes: four records contain `needle`,
each contains one numbered token and two `alpha` occurrences. Its unit oracles
are `(matched_lines,matches)` = `(4,4)`, `(64,128)`, `(0,0)`, `(64,68)` and
`(64,64)` respectively. The Unicode unit contains three padded UTF-8 records
with accented Latin text, all sigma forms, K/k/Kelvin sign, CJK and a decomposed
accented spelling. Its oracles are `(2,2)`, `(2,3)` and `(2,9)` for the three
Unicode modes. No Unicode normalization is applied.

Python uses its own literal/regex/casefold counting over these small units and
the final partial unit, and combines them arithmetically for the prepared files.
It never asks rg for expected counts. All modes reuse either the same ASCII or
the same Unicode file. `--mode` can select an affected mode without changing the
full corpus or dropping the correctness checks.

`multi-absent-first` reuses the full ASCII corpus and the independent needle
oracle `(4,4)` per 64-record unit. The first pattern is absent. This preserves
the combination that exposed repeated suffix scanning in the CLI witness;
it is not replaced by a smaller corpus or a different pattern order. Select
the ninth mode with `--case multi-absent-first` (an alias of `--mode`).

The reported median is formed from the saved inner samples. `zgrep_over_rust`
is zgrep's median divided by Rust's median; values above one remain negative
findings. These measurements describe the listed decoded-slice/count paths,
corpus, build and host conditions. They do not measure CLI formatting, encoding
conversion, disk throughput or multithreaded traversal.

Source and mock validation checked all nine unit oracles, full 1 MiB corpus
counts, pinned-lock version drift rejection, process alternation, raw sample
preservation, negative results, malformed output and timeout diagnostics. The
Zig and Rust binaries were built separately with native CPU optimization. The
final report retains five process runs and seven inner samples per engine and
mode; earlier slower results remain saved alongside it.
