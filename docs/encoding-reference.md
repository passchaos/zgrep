# Streaming encoding phase — ripgrep 16 reference

Audit date: 2026-12-14. Reference executable: `~/Work/ripgrep/target/release/rg`, reporting `ripgrep 16.0.0 (rev 3e85c6c148)`. Owning sources are `encoding_rs 0.8.44`, `encoding_rs_io 0.1.8`, and the matching ripgrep source tree. The shell's plain `rg` is still version 15, so the encoding experiments used the explicit version-16 path.

This phase adds strict WHATWG labels and explicit streaming transcoding while retaining the reference's raw-byte, BOM and binary-event behavior. The labels adapter is implemented in [labels.zig](../src/encoding/labels.zig); decoder implementation and its validation are maintained separately.

## Label contract

The adapter exports `Encoding { kind: icuz.charset.Encoding }`, static `Encoding.forLabel([]const u8) error{UnknownEncoding}!Encoding`, the same top-level `forLabel`, and `name()` / `canonicalName()` returning WHATWG spelling. It performs no allocation and never calls `icuz.charset.fromLabel`.

The table is generated from `LABELS_SORTED` and `ENCODINGS_IN_LABEL_SORT` in `encoding_rs-0.8.44/src/lib.rs`. Preserve index pairing and source ordering: the upstream array sorts by length, then reversed bytes. It contains **228 labels / 40 encodings**. `for_label_no_replacement` rejects six replacement aliases, leaving **222 accepted labels / 39 encodings**. The maximum label length is 19 bytes.

The SHA-256 of source-order `label\tENCODING_SYMBOL\n` records is:

```text
d058f72101599e35a000bf3edb4c0f1a9dcebf7cbfe21e33e4d3ab6c3888a563
```

The generated module was independently parsed back and compared to all 228 source pairs. A Python subprocess check sent every label to rg16: all 222 ordinary labels were recognized, and all six replacement labels returned exit 2. UTF-16 labels can return exit 1 when the supplied bytes do not contain a match; this is not a label-rejection error.

Label matching trims **only** `09` TAB, `0A` LF, `0C` FF, `0D` CR and `20` SPACE at the edges, then folds ASCII case. It does not remove punctuation, internal whitespace, vertical tab, NBSP or NUL. A punctuation-free spelling is accepted only when explicitly present in the WHATWG table.

| Input label | Result |
| --- | --- |
| `UTF8`, `utf-8`, surrounding TAB/CR/LF/FF/SPACE | UTF-8 |
| `ascii`, `US-ASCII`, `latin1`, `iso-8859-1`, `iso88591`, `cp819` | windows-1252 |
| `utf-16`, `ucs-2` | UTF-16LE |
| `ms932` | Shift_JIS |
| `big5-hkscs` | Big5 |
| `x-user-defined` | x-user-defined |
| `UTF_8`, `utf 8`, `windows1252`, `latin-1`, `iso_8859_1`, `x_user_defined` | UnknownEncoding |
| `unicode-2-0-utf-8`, UTF-7 and UTF-32 labels | UnknownEncoding |
| `hz-gb-2312`, `iso-2022-cn`, `iso-2022-kr`, `csiso2022kr`, `replacement`, `iso-2022-cn-ext` | UnknownEncoding |

Canonical names preserve upstream spelling, including `Big5`, `GBK`, `Shift_JIS`, `gb18030`, `macintosh`, `windows-1252`, and `UTF-16LE`. ICU's ASCII and Latin-1 aliases select strict ASCII and ISO-8859-1; that differs from WHATWG and is why its label resolver is unsuitable here. For example, rg16 `-E ascii` / `-E latin1` decode byte `80` as U+20AC, while `-E x-user-defined` decodes it as U+F780.

CLI control values are a separate layer: ripgrep recognizes **exact lowercase** `auto` and `none` before label lookup. `AUTO`, `NONE`, ` Auto `, and TAB-prefixed `auto` fail with exit 2. The adapter itself rejects `auto` and `none` too.

