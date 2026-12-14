# Stdout file identity validation

`tools/stdout_identity.py` compares zgrep with ripgrep 16 while each search
writes directly to a regular file inside the searched fixture. The default
reference is `/home/passchaos/Work/ripgrep/target/release/rg`, currently reporting
`ripgrep 16.0.0 (rev 3e85c6c148)`.

The current reference-versus-reference self-check passed **536/536** comparisons
on Linux: 67 cases, thread requests `1,2,4,0`, and sort modes `path,none`.
Both executable fingerprints and all three validation-tool fingerprints were
unchanged at the two boundaries. This self-check validates the harness and its
output parsers. The frozen ReleaseFast zgrep binary also passed **536/536**,
including full prefixes, count and JSON contracts. Source/binary fingerprints,
the broader gates and separate timed reports are retained in the
[acceptance record](evidence/stdout-identity-validation.md).

## Reference behavior and ownership

Recursive search omits the regular file connected to stdout, including hard
links and followed symlink aliases of that file. A separate input with identical
contents remains searchable. Explicit file operands and explicit or implicit
stdin remain searchable even when they refer to stdout's file. `--files`
continues to list stdout's file and hard links. A normal stdout pipe does not
activate this identity filter.

The owning RG16 sources in `/home/passchaos/Work/ripgrep` are:

- `crates/core/flags/hiargs.rs:914`: enable `skip_stdout` only for search mode,
  leaving file discovery unchanged.
- `crates/ignore/src/walk.rs:1178`: explicit depth-zero entries bypass recursive
  skipping. The serial walker applies ignore, glob, type and hidden filters
  before the potentially expensive identity query.
- `crates/ignore/src/walk.rs:1952`: the parallel walker applies the same ordinary
  filters before comparing an entry with stdout.
- `crates/ignore/src/walk.rs:2162`: obtain a stdout handle only for a regular
  disk file. The Windows branch additionally checks the handle type so pipes
  cannot be mistaken for disk files.
- `crates/ignore/src/walk.rs:2192`: use inode mismatch as a Unix fast rejection,
  then compare full file identity; stdin is never equal for skipping purposes.

The zgrep implementation reuses the sibling `fsz` file-identity interface.
The differential harness exercises Linux runtime behavior. Windows support is
currently limited to the separate implementation compile gate; this Python
harness uses Unix file names, hard links and a POSIX resource limit and does
not establish Windows runtime behavior.

## Running the gate

Run against an already built candidate; the script performs no build and
collects no execution timings:

```sh
python3 -B tools/stdout_identity.py \
  --zgrep zig-out/bin/zgrep \
  --output /tmp/zgrep-stdout-identity.json \
  > /tmp/zgrep-stdout-identity.log
```

Run two independent reference invocations to check the harness:

```sh
python3 -B tools/stdout_identity.py --self-check \
  --output /tmp/zgrep-stdout-identity-rg16-selfcheck.json \
  > /tmp/zgrep-stdout-identity-rg16-selfcheck.log
```

`--self-check` selects the configured `--rg` executable for both roles. Passing
the same executable through `--zgrep` and `--rg` has the same effect and is
reported as a reference self-check. The reference must identify itself as
ripgrep 16.x. A report from this mode always sets `zgrep_parity_proven` to false.
The successful self-check cited above is a local `/tmp` result, rather than
checked-in evidence of zgrep behavior.

`--case` selects names containing any supplied substring. `--threads`,
`--sorts`, `--repetitions` and `--timeout` narrow or repeat the gate. The default
is one fresh comparison per case/thread/sort combination with a ten-second
timeout for each child. For example:

```sh
python3 -B tools/stdout_identity.py --list-cases
python3 -B tools/stdout_identity.py --self-check \
  --case only-target-hardlink --threads 1,4 --sorts path,none \
  --output /tmp/zgrep-stdout-only-selfcheck.json \
  > /tmp/zgrep-stdout-only-selfcheck.log
```

Exit status 0 means every selected comparison, independent fixture contract
and integrity check passed. Status 1 records behavioral failures; status 2
records setup or integrity errors. A successful candidate run applies only to
the selected matrix and the exact executable fingerprints in its report.

