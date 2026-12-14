# Input encodings

`Encoding.forLabel` implements the complete WHATWG registry used by the
reference's `for_label_no_replacement`: 222 accepted labels and 39 canonical
encodings. It trims only WHATWG ASCII edge whitespace, folds ASCII case and
preserves punctuation. ICU's broader label parser is not used: `ascii` and
`latin1` select Windows-1252, and UTF-32/UTF-7 labels are rejected. Replacement
encodings are rejected as well.

The CLI accepts `-E` / `--encoding` and `--no-encoding`:

```sh
zgrep -E windows-1251 'привет' logs
zgrep --encoding shift_jis -n '日本' file.txt
zgrep -E none -a PATTERN file.bin
```

`auto` and `none` are exact lowercase CLI keywords. Named encodings independently
accept WHATWG case folding and edge whitespace. `auto` detects BOMs and otherwise
preserves raw bytes; `none` disables source BOM stripping and decoding. An
explicit `utf-8` decoder validates and replaces malformed sequences, unlike
automatic UTF-8 passthrough.

`--no-encoding` restores automatic detection; it does not select `none`.

The library exposes `Encoding`, `encoding.Options`, and the same fields in
`SearchOptions`:

```zig
const selected = try zgrep.Encoding.forLabel("windows-1252");
const searcher = zgrep.Searcher.init(allocator, .{ .encoding = selected });
var reader = std.Io.Reader.fixed("\x80\n");
const result = try searcher.searchReader(&matcher, &reader, .{}, sink);
```

`searchPath`, `searchReader`, and `searchSlice` apply configured decoding.
`searchDecodedSlice` consumes UTF-8 or raw bytes already prepared by the caller
without applying the encoding twice. `encoding.decodeWithOptions` uses the
incremental engine to produce an owned or borrowed whole-buffer result.
`Decoded.bytes` is the logical text; `Decoded.owned` may cover a larger backing
allocation and is solely released by `deinit`.

With default BOM sniffing, source UTF-8 BOMs are stripped while retaining an
explicit legacy/UTF-16 selection. UTF-16 BOMs with sufficient prefix bytes
override explicit selection. Source stripping is independent of decoder
selection: a two-byte UTF-16 BOM-only input is stripped even though it cannot
select a detected decoder. Explicit Unicode decoders also remove one matching
initial payload BOM; later BOM characters remain content. With library
`bom_sniffing=false`, source bytes are not stripped or used for an override, but
a selected Unicode decoder still removes its own matching initial BOM.

Transcoding reuses `icuz.charset.Decoder` and its mapping tables. The adapter
preserves encoding_rs error consumption, including Big5 dual scalars, GBK
four-byte sequences, Shift_JIS invalid extensions, UTF-8 replacement and
ISO-2022-JP escape/output state. Pending raw input is at most one sequence;
output buffers are reused. `Decoder.takeResult` transfers an EOF result without
copying its backing allocation. Allocation failures preserve parser state and
release all storage on deinit.

ASCII runs use checked SIMD scanning and one bulk append while non-ASCII and
malformed data continue through the same scalar adapters. UTF-16 separately
deinterlaces low/high bytes for ASCII narrowing; pending surrogates, byte tails
and non-ASCII units use the existing decoder. These paths preserve raw decoder
batch boundaries and source error consumption.

`SearchWorkspace` can retain the input buffer across `searchPathWithWorkspace`
or `searchReaderWithWorkspace` calls. Each search initializes its own codec,
context and matching state. Smaller active buffers do not change the owned
allocation length, and `deinit` frees the full retained allocation. Existing
allocation-scoped APIs remain available; concurrent workers use separate
workspaces.

The read adapter retains the reference's three-byte peeker output and subsequent
8 KiB **raw** decoder batches. Decoded batches may be larger than 8 KiB and are
not coalesced across fills before binary notification. Raw passthrough uses the
line buffer's remaining capacity. Match/column/binary offsets are in decoded
UTF-8 bytes, rather than source-encoding byte positions. Ordinary line search
retains bounded chunks, the longest line and required context; multiline search
still buffers the input subject to its configured limit.

Exact reference experiments are recorded in
[encoding-reference.md](encoding-reference.md). The extended differential and
memory gates cover every canonical encoding, named-label aliases, BOMs,
malformed sequences, file/stdin paths and batch boundaries; results are recorded
only after the final executable passes those gates.

Default and explicitly encoded searches are measured separately. The encoded
benchmark writes deterministic files, verifies the same count output and exit
on every invocation, and alternates both executables for at least five samples:

```sh
python3 tools/encoding_benchmark.py --samples 7 --size-mib 8 --cpu 4 \
  --build-label 'zig 0.16.0 ReleaseFast native' --output encoded-benchmark.json
```

The default encoded suite includes UTF-8, Windows-1252, UTF-16LE, GB18030,
Big5, Shift_JIS and ISO-2022-JP. Reports retain raw samples, wire-data hashes,
exact arguments, executable hashes and versions. Startup, I/O and output
capture remain part of timing; warm-cache file results do not establish library
performance or behavior on arbitrary real-world corpora.
