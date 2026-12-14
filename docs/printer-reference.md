# RG16 JSON and replacement printer reference

This is a read-only audit for the next output milestone. No JSON or replacement
implementation is included. Experiments used
`/home/passchaos/Work/ripgrep/target/release/rg`, which reports
`ripgrep 16.0.0 (rev 3e85c6c148)`, with `--no-config --color never` where relevant.
Eighty-one small invocations ran against temporary fixtures on Linux. No Zig builds
ran, and no source, tooling, or evidence files changed.

Owning reference sources under `/home/passchaos/Work/ripgrep`:

- `crates/printer/src/jsont.rs`: message serialization, arbitrary byte data,
  and standard padded base64.
- `crates/printer/src/json.rs`: lazy begin/end, match grouping, context,
  replacement fields, and per-search statistics.
- `crates/printer/src/standard.rs`: replacement-aware output positions,
  only-matching, and multi-line splitting.
- `crates/printer/src/util.rs`: `Replacer`, `Sunk`, contextual match enumeration,
  and duration serialization.
- `crates/matcher/src/interpolate.rs`: the exact `$` replacement grammar.
- `crates/core/flags/hiargs.rs`: JSON/standard builders, mode precedence, and
  statistics enabling; `crates/core/main.rs`: final JSON summary.
- `crates/searcher/src/searcher/glue.rs`: finish behavior after successful
  reading and early returns on read errors.

## JSON wire format

Each message is one compact JSON object followed by LF. The top-level fields
are `type` and `data`. JSON output always uses LF as its record separator,
including `--crlf`, `--null-data`, and `-0` modes. Search terminators are retained
inside `data.lines` and escaped by JSON serialization.

| Message | Fields in `data` |
| --- | --- |
| `begin` | `path` |
| `match` | `path`, `lines`, `line_number`, `absolute_offset`, `submatches` |
| `context` | Same fields as `match` |
| `end` | `path`, `binary_offset`, `stats` |
| `summary` | `stats`, `elapsed_total` |

`path`, `lines`, each submatch's `match`, and an optional `replacement` use
the same arbitrary-data representation:

- Valid UTF-8 uses exactly `{ "text": "..." }`, including empty strings and
  strings containing NUL.
- Invalid UTF-8 uses exactly `{ "bytes": "..." }`, containing standard padded
  base64. It encodes the original bytes, with no lossy conversion.
- The two keys are alternatives. An invalid byte elsewhere in a line does not
  force an otherwise valid submatch to use base64.
- Unix invalid-UTF-8 paths use base64 too. Other platforms' path conversion is
  a separate compatibility question; the reference uses a lossy conversion on
  non-Unix platforms.

Each submatch has `match`, `start`, and `end`; `replacement` is present only
when replacement was requested. Offsets are zero-based, half-open byte offsets
relative to the decoded `lines` bytes, never to the base64 text. `line_number`
is one-based by default and becomes JSON `null` with `-N`. `absolute_offset`
is the starting byte offset of the reported line/group in decoded search input.
The library schema permits a null path; the CLI emits the filename even for a
single file and emits `{ "text": "<stdin>" }` for `-`.

The ordinary printer serializes `type` before `data`; the final core summary
uses `serde_json::json!`, which currently serializes `data` before `type` and
sorts object keys. This matters only for exact byte output. Structured JSON
comparison should preserve all values and record order without depending on
object-key order.

## JSON lifecycle and selected matches

The CLI builds `JSONBuilder` with `always_begin_end(false)`. A file's `begin`
is delayed until its first match or context message. Successful completion emits
`end` only when begin was printed. A searched file with no selected lines,
including an empty file with an empty pattern, emits neither begin nor end; it
still contributes to final statistics. There is one final summary after the
searches have finished, even when no file matches or some roots fail.
JSON enables statistics automatically; `--stats` does not append a plain-text
statistics block.

`-o`, `-b`, `--column`, filename switches, and `-0` do not turn JSON into standard
text output or reduce `lines` to matching substrings. `-o` leaves the JSON match
events unchanged. Mode switches are ordered: `--json -c` prints a normal count,
whereas `-c --json` prints JSON. Likewise, `--json -l` prints filenames.