## Fixtures, bounds and comparisons

Each program receives a new temporary filesystem tree for every invocation.
The stdout file starts with a known matching prefix and is opened in append
mode without truncation. After the child is reaped, the harness checks that
the original prefix and device/inode remain unchanged, then compares exactly
the bytes appended after that prefix. Sharing a fixture between the two
programs would let the first output change the second input, so every fixture
is independently generated and removed after its report record is prepared.

All searches receive the common `-m1` limit. Fixtures have a finite number of
short inputs, making explicit stdout-file/stdin searches bounded even if a
candidate wrongly includes a recursive stdout alias. The child also receives
a 4 MiB stdout-file size limit. On timeout the harness sends terminate,
escalates to kill after one second if necessary, and always reaps the child
before reading or removing its fixture. Timeout, signals, changed prefix or
identity, unexpected diagnostics, and incorrect exit status fail acceptance.

The matrix covers:

- Ordinary lines with line, byte and column prefixes, counts, JSON, context,
  replacement with continuation lines, file-match lists, quiet searches,
  and human statistics.
- Multiple directory roots in both orders, an explicit `.` root, implicit
  current-directory search, and followed file and directory symlink aliases.
- Explicit stdout target, hard link and symlink operands, multiple explicit
  operands, and mixed explicit/recursive roots.
- Explicit `-` and implicit stdin read from the same file used by stdout,
  across lines, counts, JSON and context, plus mixed stdin/directory roots.
- A directory containing only stdout's target and a hard link: recursive
  lines, counts, context, replacement and quiet searches append no bytes,
  exit 1 and emit no diagnostic.
- `--files`, `--files -0`, followed aliases and explicit file discovery:
  stdout's target and hard links remain listed.
- Glob, built-in type, custom type and hidden filtering, including filtered
  dangling symlinks that must not produce diagnostics. Enabling hidden inputs
  still excludes the hidden stdout identity; explicit hidden target survives.
- Invalid UTF-8 path bytes in lines, counts, JSON, explicit operands and NUL
  file lists. Newline-containing paths use JSON or `--files -0`, whose framing
  can represent them without ambiguity.
- Small normal-pipe controls that require stdout's would-be target, hard link
  and followed symlink aliases to remain searchable. The broader normal and
  early-closed pipe matrix remains in
  [the parallel reference](parallel-reference.md).

`differential.py` supplies executable resolution, SHA-256, isolated HOME/XDG/Git
configuration, byte reports and complete JSON schema, submatch and independently
calculated `bytes_printed` checks. `parallel_differential.py` supplies count
parsing and complete labelled file-block/JSON-group comparisons. Sorted plain
stdout stays exact. Unsorted output may permute complete file blocks, count
records or begin-through-end JSON groups; within-file records, replacement
continuations, separators, terminators and all counters retain their order and
values. JSON duration objects and human elapsed-time fields are normalized by
the reused comparators; the harness does not measure or report runtimes.

Every result also checks an independent fixture contract, including required
input paths and forbidden recursive stdout aliases. JSON byte objects are
decoded back to their original path bytes for those assertions. Normal output
must contain no stderr. Filtering-before-identity is supported by the RG source
audit and the filtered-dangling-link diagnostic cases. A black-box stdout
comparison cannot count filesystem identity queries or prove their ordering;
implementation source and focused tests supply that evidence.

Successful records retain byte counts and hashes, validated block/group
fingerprints, path bytes, counters and the initial stdout prefix fingerprint.
Failed records retain the full bounded appended stdout, original prefix,
complete stdout target and stderr as base64, along with the complete parsed
blocks/JSON groups and deterministic fixture manifest. These remain available
after temporary fixtures are removed.

The report records both executable hashes before any invocation and again
after the matrix, plus start/end hashes for `stdout_identity.py`,
`differential.py` and `parallel_differential.py`. Any executable or source hash
change invalidates the run, even if individual output comparisons pass. User
rg configuration and `RIPGREP_THREADS` are removed from the isolated environment.