`--no-encoding` resets the CLI mode to **Auto**. It clears a previously selected explicit encoding and restores BOM sniffing and reader-level BOM stripping. It does not select Disabled. Only `-E none` / `--encoding none` selects Disabled. Flag order matters:

| Flags in command-line order | Final mode | BOM sniffing and reader stripping |
| --- | --- | --- |
| `--no-encoding` | Auto | Enabled |
| `-E none --no-encoding` | Auto | Enabled again |
| `--no-encoding -E none` | Disabled | Disabled |
| `-E utf-16 --no-encoding` | Auto | Enabled; explicit UTF-16 cleared |
| `-E utf8 --no-encoding` | Auto | Enabled; unmarked invalid UTF-8 passes through |
| `--no-encoding -E utf8` | Explicit UTF-8 | Enabled; malformed UTF-8 is replaced |

For example, a UTF-16 BOM followed by UTF-16 text is auto-decoded after `-E none --no-encoding`, while `--no-encoding -E none` keeps the source bytes raw. An exact two-byte UTF-16 BOM is stripped to empty input after `--no-encoding`, just as under the default Auto mode.

Sources: `encoding_rs/src/lib.rs:2207`, `:2438`, `:2774`, `:2896`; negated flag update and order tests in `crates/core/flags/defs.rs:1634`, `:1676`; `crates/searcher/src/searcher/mod.rs:126`.

## BOM and explicit encoding selection

Ripgrep builds `DecodeReaderBytesBuilder` with `utf8_passthru(true)`, `bom_override(true)`, and `strip_bom(bom_sniffing)`. The default and `--no-encoding` restore BOM sniffing enabled with no explicit encoding. `-E none` supplies no encoding and disables sniffing and reader-level BOM stripping.

With no explicit decoder, unmarked input is raw. Auto UTF-8 BOM input also stays raw after stripping one initial BOM. Invalid UTF-8 is preserved in both cases. This is different from **explicit UTF-8**, whose fixed decoder replaces malformed sequences.

The UTF-8 BOM path has a subtle consequence: `encoding_rs_io::detect` returns immediately when it sees UTF-8 and `utf8_passthru` is enabled. It does **not** clear an already configured explicit decoder. Thus a UTF-8 BOM does not override explicit windows-1252 or UTF-16. The reader strips that BOM, then the existing decoder processes the payload. UTF-16LE/BE BOMs do replace the explicit decoder when at least three source bytes are available, including an opposite-endian UTF-16 choice, UTF-8 or a legacy encoding.

| Mode | No BOM | UTF-8 BOM | UTF-16LE/BE BOM with at least three source bytes |
| --- | --- | --- | --- |
| auto | Raw bytes | Strip one BOM, preserve remaining raw bytes | Strip reader BOM, select BOM endian, decode with replacement |
| none | Raw bytes | Preserve BOM and payload | Preserve BOM and payload |
| Explicit UTF-8 | UTF-8 with replacement | Keep explicit UTF-8 decoder; strip reader BOM | BOM overrides to UTF-16 |
| Explicit legacy | Decode selected charset with replacement | Keep selected charset; strip reader BOM | BOM overrides to UTF-16 |
| Explicit UTF-16 | Decode selected endian with replacement | Keep selected endian; strip reader BOM | BOM overrides endian |

These choices were experimentally checked with `--no-config --no-mmap -a -E LABEL X`. All table cases containing a matching decoded `X` exited 0 and had empty stderr.

| Source bytes | auto stdout | none stdout | explicit UTF-8 stdout | windows-1252 stdout |
| --- | --- | --- | --- | --- |
| `X FF LF` | `X FF LF` | `X FF LF` | `X U+FFFD LF` | `X ÿ LF` |
| `EF BB BF X FF LF` | `X FF LF` | Original bytes | `X U+FFFD LF` | `X ÿ LF` |
| `EF BB BF X C3 A9 LF` | `X é LF` | Original bytes | `X é LF` | `X Ã© LF` |
| Partial `EF BB X LF` | Original bytes | Original bytes | `U+FFFD X LF` | Selected legacy decoding |