For ordinary selection, each match message contains all original submatches in
the reported line/group. Ordinary context messages have an empty submatch
array. Under `-v`, selected nonmatching lines are still `match` messages with
empty submatches. Matching lines shown as context then contain the original
submatches; replacement fields also appear there if requested. JSON statistics
count submatches from selected match messages, excluding those from context.
Thus an inverted search can have selected lines and `searches_with_match = 1`
while `matches = 0`.

Multi-line output emits one match message for each group of lines connected by
an actual submatch crossing a line boundary. It retains complete source lines,
with the first line's number and absolute offset. Separate matching lines that
are not connected by a crossing submatch become separate JSON messages. Merely
concatenating every consecutive `Event.match` would merge too much.

Empty matching retains zero-length submatches, with the existing suppression of
an empty match immediately following a nonempty match at the same endpoint.
An empty pattern on `ab\n` reports positions 0, 1, and 2. On unterminated `ab`,
it reports 0 and 1, omitting the trailing empty match at physical EOF. An empty
file reports no selected line. Preserve raw byte positions even inside a UTF-8
scalar; current Matcher intentionally exposes empty spans at byte boundaries.

JSON replacement leaves `lines`, `match`, and the original `start`/`end`
unchanged. It adds the expanded replacement for each submatch. An empty
replacement is `{ "text": "" }`, not an omitted field. CLI `-r` rejects a
non-UTF-8 argument before searching, although the library data schema can
represent replacement bytes.

## JSON statistics and failures

`stats` has seven fields: `elapsed`, `searches`, `searches_with_match`,
`bytes_searched`, `bytes_printed`, `matched_lines`, and `matches`. Both elapsed
fields are objects with `secs`, `nanos`, and `human`; `human` is currently a
six-decimal seconds string such as `0.000123s`. Per-file `elapsed` measures that
search, summary `stats.elapsed` sums search durations, and `elapsed_total`
measures overall elapsed time. Their values are intentionally nondeterministic.

The measured `bytes_printed` is the serialized length of begin/match/context
records, including their LF separators, before writing that file's end record.
It excludes end and final summary records. The summary sums these per-file
counts. This was checked by summing the original output bytes preceding end.
Do not count source line bytes or replacement text alone.

The searcher's finish byte count is authoritative for `bytes_searched`; it is
not the last emitted context offset or necessarily the original file size.
UTF-16 BOM input containing decoded `alpha\n` reports 6 searched bytes and an
absolute offset of 0. With `-m 1 -A 1` on the fixture below, the output includes
`middle\n`, but the search count is 12, the end of the accepted matching line.

| Experiment | Record sequence / result |
| --- | --- |
| Matching valid file | `begin`, match/context records, `end`, final `summary`; exit 0 |
| No matching file | Only `summary`; searches 1, searches_with_match 0; exit 1 |
| Empty file and empty pattern | Only `summary`; searches 1, bytes_searched 0; exit 1 |
| Missing root plus matching file | Normal records for valid file and final summary; stderr diagnostic; exit 2 |
| Only missing root | Summary with all counters zero; stderr diagnostic; exit 2 |
| Invalid regex or non-UTF-8 `-r` argument | No JSON records; stderr diagnostic; exit 2 |
| `--json -q` with a match | Only summary, bytes_printed 0; full statistics are still collected; exit 0 |
| `--json -q` with missing root plus a match | Summary and stderr diagnostic; exit 0 because quiet success takes precedence |
| Binary NUL after a matching line | Match records and end with numeric binary_offset; no standard binary warning on JSON stdout |

Errors are not JSON error messages. A read failure inside the reference's
`ReadByLine.run` returns before the sink's finish call, so an already-started
file can lack an end record. This source behavior was checked; a mid-read OS
error was not induced in the experiments. A stdout failure likewise prevents a
guaranteed end/summary. Avoid inventing synthetic end messages on those paths.

## Verified JSON fixture

Create `a.txt` with the exact bytes:

```text
alpha alpha
middle
beta alpha
last
```

All four lines have LF terminators, so the file is 35 bytes. Running
`rg16 --json alpha a.txt` yields these stable leading records:

```json
{"type":"begin","data":{"path":{"text":"a.txt"}}}
{"type":"match","data":{"path":{"text":"a.txt"},"lines":{"text":"alpha alpha\n"},"line_number":1,"absolute_offset":0,"submatches":[{"match":{"text":"alpha"},"start":0,"end":5},{"match":{"text":"alpha"},"start":6,"end":11}]}}
{"type":"match","data":{"path":{"text":"a.txt"},"lines":{"text":"beta alpha\n"},"line_number":3,"absolute_offset":19,"submatches":[{"match":{"text":"alpha"},"start":5,"end":10}]}}
```

The end and summary have `searches = 1`, `searches_with_match = 1`,
`bytes_searched = 35`, `bytes_printed = 455`, `matched_lines = 2`, `matches = 3`.
Duration values vary.

| Additional flags / pattern on `a.txt` | Stable observation |
| --- | --- |
| `--json -C 1 alpha` | Context at line 2/offset 12 and line 4/offset 30; bytes_printed 719 |
| `--json -o alpha` | Same messages and counters as basic JSON |
| `--json -v -C 1 alpha` | Lines 2 and 4 are match messages with no submatches; lines 1 and 3 are context with original submatches; matches 0 |
| `--json -N alpha` | Both match line_number fields null; bytes_printed 461 |
| `--json -r '<$1>' '(alpha)'` | Three replacement fields containing `<alpha>`; original lines and offsets unchanged; bytes_printed 554 |
| `--json -U`, pattern alternates `alpha\nmiddle` and `beta` | First lines group is `alpha alpha\nmiddle\n`, submatch 6..18; next event is line 3, `beta` at 0..4; matched_lines 3, matches 2, bytes_printed 424 |
| `--json -m 1 -A 1 alpha` | One selected line plus middle context; bytes_searched 12, matched_lines 1, matches 2 |

For byte encoding fixtures, `bad.txt = b'pre\xff alpha\n'` with pattern `alpha`
reports `lines = {"bytes":"cHJl/yBhbHBoYQo="}` and a text submatch at 5..10.
Pattern `(?-u:\xFF)` reports the submatch as `{"bytes":"/w=="}` at 3..4.
A Unix filename `b'path-\xff.txt'` is serialized as
`{"bytes":"cGF0aC3/LnR4dA=="}`. These are exact padded-base64 values.
Adding `-r '$0'` to the invalid-byte match keeps `match` and `replacement` as
`{"bytes":"/w=="}`; a valid UTF-8 template can therefore produce byte data
through its captures.

## Replacement grammar

Ripgrep's `-r` grammar is a small byte scanner from
`crates/matcher/src/interpolate.rs`; it is not Perl/PCRE substitution syntax.

| Template | Interpretation |
| --- | --- |
| `$0`, `${0}` | Whole original match |
| `$1`, `${1}` | Numbered capture; nonparticipating or absent group expands to empty |
| `$name`, `${name}` | Named capture; absent name expands to empty |
| `$$` | Literal dollar sign |
| `$$$1` | Literal dollar, followed by group 1 |
| `$01` | Decimal group 1 |
| `$1x` | One maximal name `1x`, not group 1 followed by `x` |
| `${1}x` | Group 1 followed by literal `x` |
| `$namex` | One maximal name `namex` |
| `${name}x` | Named group followed by literal `x` |
| `$99`, `${missing}` | Empty expansion when no such group exists; no error |
| `${1`, `${}`, `$-`, lone `$` | Malformed reference stays literal |
| `\1`, `\U$1\E` | Backslashes are literal; no backreferences or case transforms |
| `\$1` | Literal backslash followed by capture 1; backslash does not quote dollar |
| `$&`, `$<name>` | Literal text, not special capture references |

Unbraced reference characters are exactly `[0-9A-Za-z_]`, scanned maximally and
nonempty. Braced references use the same characters and require the next byte
to be `}`. An all-digit name is a number only when it parses as a `u32`; otherwise
it is treated as a named reference. Unknown references disappear silently.
Replacement runs once for every accepted nonoverlapping original match.