`-a` isolates encoding behavior by disabling runtime NUL detection. Encoding conversion itself is independent of text/binary filtering. Raw UTF-16 under `none` contains byte LF and NUL; a line printer searching `X` may print only the physical byte line containing that match, rather than every original byte. The decoder's `none` output remains fully unchanged.

Sources: `crates/searcher/src/searcher/mod.rs:325`, `:761`; `encoding_rs_io/src/lib.rs:156`, `:202`, `:502`.

## Short UTF-16 BOMs: stripping is independent of detection

`PossibleBom.encoding()` requires at least three bytes to choose a decoder. Separately, `PossibleBom.as_slice(false)` strips an initial `FF FE` or `FE FF` whenever at least two bytes are present. These predicates must not be combined. An input consisting of exactly two UTF-16 BOM bytes fails decoder detection but is still emptied by Searcher's reader-level stripping.

| Input is exactly `FF FE` or `FE FF` | Reader stripping | Result |
| --- | --- | --- |
| Searcher default / `-E auto` / `--no-encoding` | Enabled | Empty searched input |
| Explicit UTF-8, legacy or either UTF-16 encoding with default sniffing | Enabled | Empty searched input, without a BOM-driven decoder override |
| `-E none` / Searcher sniffing disabled with no explicit encoding | Disabled | Both raw bytes remain |
| Named encoding with sniffing and reader stripping disabled | Disabled | The fixed decoder handles the bytes; matching UTF-16 BOM removal still applies |

The validation worker checked exact two-byte BOM-only inputs with rg16 for stdin and files, `--no-mmap`, `--mmap`, and `-U`. With `-a -c ''`, auto and the explicit encodings had empty stdout and exit 1 because no searched record remained. `none` retained the raw two bytes. A one-byte `FF` or `FE` prefix is not stripped; an explicit decoder may still replace malformed bytes.

`DecodeReaderBytesBuilder` independently defaults `strip_bom` to false. Its standalone no-sniffing tests that preserve a BOM describe that configuration, not Searcher, which sets `strip_bom(bom_sniffing)`. They cannot justify a raw fallback for a two-byte BOM under Searcher's default settings.

Sources: `encoding_rs_io/src/util.rs:194`, `:210`; Searcher configuration at `crates/searcher/src/searcher/mod.rs:325`. The latest rg16 short-prefix validation is authoritative for the CLI cases above.

## Repeated BOMs and disabled sniffing

Reader stripping and decoder BOM removal are two separate operations. The fixed UTF-8/UTF-16 decoder removes at most one **matching initial** BOM from its payload. It never changes endian or charset on an opposite BOM. Later U+FEFF and U+FFFE are content.

| Source prefix followed by `X` | Mode | Output prefix before `X` |
| --- | --- | --- |
| Two UTF-8 BOMs | auto | One UTF-8 BOM |
| Two UTF-8 BOMs | explicit UTF-8 | Empty |
| Two UTF-8 BOMs | windows-1252 | `ï»¿` |
| Two UTF-16 BOMs of the same endian | auto or any explicit encoding with sniffing | Empty |
| Three UTF-16 BOMs of the same endian | auto or any explicit encoding with sniffing | One U+FEFF |
| UTF-16LE BOM then UTF-16BE BOM | Sniffing enabled | U+FFFE, endian remains LE |
| UTF-16BE BOM then UTF-16LE BOM | Sniffing enabled | U+FFFE, endian remains BE |

The library allows an explicit encoding with sniffing disabled, although the CLI has no separate flag for that combination. `encoding_rs_io` tests and `new_decoder_with_bom_removal` establish:

- No explicit encoding + sniffing disabled + reader strip disabled: raw bytes, including BOM.
- Explicit UTF-8/UTF-16 + sniffing disabled: one matching initial decoder BOM is still removed; the selected encoding is not overridden. A second matching BOM remains content.
- An opposite UTF-16 BOM becomes U+FFFE in the selected endian.
- A legacy fixed decoder has no Unicode BOM-removal state; with reader strip disabled, BOM bytes are ordinary legacy data.
- `strip_bom` is an independent library option. It can strip the outer source BOM even with sniffing disabled. Ripgrep CLI couples it to sniffing, so `-E none` strips nothing; a later `--no-encoding` restores Auto and stripping.

Sources: `encoding_rs_io/src/lib.rs:765`, `:772`, `:794`, `:802`; `encoding_rs/src/lib.rs:3396`, `:3770`.

## Malformed input and unsupported UTF-32

Explicit decoders use replacement rather than emitting fatal decode errors. A truncated UTF-8 sequence such as `EF BB` becomes one U+FFFD under explicit UTF-8. Auto and none preserve those bytes. UTF-16 replacement follows encoding_rs grouping rather than a blanket one-replacement-per-byte rule:

| UTF-16LE payload after source BOM | Decoded content |
| --- | --- |
| `X 00 00 D8 41` — final high surrogate plus odd byte | `X U+FFFD` |
| `X 00 00 DC 41` — final low surrogate plus odd byte | `X U+FFFD U+FFFD` |
| `X 00 41` — ordinary incomplete final unit | `X U+FFFD` |

The CLI line printer added one LF to these unterminated matching lines; the replacement counts above were verified against rg16 stdout. No decode warning appeared on stderr.

WHATWG labels do not expose UTF-32, and `-E utf-32`, `utf-32le` or `utf-32be` return exit 2. BOM sniffing itself recognizes only UTF-8 and UTF-16. Raw `FF FE 00 00` starts with a recognized UTF-16LE BOM, so auto treats UTF-32LE bytes as UTF-16LE, often producing interleaved NUL. Raw `00 00 FE FF` is not a recognized BOM and auto leaves it raw. Do not add UTF-32 sniffing merely because icuz supports UTF-32.

## Decoder read boundaries and binary notifications

Ripgrep's line buffer is 64 KiB, but its **raw decoder buffer is 8 KiB**. `DecodeReaderBytes::transcode` fills that raw decoder buffer, calls `decode_to_utf8`, and returns immediately when any decoded output is produced. It does not repeatedly refill to fill the whole 64 KiB caller buffer. One 8 KiB raw batch can yield roughly 8–24 KiB UTF-8, depending on expansion and replacement; it is not a fixed 8 KiB decoded batch.

`BomPeeker` first reads exactly up to three source bytes. Its initial `read` returns only that peeked fragment, excluding stripped BOM bytes where applicable, without combining it with a subsequent source read. This also applies to passthrough and `none`. The line buffer may keep reading if that fragment contains no line terminator; if it already contains a terminator, the first fill can be delivered immediately.

Therefore preserve each reference decoder-read result as a distinct input batch to line state. Scan it for binary data before handing off that fill's complete lines. Do not decode a 64 KiB raw block wholesale before scanning, and do not cut decoded output into arbitrary 8 KiB pieces.

Experiments used an explicit file, `--binary --no-mmap`, regex `hit`, a prefix `hit-before\n`, filler up to the indicated NUL, then `\0\nhit-after\n`:

| Filler | Source NUL offset | auto stdout | Explicit UTF-8 / windows-1252 stdout |
| --- | --- | --- | --- |
| `x LF` | 8,000 | Binary message only, offset 8,000 | Binary message only, offset 8,000 |
| `x LF` | 8,194 | Binary message only | Binary message only |
| `x LF` | 8,195 | Binary message only | Earlier `hit-before`, then binary message |
| `x LF` | 10,000 | Binary message only, offset 10,000 | Earlier `hit-before`, then message offset 10,000 |
| `x LF` | 30,000 | Binary message only, offset 30,000 | Earlier `hit-before`, then message offset 30,000 |
| `80 LF` | 8,000 | Binary message only, offset 8,000 | Binary message only, decoded offset 15,990 |
| `80 LF` | 10,000 | Binary message only, offset 10,000 | Earlier `hit-before`, then message decoded offset 19,990 |
| `80 LF` | 30,000 | Binary message only, offset 30,000 | Earlier `hit-before`, then message decoded offset 59,990 |

All these searches exited 0 with empty stderr. The 8,195 boundary is three peeked bytes plus one 8,192-byte raw decoder batch: the eleven-byte prefix has no LF within its first three bytes. Changing that prefix to `H\n` makes **auto as well as explicit legacy** deliver `H\n` from the initial three-byte fill before a later NUL at offset 10,003.

Binary-message offsets and search byte offsets after transcoding refer to the **decoded UTF-8 stream**, with stripped BOMs removed, rather than raw source offsets. A separate I/O counter may still track raw bytes read. The earlier raw-byte binary reference cases have identical raw and searched offsets because they did not transcode.

Sources: `crates/searcher/src/searcher/mod.rs:336`, `:797`; `encoding_rs_io/src/lib.rs:384`, `:423`, `:526`; `encoding_rs_io/src/util.rs:134`, `:151`; `crates/searcher/src/line_buffer.rs:405`.

## Implementation boundaries and validation

For public `searchSlice`, the reference needs input processing when an explicit encoding exists or sniffing is enabled and the prefix is a UTF-8/UTF-16 BOM. This includes the exact two-byte UTF-16 BOM stripping case even though `PossibleBom.encoding()` cannot select a decoder for it. Unmarked auto/none slices can remain direct raw slices. A separate internal entry point for already decoded bytes prevents accidental second transcoding. Files/readers still need the decoder-read and peeker boundaries above, even where the decoded content is unchanged.

The labels module includes tests for source count, ordering and SHA-256, every label under ASCII case/edge whitespace variation, all replacement aliases, rejected ICU-only spellings, reserved CLI controls, and canonical names. The generated pairs were checked with Python and all source labels were self-checked against rg16. At this audit stage `zig fmt` was run; no Zig build was run by this worker.

Decoder kernels, CJK/stateful edge cases, all split schedules, and the shared reader's event ordering require the main implementation's focused tests and CLI differences. Mapping to an icuz enum does not itself establish full decoder equivalence. BOM/UTF-8/UTF-16 behavior and the listed read-boundary cases have the source and subprocess evidence above.

## Retained source notices

The generated source retains both Mozilla's MIT notice and the WHATWG label-data redistribution notice. They are also included below for distributions carrying this reference document.

```text
Copyright Mozilla Foundation

Permission is hereby granted, free of charge, to any
person obtaining a copy of this software and associated
documentation files (the "Software"), to deal in the
Software without restriction, including without
limitation the rights to use, copy, modify, merge,
publish, distribute, sublicense, and/or sell copies of
the Software, and to permit persons to whom the Software
is furnished to do so, subject to the following
conditions:

The above copyright notice and this permission notice
shall be included in all copies or substantial portions
of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF
ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED
TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A
PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT
SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY
CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION
OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR
IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER
DEALINGS IN THE SOFTWARE.
```

```text
Copyright © WHATWG (Apple, Google, Mozilla, Microsoft).

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are met:

1. Redistributions of source code must retain the above copyright notice, this
   list of conditions and the following disclaimer.

2. Redistributions in binary form must reproduce the above copyright notice,
   this list of conditions and the following disclaimer in the documentation
   and/or other materials provided with the distribution.

3. Neither the name of the copyright holder nor the names of its
   contributors may be used to endorse or promote products derived from
   this software without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE
FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER
CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY,
OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
```