Capture numbering is global across multiple `-e` patterns. On `alpha beta\n`,
`-e '(alpha)' -e '(beta)' -r '$1/$2'` prints `alpha/ /beta\n`.
Duplicate named groups across different `-e` patterns are rejected by RG16.
Fixed-string matching supports `$0`; numbered groups above zero are absent.

## Replacement output positions and multi-line behavior

For `a.txt = b'zz alpha xx alpha\nbeta\n'`, with pattern `alpha`:

| Flags | Exact stdout |
| --- | --- |
| `-r X` | `zz X xx X\n` |
| `-o -r X` | `X\nX\n` |
| `-n -b --column -r X` | `1:4:0:zz X xx X\n` |
| `-o -n -b --column -r X` | `1:4:3:X\n1:9:8:X\n` |
| `-o -n -b --column -r LONGER` | `1:4:3:LONGER\n1:14:13:LONGER\n` |
| `-v -r X` | `beta\n` |
| `-v -C 1 -r X` | `zz X xx X\nbeta\n` |
| `-o -v -r X` | `beta\n`; only-matching is bypassed for inverted selection |
| `-o -r ''` | Two LF bytes, one for each nonempty original match |

Prefix order is filename, line number, column, byte offset, text. Numbers and
columns refer to byte positions. In ordinary only-matching replacement mode,
later matches use offsets in the transformed line buffer: the second original
match begins at 12, but replacing the first match with `X` moves its printed
offset to 8. Full-line byte offset still identifies the source line start.
This is separate from JSON's invariant original offsets.

For `multi.txt = b'head\naaa\nbbb\ntail\n'`, pattern `aaa\nbbb` under `-U`:

| Flags | Exact stdout |
| --- | --- |
| `-r X` | `X\n`; the two source matching lines collapse into one replacement line |
| `-n -b --column -r X` | `2:1:5:X\n` |
| `-n -b --column -r` with actual argument `X\nY` containing LF | `2:1:5:X\n3:1:7:Y\n` |
| `-o -n -b --column -r` with the same argument | `2:1:5:X\n3:1:5:Y\n` |

Full multi-line output splits the transformed group into lines, advancing line
numbers and transformed byte offsets. Only-matching repeats the match's start
offset and column for each printed fragment. A template's backslash-n is
literal; the table's two-line replacement argument contains an actual LF.

The searcher uses a true multi-line strategy only when matcher metadata cannot
exclude the terminator. `-U alpha`, `-U a*` and `-U ''` retain ordinary line
printing, where a replacement containing LF has one source-line prelude.
True multi-line searches merge adjacent matching source line ranges for standard
replacement rendering. JSON then splits those ranges at boundaries not crossed
by a submatch. Full standard output uses the first match's group-relative column
for all transformed lines; `-U -o` omits zero-length transformed fragments.

The multi-line maximum counts underlying matches before grouping, and successful
finish still reports the full searched buffer. On `a\nb\na\nb\n` with
`-U -m 1 'a\nb'`, only the first two lines are selected and `bytes_searched` is 8.
This differs from the ordinary line strategy's finish count at a maximum.

An empty pattern on `ab\n` with `-r X` prints `XaXbX\n`; on unterminated `ab`
it prints `XaXb\n`. Adding `-o` prints three `X` lines for the terminated input
and two for unterminated input. Preserve the current empty-match endpoint
suppression when adding replacements.

## Reuse and bounded interface recommendation

Current [Matcher](../src/matcher.zig) exposes `find(input, from) !?Span`; it
does not expose a capture-bearing public result. Its `Regular` entries already
own `regexz.Regex` and `regexz.Captures`, and `findEntry` calls `Regex.findFrom`
with those captures. This provides the needed engine path without a new regex
implementation. Literal entries can synthesize group zero from their Span.

`regexz/src/root.zig` already provides `Captures.slots`, `count()`,
`group(input, index)`, and `Regex.groupIndex(name)` / `groupName(index)`.
`Regex.findFrom` copies slots into caller-owned capture storage. Captures remain
usable only until a subsequent search overwrites the same entry's storage.
The winning entry must be retained by the zgrep wrapper; returning whichever
entry happened to run last would return incorrect captures.

`Regex.expandMatch` and `expandMatchInto` exist, but their
`regexz/src/regex/substitution.zig` implements a richer PCRE/Perl grammar. It
recognizes backslash references, `$&`, angle names and case transforms; unknown
references can error, and unbraced named syntax differs. Directly calling it
would violate the verified RG16 grammar. Reuse capture storage and lookup,
with a small ripgrep-template adapter local to zgrep's printer layer.

A bounded implementation can proceed with these interfaces:

1. Add `Matcher.findCaptures(input, from) !?CaptureMatch`, retaining the winning
   pattern index and original Span. Expose borrowed `group(index)` and
   `namedGroup(name)` views, valid until the next Matcher search. Preserve
   earliest-start and pattern-order ties. Keep `find` available for existing
   callers. Build global group offsets and the named-group map across entries
   once, including duplicate-name validation.
2. Add a printer-level `Replacement` owning the template/tokens, with
   `appendExpanded(writer, input, CaptureMatch)` using the exact scanner above.
   Missing captures append nothing. A shared accepted-match iterator should
   reuse current empty-match suppression instead of duplicating it in JSON and
   standard printers.
3. For a selected line/group, build a reusable replacement buffer and spans
   into that transformed buffer. Retain original spans for JSON. Standard
   output uses transformed spans for only-matching prelude positions; JSON
   keeps original lines/spans and adds each expanded replacement independently.
4. Add a separate JSON sink with lazy begin, `emit(Event)`, and explicit
   `finish(search_stats, elapsed)`; aggregate final summary in the CLI.
   Serialize to a reusable record buffer or otherwise count actual serialized
   record bytes before end. Reuse `std.json`, UTF-8 validation and
   `std.base64.standard`; no new codec dependency is needed.
5. Preserve the existing full decoded input path for `-U`. JSON grouping and
   capture rediscovery need complete matches, not the current clamped per-line
   first Span. The existing `MultiCursor` already computes Group boundaries;
   expose/reuse those boundaries or let the multi-line printer rediscover them
   from the existing full input. Do not infer crossing matches from adjacent
   line events. Keep full haystack context for look-around, restricting accepted
   starts to the printed region; the reference's contextual helper uses a
   128-byte look-ahead optimization with a full-buffer fallback.

Current [Event and Stats](../src/search/types.zig) have sufficient line bytes,
line numbers, offsets, binary notifications and match counts to start the sink.
They lack begin/end lifecycle, all submatches/captures, and explicit multi-line
group metadata. Current Stats also lacks searches, searches_with_match,
serialized bytes_printed and elapsed durations. Invert `Stats.matches` currently
counts selected nonmatching lines; JSON needs zero original submatches instead.
Use printer-derived match counts for JSON, and enable full counting for quiet
JSON, whose sink emits no match records.

Current [CLI options](../src/cli/options.zig) have no JSON mode or replacement
option, and [standard Printer](../src/cli/printer.zig) writes borrowed source
bytes directly. These are the output gaps; the existing encoding/search engine
is reusable. Quiet JSON must retain full statistics and summary rather than the
current ordinary quiet path's immediate return after its first selected file.

## Suggested first gates

Use the verified fixtures above for structured JSON comparisons, removing only
`stats.elapsed` and `data.elapsed_total` before equality. Keep every other field,
record order, base64 choice, byte offset, counter and exit status. Separately
assert that each end `bytes_printed` equals actual preceding record bytes.
Never normalize counters or discard submatches to make a fixture pass.

The initial set should cover basic/context/no-match/empty input, `-N`, JSON
`-o`, invert context, multi-line crossing and separate groups, replacement fields,
bad line bytes, bad path bytes, BOM transcoding, binary finish, missing root plus
valid root, quiet JSON, and ordered mode switches. Standard replacement gates
should cover the grammar table, optional/unmatched captures, global `-e`
numbering, duplicate names, empty endpoints, changed-length offset prefixes,
invert context, and actual-LF multi-line replacement. A real mid-read failure
and non-Unix path encoding remain unverified integration cases.
