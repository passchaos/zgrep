//! Ordered, leftmost-first regex and literal matching.
const std = @import("std");
const regexz = @import("regexz");
const unicode = regexz.model.unicode;
const Literal = @import("literal.zig").Literal;
const LiteralSet = @import("literal.zig").LiteralSet;
const capture_mod = @import("regex/captures.zig");
const names_mod = @import("regex/names.zig");
const unicode_flags = @import("regex/unicode_flags.zig");
const rust_syntax = @import("regex/rust_syntax.zig");
const metadata = @import("regex/metadata.zig");
const bridge_mod = @import("regex/bridge.zig");
const CancellationToken = @import("search/types.zig").CancellationToken;
test {
    _ = @import("regex/word_byte_tests.zig");
    _ = rust_syntax;
    _ = @import("regex/flag_tests.zig");
    _ = @import("regex/bridge_flag_tests.zig");
    _ = @import("regex/rust_limits_tests.zig");
    _ = bridge_mod;
}

pub const Options = struct {
    fixed_strings: bool = false,
    case_insensitive: bool = false,
    smart_case: bool = false,
    word: bool = false,
    whole_line: bool = false,
    unicode: bool = true,
    multiline: bool = false,
    dotall: bool = false,
    crlf: bool = false,
    terminator: u8 = '\n',
    /// An ASCII byte forbidden as a literal/singleton consuming atom. This
    /// remains active in multiline mode and is independent of terminators.
    banned_byte: ?u8 = null,
};

pub const Span = capture_mod.Span;
pub const CaptureMatch = capture_mod.CaptureMatch;

// Rust regex's Unicode word class. In particular, other numbers are not
// word characters, while Join_Control and Other_Alphabetic are included.
const word_contents = "\\p{Alphabetic}\\p{M}\\p{Nd}\\p{Pc}\\x{200c}\\x{200d}";
const word_class = "[" ++ word_contents ++ "]";
const nonword_class = "[^" ++ word_contents ++ "]";

const Regular = struct {
    regex: regexz.Regex,
    captures: regexz.Captures,
    group_offset: usize = 0,
    allows_byte_matches: bool = false,
    byte_mask: ?[4]u64 = null,
    metadata_instruction_limit: usize = std.math.maxInt(usize),
    /// Instructions reached by the main program, excluding lookaround
    /// children. Owned separately from regexz's compiled arena.
    metadata_main: ?[]bool = null,
    source_anchor: bool = false,
    source_crlf_anchor: bool = false,
    source_absolute_anchor: bool = false,
    source_assertion: bool = false,
    has_required_literal: bool = false,
    /// A literal compiled for Unicode folding still has no line assertions.
    source_literal: ?[]u8 = null,
    /// Fixed body used only for span discovery. Captures replay this regex.
    scan_literal: ?Literal = null,
    /// Owns both the alternative bytes and their LiteralSet descriptors.
    scan_alternatives: ?*LiteralSet = null,

    fn deinit(self: *Regular, allocator: std.mem.Allocator) void {
        self.captures.deinit(allocator);
        self.regex.deinit();
        if (self.metadata_main) |main| allocator.free(main);
        if (self.source_literal) |bytes| allocator.free(bytes);
        if (self.scan_literal) |*literal| literal.deinit();
        if (self.scan_alternatives) |set| {
            for (set.needles) |needle| allocator.free(needle);
            set.deinit();
            allocator.destroy(set);
        }
    }
};
const Entry = union(enum) {
    literal: Literal,
    regular: Regular,

    fn deinit(self: *Entry, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .literal => |*value| value.deinit(),
            .regular => |*value| {
                value.deinit(allocator);
            },
        }
    }
};

pub const Matcher = struct {
    allocator: std.mem.Allocator,
    options: Options,
    entries: []Entry,
    word_set: ?regexz.model.Set = null,
    explicit_capture_count: usize = 0,
    capture_names: []const capture_mod.Name = &.{},
    literal_set: ?*LiteralSet = null,
    scan_regular: ?*Regular = null,
    scan_literal_set: ?*LiteralSet = null,
    /// Literal-prefix candidates for regular patterns whose full scan would
    /// exceed the combined DFA's choice width.
    prefix_set: ?*LiteralSet = null,
    prefix_entries: []usize = &.{},
    scan_set_entry_aligned: bool = false,
    scan_set_byte_mode: ?bool = null,
    line_match_reusable: bool = true,

    /// Patterns are copied or compiled; their input storage may be released.
    /// No patterns means no matches. An empty pattern matches an empty span.
    pub fn init(allocator: std.mem.Allocator, patterns: []const []const u8, options: Options) !Matcher {
        if (options.terminator >= 128) return error.InvalidLineTerminator;
        if (options.banned_byte) |byte| {
            if (byte >= 128) return error.InvalidBannedByte;
        }
        var self: Matcher = .{ .allocator = allocator, .options = options, .entries = try allocator.alloc(Entry, patterns.len), .line_match_reusable = !options.word and !options.whole_line };
        var initialized: usize = 0;
        var names: std.ArrayList(capture_mod.Name) = .empty;
        errdefer names.deinit(allocator);
        errdefer {
            if (self.prefix_set) |set| {
                set.deinit();
                allocator.destroy(set);
            }
            allocator.free(self.prefix_entries);
            if (self.scan_literal_set) |set| {
                set.deinit();
                allocator.destroy(set);
            }
            if (self.scan_regular) |regular| {
                regular.deinit(allocator);
                allocator.destroy(regular);
            }
            if (self.literal_set) |set| {
                set.deinit();
                allocator.destroy(set);
            }
            for (self.entries[0..initialized]) |*entry| entry.deinit(allocator);
            allocator.free(self.entries);
            if (self.word_set) |set| allocator.free(set.ranges);
        }
        var insensitive = options.case_insensitive;
        if (!insensitive and options.smart_case) {
            insensitive = true;
            for (patterns) |pattern| {
                if (hasUppercase(pattern, options.fixed_strings)) {
                    insensitive = false;
                    break;
                }
            }
        }
        for (patterns, 0..) |pattern, index| {
            const inspected: rust_syntax.Inspection = if (options.fixed_strings) .{} else try rust_syntax.inspectWithCRLF(allocator, pattern, options.crlf);
            if (options.fixed_strings or plainLiteral(pattern)) {
                for (pattern) |byte| {
                    if (options.banned_byte) |banned| {
                        if (byte == banned) return error.BannedByteInPattern;
                    }
                    if (!options.multiline and metadata.lineBan(options).matches(byte)) return error.LineTerminatorInPattern;
                }
            }
            // Unicode folding can match an ASCII letter with a non-ASCII
            // rune (K with Kelvin sign), so it uses regexz rather than bytes.
            if ((options.fixed_strings or plainLiteral(pattern)) and (!insensitive or !options.unicode)) {
                self.entries[index] = .{ .literal = try Literal.init(allocator, pattern, insensitive) };
            } else {
                self.entries[index] = .{ .regular = try self.compileRegular(pattern, insensitive, inspected) };
            }
            initialized += 1;
            switch (self.entries[index]) {
                .literal => {},
                .regular => |*regular| {
                    if (regular.regex.program.linear_bytes) self.line_match_reusable = false;
                    for (regular.regex.program.instructions) |instruction| switch (instruction) {
                        .assertion, .native_assertion, .lookahead, .lookaround, .conditional_assert => self.line_match_reusable = false,
                        else => {},
                    };
                    regular.group_offset = self.explicit_capture_count;
                    self.explicit_capture_count = std.math.add(usize, self.explicit_capture_count, regular.regex.program.capture_count) catch return error.RegexLimitExceeded;
                    for (regular.regex.program.group_names) |name| {
                        try capture_mod.appendName(&names, allocator, .{
                            .name = name.name,
                            .index = regular.group_offset + name.index,
                            .pattern_index = index,
                        });
                    }
                },
            }
        }
        self.literal_set = try self.makeLiteralSet(insensitive and !options.unicode);
        self.scan_literal_set = try self.makeRegularLiteralSet();
        self.prefix_set = try self.makePrefixSet();
        // The combined alternation can exceed the search DFA's choice width;
        // prefix candidates verify each original regex instead.
        self.scan_regular = if (self.prefix_set == null) try self.makeScanRegular(patterns, insensitive) else null;
        self.capture_names = try names.toOwnedSlice(allocator);
        return self;
    }

    pub fn deinit(self: *Matcher) void {
        if (self.scan_literal_set) |set| {
            set.deinit();
            self.allocator.destroy(set);
        }
        if (self.scan_regular) |regular| {
            regular.deinit(self.allocator);
            self.allocator.destroy(regular);
        }
        if (self.prefix_set) |set| {
            set.deinit();
            self.allocator.destroy(set);
        }
        self.allocator.free(self.prefix_entries);
        if (self.literal_set) |set| {
            set.deinit();
            self.allocator.destroy(set);
        }
        self.allocator.free(self.capture_names);
        for (self.entries) |*entry| entry.deinit(self.allocator);
        self.allocator.free(self.entries);
        if (self.word_set) |set| self.allocator.free(set.ranges);
        self.* = undefined;
    }

    /// Returns the earliest span at or after `from`; equal starts retain
    /// pattern order. Calls are independent, including empty matches.
    pub fn find(self: *Matcher, input: []const u8, from: usize) !?Span {
        if (from > input.len) return null;
        if (self.literal_set) |set| {
            // A single pattern needs no joint candidate scan. Retain its
            // first/last-byte filter for both whole-input and short line calls.
            if (self.entries.len == 1) return self.findEntry(&self.entries[0], input, from);
            const found = self.findLiteralSet(set, input, from, true) orelse return null;
            return found.span;
        }
        if (self.scan_literal_set) |set| {
            const found = self.findLiteralSet(set, input, from, self.scan_set_entry_aligned) orelse return null;
            return found.span;
        }
        if (self.prefix_set) |set| return self.findPrefix(set, input, from);
        if (self.scan_regular) |regular| {
            var offset = from;
            while (offset <= input.len) {
                const match = try regular.regex.findFrom(self.allocator, input, offset, &regular.captures) orelse return null;
                const span = Span{ .start = match.start, .end = match.end };
                if (self.accepts(input, span, regular.allows_byte_matches)) return span;
                if (span.start == input.len) return null;
                offset = span.start + 1;
            }
            return null;
        }
        // grep regex exposes empty spans at every byte offset, even inside a
        // valid UTF-8 scalar; consuming atoms retain their Unicode behavior.
        const start = from;
        var best: ?Span = null;
        for (self.entries) |*entry| {
            const candidate = try self.findEntry(entry, input, start) orelse continue;
            if (best == null or candidate.start < best.?.start) best = candidate;
            if (candidate.start == start) break;
        }
        return best;
    }

    /// Search once per pattern and borrow the winning pattern's independent
    /// capture storage. Later pattern searches cannot overwrite that storage.
    /// The result's slots remain valid until the next search or deinit.
    pub fn findCaptures(self: *Matcher, input: []const u8, from: usize) !?CaptureMatch {
        if (from > input.len) return null;
        if (self.literal_set) |set| {
            const found = self.findLiteralSet(set, input, from, true) orelse return null;
            return .{ .span = found.span, .pattern_index = found.pattern_index, .input = input, .names = self.capture_names };
        }
        var best: ?Span = null;
        var pattern_index: usize = 0;
        if (self.scan_literal_set != null and self.scan_set_entry_aligned) {
            const found = self.findLiteralSet(self.scan_literal_set.?, input, from, true) orelse return null;
            best = found.span;
            pattern_index = found.pattern_index;
        } else {
            for (self.entries, 0..) |*entry, index| {
                const candidate = try self.findEntry(entry, input, from) orelse continue;
                if (best == null or candidate.start < best.?.start) {
                    best = candidate;
                    pattern_index = index;
                }
                if (candidate.start == from) break;
            }
        }
        const span = best orelse return null;
        var result: CaptureMatch = .{ .span = span, .pattern_index = pattern_index, .input = input, .names = self.capture_names };
        switch (self.entries[pattern_index]) {
            .literal => {},
            .regular => |*regular| {
                if (regular.scan_literal != null or regular.scan_alternatives != null) {
                    const replay = try regular.regex.findFrom(self.allocator, input, span.start, &regular.captures) orelse return error.InvalidRegex;
                    if (replay.start != span.start or replay.end != span.end) return error.InvalidRegex;
                }
                result.slots = regular.captures.slots;
                result.group_offset = regular.group_offset;
            },
        }
        return result;
    }

    /// Total explicit groups across patterns; group zero is not counted.
    pub fn captureCount(self: *const Matcher) usize {
        return self.explicit_capture_count;
    }

    pub fn groupIndex(self: *const Matcher, name: []const u8) ?usize {
        for (self.capture_names) |entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry.index;
        }
        return null;
    }

    /// Names use the same global numbering as CaptureMatch.group. Group zero
    /// and unnamed or out-of-range groups have no name.
    pub fn groupName(self: *const Matcher, global_index: usize) ?[]const u8 {
        for (self.capture_names) |entry| {
            if (entry.index == global_index) return entry.name;
        }
        return null;
    }

    /// Whether searching one buffer preserves searching its individual
    /// lines. Searchers can use this to skip lines without a literal match.
    pub fn canSearchWhole(self: *const Matcher, terminator: u8) bool {
        if (self.options.word or self.options.whole_line) return false;
        for (self.entries) |*entry| {
            switch (entry.*) {
                .literal => |value| if (!self.safeLiteral(value.needle, terminator)) return false,
                .regular => |value| {
                    if (value.source_literal orelse value.regex.program.literal orelse value.regex.program.caseless_literal) |literal| {
                        if (!self.safeLiteral(literal, terminator)) return false;
                    } else if (value.regex.program.literal_set orelse value.regex.program.caseless_literal_set) |literals| {
                        for (literals) |literal| if (!self.safeLiteral(literal, terminator)) return false;
                    } else if (value.regex.program.literal_prefix) |prefix| {
                        // Prefix candidates can scan the whole buffer when the
                        // prefix is line-safe and the program cannot consume a
                        // terminator; otherwise each line needs its own context.
                        if (!self.safeLiteral(prefix, terminator)) return false;
                        if (entryCanMatchTerminator(entry, terminator)) return false;
                    } else return false;
                },
            }
        }
        return true;
    }

    /// Whether a line's first match can be shifted into a prefixed buffer.
    /// Assertions may observe the added prefix, including inside a child
    /// program, so initialization conservatively disables reuse for them.
    pub fn canReuseLineMatch(self: *const Matcher) bool {
        return self.line_match_reusable;
    }

    /// Whether one pattern guarantees an empty match at every byte offset.
    /// Word/line boundaries and explicit notempty/longest modes need search.
    pub fn matchesEmptyEverywhere(self: *const Matcher) bool {
        if (self.entries.len != 1 or self.options.word or self.options.whole_line) return false;
        return switch (self.entries[0]) {
            .literal => |literal| literal.needle.len == 0,
            .regular => |regular| regular: {
                if (regular.regex.limits.longest or regular.regex.program.notempty or regular.regex.program.notempty_atstart) break :regular false;
                if (regular.scan_literal) |literal| if (literal.needle.len == 0) break :regular true;
                const plan = regular.regex.program.zero_width orelse break :regular false;
                for (plan.paths[0..plan.count]) |path| if (path.assertion_count == 0) break :regular true;
                break :regular false;
            },
        };
    }

    /// Count nonempty fixed matches without rebuilding per-match discovery
    /// contexts. Null means a variable or multi-pattern matcher. Cancellation
    /// returns the count reached so far, as ordinary occurrence iteration does.
    pub fn hasFixedCount(self: *const Matcher) bool {
        if (self.entries.len != 1) return false;
        return switch (self.entries[0]) {
            .literal => |literal| literal.needle.len != 0,
            .regular => |regular| if (regular.scan_literal) |literal| literal.needle.len != 0 else if (regular.scan_alternatives) |set| !set.empty else false,
        };
    }

    /// Count-only callers can skip capture/summary replay for this finite
    /// language. This does not broaden line-match reuse or source metadata.
    pub fn canCountFixedInLine(self: *const Matcher) bool {
        if (self.entries.len == 0) return false;
        for (self.entries) |entry| switch (entry) {
            .literal => {},
            .regular => |regular| {
                if (regular.source_assertion or regular.regex.program.notempty or regular.regex.program.notempty_atstart or regular.regex.limits.longest) return false;
                if (regular.scan_literal == null and regular.scan_alternatives == null) return false;
            },
        };
        return true;
    }

    pub fn countFixedOccurrences(self: *const Matcher, input: []const u8, start: usize, terminated: bool, token: ?*const CancellationToken) !?u64 {
        if (self.entries.len != 1) return null;
        if (self.entries[0] == .regular) {
            if (!self.canCountFixedInLine()) return null;
            if (self.entries[0].regular.scan_alternatives) |set| return self.countAlternatives(set, input, start, terminated, token, self.entries[0].regular.allows_byte_matches);
        }
        var byte_mode = false;
        const literal: *const Literal = switch (self.entries[0]) {
            .literal => |*value| value,
            .regular => |*regular| blk: {
                byte_mode = regular.allows_byte_matches;
                if (regular.scan_literal) |*value| break :blk value;
                return null;
            },
        };
        if (literal.needle.len == 0) return null;
        // Nonempty literals never add a match at EOF, for either termination.
        return literal.count(input, start, FixedCountContext{ .matcher = self, .input = input, .byte_mode = byte_mode, .token = token }, FixedCountContext.accept, FixedCountContext.canceled);
    }

    const FixedCountContext = struct {
        matcher: *const Matcher,
        input: []const u8,
        byte_mode: bool,
        token: ?*const CancellationToken,
        fn accept(context: @This(), span: Span) bool {
            return context.matcher.accepts(context.input, span, context.byte_mode);
        }
        fn canceled(context: @This()) bool {
            return if (context.token) |token| token.isCanceled() else false;
        }
    };

    fn findAlternatives(self: *const Matcher, set: *LiteralSet, input: []const u8, from: usize, byte_mode: bool) ?LiteralSet.Found {
        return set.find(input, from, FixedCountContext{ .matcher = self, .input = input, .byte_mode = byte_mode, .token = null }, FixedCountContext.accept);
    }

    fn countAlternatives(self: *const Matcher, set: *LiteralSet, input: []const u8, start: usize, terminated: bool, token: ?*const CancellationToken, byte_mode: bool) u64 {
        if (start > input.len) return 0;
        var from = start;
        var count: u64 = 0;
        var previous: ?Span = null;
        while (previous == null or from < input.len or (terminated and from == input.len)) {
            if (token) |cancel| if (cancel.isCanceled()) break;
            const span = (self.findAlternatives(set, input, from, byte_mode) orelse break).span;
            const adjacent_empty = if (previous) |last| span.start == span.end and last.start != last.end and last.end == span.start else false;
            if (!adjacent_empty) count += 1;
            previous = span;
            if (span.start == span.end) {
                if (span.end == input.len) break;
                from = span.end + 1;
            } else from = span.end;
        }
        return count;
    }

    pub const SingleSetRepeat = metadata.SetRepeat;

    pub fn singleSetRepeat(self: *const Matcher) ?SingleSetRepeat {
        if (self.entries.len != 1 or self.options.word or self.options.whole_line or self.entries[0] != .regular) return null;
        const regular = &self.entries[0].regular;
        if (regular.source_assertion or regular.regex.limits.longest or regular.regex.program.notempty or regular.regex.program.notempty_atstart) return null;
        return metadata.singleSetRepeat(regular.regex.program);
    }

    pub const LineMatchMode = enum { slow, candidate, confirmed };

    /// Choose how a searcher confirms a line without inspecting its input.
    /// Absolute LF anchors keep line-local behavior; Unicode whole words
    /// with mandatory literals can use candidate discovery before confirming.
    pub fn lineMatchMode(self: *const Matcher, terminator: u8, crlf: bool) LineMatchMode {
        if (self.options.terminator != terminator or self.options.crlf != crlf) return .slow;
        var required_literals = self.entries.len != 0;
        for (self.entries) |entry| switch (entry) {
            .literal => |literal| required_literals = required_literals and literal.needle.len >= 2,
            .regular => |regular| {
                if (terminator == '\n' and regular.source_absolute_anchor) return .slow;
                required_literals = required_literals and regular.has_required_literal;
            },
        };
        if (self.options.word and !self.options.whole_line and self.options.unicode and required_literals) return .candidate;
        return .confirmed;
    }

    fn safeLiteral(self: *const Matcher, literal: []const u8, terminator: u8) bool {
        return literal.len != 0 and std.mem.indexOfScalar(u8, literal, terminator) == null and
            !(self.options.crlf and terminator == '\n' and std.mem.indexOfScalar(u8, literal, '\r') != null);
    }

    /// Conservative metadata for dispatching multiline search. Source text
    /// and line anchors require LF context even beside ordinary consumers;
    /// generated word guards do not imply that requirement.
    pub fn canMatchTerminator(self: *const Matcher, terminator: u8) bool {
        // Whole-line configuration adds HIR line anchors even when the
        // pattern collection is empty. Keep their context like source anchors.
        if (self.options.whole_line and (terminator == '\n' or (self.options.crlf and terminator == '\r'))) return true;
        for (self.entries) |*entry| {
            if (entryCanMatchTerminator(entry, terminator)) return true;
        }
        return false;
    }

    fn entryCanMatchTerminator(entry: *const Entry, terminator: u8) bool {
        return switch (entry.*) {
            .literal => |literal| std.mem.indexOfScalar(u8, literal.needle, terminator) != null,
            .regular => |regular| {
                // Match Rust's non-matching-byte strategy metadata, while
                // keeping generated word guards distinct from source anchors.
                if ((terminator == '\n' and regular.source_anchor) or (terminator == '\r' and regular.source_crlf_anchor)) return true;
                if (regular.source_literal) |literal| {
                    if (literal.len == 0) return false;
                }
                if (regular.byte_mask) |mask| {
                    if (mask[terminator >> 6] & (@as(u64, 1) << @intCast(terminator & 63)) != 0) return true;
                }
                const instructions = regular.regex.program.instructions;
                for (instructions[0..@min(instructions.len, regular.metadata_instruction_limit)], 0..) |instruction, index| {
                    if (regular.metadata_main) |main| if (!main[index]) continue;
                    switch (instruction) {
                        .literal_byte => |literal| {
                            if (literal.value == terminator) return true;
                        },
                        .literal_rune => |literal| {
                            if (literal.value == terminator) return true;
                        },
                        .consume => |consume| {
                            if (consume.set.matches(terminator)) return true;
                        },
                        .star => |star| {
                            if (star.set.matches(terminator)) return true;
                        },
                        .byte => {
                            if (regular.byte_mask == null) return true;
                        },
                        .backref, .grapheme, .string_property, .call, .scan_substring => return true,
                        else => {},
                    }
                }
                return false;
            },
        };
    }

    pub fn multilineWithMatcher(self: *const Matcher, terminator: u8) bool {
        return self.options.multiline and self.canMatchTerminator(terminator);
    }

    fn findEntry(self: *Matcher, entry: *Entry, input: []const u8, from: usize) !?Span {
        var offset = from;
        while (offset <= input.len) {
            const span: Span = switch (entry.*) {
                .literal => |*value| blk: {
                    const at = value.find(input, offset) orelse return null;
                    break :blk .{ .start = at, .end = at + value.needle.len };
                },
                .regular => |*value| blk: {
                    if (value.scan_literal) |*literal| {
                        const at = literal.find(input, offset) orelse return null;
                        break :blk .{ .start = at, .end = at + literal.needle.len };
                    }
                    if (value.scan_alternatives) |set| return (self.findAlternatives(set, input, offset, value.allows_byte_matches) orelse return null).span;
                    const match = try value.regex.findFrom(self.allocator, input, offset, &value.captures) orelse return null;
                    break :blk .{ .start = match.start, .end = match.end };
                },
            };
            const byte_mode = switch (entry.*) {
                .literal => false,
                .regular => |regular| regular.allows_byte_matches,
            };
            if (self.accepts(input, span, byte_mode)) return span;
            if (span.start == input.len) return null;
            offset = span.start + 1;
        }
        return null;
    }

    fn accepts(self: *const Matcher, input: []const u8, span: Span, byte_mode: bool) bool {
        const boundaries = span.start == span.end or byte_mode or !self.options.unicode or (isBoundary(input, span.start) and isBoundary(input, span.end));
        const word = self.options.word and !self.options.whole_line;
        // Rust's reverse decoder inspects at most four preceding bytes. It
        // can decode a scalar before trailing continuation bytes; keep this
        // consistent with the VM wrapper instead of requiring an exact end.
        if (word and self.options.unicode) {
            if (span.start != 0 and runeBefore(input, span.start) == null) return false;
            if (span.end != input.len and runeAt(input, span.end) == null) return false;
        }
        const word_ok = !word or (!wordBefore(input, span.start, self.options.unicode) and !wordAt(input, span.end, self.options.unicode));
        const line_ok = !self.options.whole_line or (lineStart(input, span.start, self.options) and lineEnd(input, span.end, self.options));
        return boundaries and word_ok and line_ok;
    }

    const LiteralContext = struct {
        matcher: *const Matcher,
        input: []const u8,
        set: *const LiteralSet,
        entry_aligned: bool,
        uniform_byte_mode: ?bool,
        previous_start: ?usize = null,
        next_index: usize = 0,

        fn accept(context: *@This(), span: Span) bool {
            if (context.uniform_byte_mode) |byte_mode| return context.matcher.accepts(context.input, span, byte_mode);
            if (context.previous_start == null or context.previous_start.? != span.start) context.next_index = 0;
            context.previous_start = span.start;
            while (context.next_index < context.set.needles.len) {
                const index = context.next_index;
                context.next_index += 1;
                const needle = context.set.needles[index];
                if (needle.len != span.end - span.start) continue;
                const bytes = context.input[span.start..span.end];
                const equal = if (context.set.ascii_insensitive) std.ascii.eqlIgnoreCase(needle, bytes) else std.mem.eql(u8, needle, bytes);
                if (!equal) continue;
                const entry = context.matcher.entries[if (context.entry_aligned) index else 0];
                const byte_mode = if (entry == .regular) entry.regular.allows_byte_matches else false;
                return context.matcher.accepts(context.input, span, byte_mode);
            }
            return false;
        }
    };

    fn findLiteralSet(self: *const Matcher, set: *LiteralSet, input: []const u8, from: usize, entry_aligned: bool) ?LiteralSet.Found {
        const uniform_byte_mode: ?bool = if (!entry_aligned)
            (if (self.entries[0] == .regular) self.entries[0].regular.allows_byte_matches else false)
        else if (self.literal_set != null and self.literal_set.? == set)
            false
        else
            self.scan_set_byte_mode;
        var context: LiteralContext = .{ .matcher = self, .input = input, .set = set, .entry_aligned = entry_aligned, .uniform_byte_mode = uniform_byte_mode };
        return set.find(input, from, &context, LiteralContext.accept);
    }

    fn makeLiteralSet(self: *Matcher, insensitive: bool) !?*LiteralSet {
        if (self.entries.len < 2) return null;
        for (self.entries) |entry| if (entry != .literal) return null;
        const needles = try self.allocator.alloc([]const u8, self.entries.len);
        errdefer self.allocator.free(needles);
        for (self.entries, needles) |entry, *needle| needle.* = entry.literal.needle;
        const set = try self.allocator.create(LiteralSet);
        set.* = try LiteralSet.initOwned(self.allocator, needles, insensitive);
        return set;
    }

    /// A unified span-only scan avoids searching the same suffix once per
    /// regular pattern. Captures still use each original pattern's storage.
    fn makePrefixSet(self: *Matcher) !?*LiteralSet {
        if (self.entries.len < 1 or self.literal_set != null or self.scan_literal_set != null) return null;
        var indices: std.ArrayList(usize) = .empty;
        defer indices.deinit(self.allocator);
        var needles: std.ArrayList([]const u8) = .empty;
        defer needles.deinit(self.allocator);
        for (self.entries, 0..) |entry, index| switch (entry) {
            .literal => return null,
            .regular => |regular| {
                if (regular.regex.program.extended) return null;
                const prefix = regular.regex.program.literal_prefix orelse return null;
                if (prefix.len < 2) return null;
                try indices.append(self.allocator, index);
                try needles.append(self.allocator, prefix);
            },
        };
        var set = try LiteralSet.init(self.allocator, needles.items, false);
        errdefer set.deinit();
        const entries = try indices.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(entries);
        const result = try self.allocator.create(LiteralSet);
        result.* = set;
        self.prefix_entries = entries;
        return result;
    }

    const PrefixContext = struct {
        matcher: *Matcher,
        input: []const u8,
        span: ?Span = null,

        fn accept(context: *@This(), prefix: Span, index: usize) bool {
            const entry = &context.matcher.entries[context.matcher.prefix_entries[index]];
            const regular = &entry.regular;
            const found = (regular.regex.findFrom(context.matcher.allocator, context.input, prefix.start, &regular.captures) catch return false) orelse return false;
            if (found.start != prefix.start) return false;
            const span = Span{ .start = found.start, .end = found.end };
            if (!context.matcher.accepts(context.input, span, regular.allows_byte_matches)) return false;
            context.span = span;
            return true;
        }
    };

    fn findPrefix(self: *Matcher, set: *LiteralSet, input: []const u8, from: usize) !?Span {
        var context: PrefixContext = .{ .matcher = self, .input = input };
        _ = set.findIndexed(input, from, &context, PrefixContext.accept) orelse return null;
        return context.span;
    }

    fn makeScanRegular(self: *Matcher, patterns: []const []const u8, insensitive: bool) !?*Regular {
        if (self.entries.len < 2 or self.literal_set != null or self.scan_set_entry_aligned) return null;
        for (self.entries) |entry| switch (entry) {
            .literal => {},
            .regular => |value| if (value.regex.program.extended and value.source_literal == null) return null,
        };
        var source: std.ArrayList(u8) = .empty;
        defer source.deinit(self.allocator);
        var inspected: rust_syntax.Inspection = .{};
        for (self.entries) |entry| if (entry == .regular) {
            inspected.has_anchors = inspected.has_anchors or entry.regular.source_anchor;
            inspected.has_crlf_anchors = inspected.has_crlf_anchors or entry.regular.source_crlf_anchor;
            inspected.has_absolute_anchors = inspected.has_absolute_anchors or entry.regular.source_absolute_anchor;
        };
        for (patterns, 0..) |pattern, index| {
            if (index != 0) try source.append(self.allocator, '|');
            try source.appendSlice(self.allocator, "(?:");
            if (self.options.fixed_strings) {
                const escaped = try regexz.escape(self.allocator, pattern);
                defer self.allocator.free(escaped);
                try source.appendSlice(self.allocator, escaped);
            } else try source.appendSlice(self.allocator, pattern);
            try source.append(self.allocator, ')');
        }
        const fixed = self.options.fixed_strings;
        self.options.fixed_strings = false;
        defer self.options.fixed_strings = fixed;
        var regular = self.compileRegular(source.items, insensitive, inspected) catch |err| switch (err) {
            error.InvalidRegex, error.RegexLimitExceeded, error.UnsupportedRegexFeature, error.LineTerminatorInPattern, error.BannedByteInPattern => return null,
            else => return err,
        };
        errdefer regular.deinit(self.allocator);
        const result = try self.allocator.create(Regular);
        result.* = regular;
        return result;
    }

    fn makeRegularLiteralSet(self: *Matcher) !?*LiteralSet {
        if (self.literal_set == null and self.entries.len > 1) fixed: {
            for (self.entries) |entry| switch (entry) {
                .literal => |literal| if (literal.ascii_insensitive) break :fixed,
                .regular => |regular| if (regular.scan_literal == null) break :fixed,
            };
            const needles = try self.allocator.alloc([]const u8, self.entries.len);
            errdefer self.allocator.free(needles);
            for (self.entries, needles) |entry, *needle| needle.* = switch (entry) {
                .literal => |literal| literal.needle,
                .regular => |regular| regular.scan_literal.?.needle,
            };
            const result = try self.allocator.create(LiteralSet);
            result.* = try LiteralSet.initOwned(self.allocator, needles, false);
            self.scan_set_entry_aligned = true;
            const first_byte_mode = if (self.entries[0] == .regular) self.entries[0].regular.allows_byte_matches else false;
            var uniform = true;
            for (self.entries) |entry| {
                const byte_mode = if (entry == .regular) entry.regular.allows_byte_matches else false;
                uniform = uniform and byte_mode == first_byte_mode;
            }
            self.scan_set_byte_mode = if (uniform) first_byte_mode else null;
            return result;
        }
        if (self.entries.len != 1 or self.entries[0] != .regular) return null;
        if (self.entries[0].regular.scan_literal != null or self.entries[0].regular.scan_alternatives != null) return null;
        const program = self.entries[0].regular.regex.program;
        if (program.extended) return null;
        const literals = program.literal_set orelse program.caseless_literal_set orelse return null;
        var value = try LiteralSet.init(self.allocator, literals, program.literal_set == null);
        errdefer value.deinit();
        const result = try self.allocator.create(LiteralSet);
        result.* = value;
        return result;
    }

    /// Query-local positions for an immutable input. Independent find/capture
    /// calls remain stateless; a cursor must not outlive or mutate its input.
    pub const LiteralCursor = struct {
        matcher: *Matcher,
        input: []const u8,
        positions: [16]?Span = @splat(null),
        known: [16]bool = @splat(false),
        previous_from: usize = 0,
        regular_set: ?*LiteralSet = null,

        pub fn next(self: *LiteralCursor, from: usize) !?Span {
            if (from > self.input.len) return null;
            if (from < self.previous_from) @memset(&self.known, false);
            self.previous_from = from;
            var best: ?Span = null;
            const count = if (self.regular_set) |set| set.needles.len else self.matcher.entries.len;
            for (0..count) |index| {
                if (!self.known[index] or (self.positions[index] != null and self.positions[index].?.start < from)) {
                    self.positions[index] = if (self.regular_set) |set|
                        (if (self.matcher.scan_set_entry_aligned)
                            try self.matcher.findEntry(&self.matcher.entries[index], self.input, from)
                        else
                            self.findLiteral(set.needles[index], from, self.matcher.entries[0].regular.allows_byte_matches))
                    else
                        try self.matcher.findEntry(&self.matcher.entries[index], self.input, from);
                    self.known[index] = true;
                }
                const span = self.positions[index] orelse continue;
                if (best == null or span.start < best.?.start) best = span;
                if (span.start == from) break;
            }
            return best;
        }

        fn findLiteral(self: *const LiteralCursor, needle: []const u8, from: usize, byte_mode: bool) ?Span {
            if (needle.len == 0) {
                var at = from;
                while (at <= self.input.len) : (at += 1) {
                    const span: Span = .{ .start = at, .end = at };
                    if (self.matcher.accepts(self.input, span, byte_mode)) return span;
                }
                return null;
            }
            var cursor = from;
            while (std.mem.indexOfScalarPos(u8, self.input, cursor, needle[0])) |at| {
                if (needle.len <= self.input.len - at and std.mem.eql(u8, needle, self.input[at..][0..needle.len])) {
                    const span = Span{ .start = at, .end = at + needle.len };
                    if (self.matcher.accepts(self.input, span, byte_mode)) return span;
                }
                cursor = at + 1;
            }
            return null;
        }
    };

    pub fn literalCursor(self: *Matcher, input: []const u8) ?LiteralCursor {
        if (self.scan_literal_set) |set| {
            if (!set.ascii_insensitive and set.needles.len <= 16) return .{ .matcher = self, .input = input, .regular_set = set };
        }
        if (self.entries.len == 1 and self.entries[0] == .regular and self.entries[0].regular.scan_literal != null) return .{ .matcher = self, .input = input };
        if (self.entries.len == 1 and self.entries[0] == .regular) {
            if (self.entries[0].regular.scan_alternatives) |set| return .{ .matcher = self, .input = input, .regular_set = set };
        }
        // Two patterns benefit from remembering a permanently absent
        // competitor. Larger sets use the joint LiteralSet scan, because
        // per-entry cursors rescan every pattern's suffix.
        if (self.literal_set == null or self.entries.len == 1 or self.entries.len > 2) return null;
        return .{ .matcher = self, .input = input };
    }

    fn compileRegular(self: *Matcher, pattern: []const u8, insensitive: bool, inspected: rust_syntax.Inspection) !Regular {
        const escaped = if (self.options.fixed_strings) try regexz.escape(self.allocator, pattern) else null;
        defer if (escaped) |bytes| self.allocator.free(bytes);
        var mapped_names = try names_mod.lower(self.allocator, escaped orelse pattern);
        defer mapped_names.deinit(self.allocator);
        var lowered = try unicode_flags.lowerBridged(self.allocator, mapped_names.source, .{
            .unicode = self.options.unicode,
            .insensitive = insensitive,
            .dotall = self.options.dotall,
            .crlf = self.options.crlf,
            .multiline = true,
            .terminator = if (self.options.multiline) '\n' else self.options.terminator,
        });
        defer lowered.deinit(self.allocator);
        const native = lowered.byte_mode or lowered.atoms.len != 0 or self.options.word or self.options.whole_line;
        var source = try bridge_mod.init(self.allocator, lowered, .{
            .insensitive = insensitive,
            .word = self.options.word,
            .whole_line = self.options.whole_line,
            .unicode = self.options.unicode,
            .crlf = self.options.crlf,
            .terminator = if (self.options.multiline) '\n' else self.options.terminator,
        });
        defer source.deinit(self.allocator);
        const ban = metadata.lineBan(self.options);
        const config: regexz.source_bridge.Config = .{
            .line_ban = if (self.options.multiline) null else .{ .first = ban.first, .second = ban.second },
            .banned_byte = self.options.banned_byte,
        };
        const limits = bridge_mod.compileLimits(native);
        var regex = if (native)
            try regexz.Regex.initBridged(self.allocator, source.bridge(config), limits)
        else
            try regexz.Regex.init(self.allocator, source.bytes, limits);
        errdefer regex.deinit();
        if (native and (!regex.program.linear_bytes or regex.program.extended)) return error.UnsupportedRegexFeature;
        try mapped_names.restore(&regex);
        const metadata_limit = regex.program.instructions.len;
        const metadata_main = if (!native and regex.program.extended) try metadata.mainInstructions(self.allocator, regex.program) else null;
        errdefer if (metadata_main) |main| self.allocator.free(main);
        if (!native) {
            if (self.options.banned_byte) |byte| try metadata.checkBannedByte(self.allocator, regex.program, metadata_main, byte);
            if (!self.options.multiline) {
                try metadata.checkLineTerminator(self.allocator, regex.program, metadata_main, self.options);
                try metadata.stripLineTerminator(&regex, metadata_main, metadata_limit, self.options);
            }
            if (regex.program.ucp_word != null) {
                if (self.word_set == null) self.word_set = try makeWordSet(self.allocator);
                regex.program.ucp_word = self.word_set;
            }
        } else std.debug.assert(regex.program.ucp_word == null);
        const has_required_literal = metadata.hasRequiredLiteral(regex.program, false) or
            ((self.options.word and !self.options.whole_line and self.options.unicode) and try metadata.hasRequiredLiteralPath(self.allocator, regex.program));
        const source_literal = if (self.options.fixed_strings or plainLiteral(pattern)) try self.allocator.dupe(u8, pattern) else null;
        errdefer if (source_literal) |bytes| self.allocator.free(bytes);
        var source_assertion = false;
        for (lowered.atoms) |atom| if (atom.atom == .assertion) {
            source_assertion = true;
            break;
        };
        const fixed = if (!source_assertion) try metadata.fixedBody(self.allocator, regex.program, self.options.word or self.options.whole_line) else null;
        defer if (fixed) |bytes| self.allocator.free(bytes);
        var scan_literal: ?Literal = if (fixed) |bytes| try Literal.init(self.allocator, bytes, false) else null;
        errdefer if (scan_literal) |*literal| literal.deinit();
        const alternatives = if (scan_literal == null and !source_assertion) try metadata.fixedAlternatives(self.allocator, regex.program, self.options.word or self.options.whole_line) else null;
        errdefer if (alternatives) |owned| owned.deinit(self.allocator);
        const scan_alternatives = if (alternatives) |owned| blk: {
            const set = try self.allocator.create(LiteralSet);
            set.* = try LiteralSet.initOwned(self.allocator, owned.items, false);
            break :blk set;
        } else null;
        errdefer if (scan_alternatives) |set| self.allocator.destroy(set);
        const captures = try regexz.Captures.init(self.allocator, regex.program);
        return .{
            .regex = regex,
            .captures = captures,
            .source_literal = source_literal,
            .scan_literal = scan_literal,
            .scan_alternatives = scan_alternatives,
            .allows_byte_matches = lowered.byte_mode,
            .metadata_instruction_limit = metadata_limit,
            .metadata_main = metadata_main,
            .source_anchor = inspected.has_anchors,
            .source_crlf_anchor = inspected.has_crlf_anchors,
            .source_absolute_anchor = inspected.has_absolute_anchors,
            .source_assertion = source_assertion,
            .has_required_literal = has_required_literal,
        };
    }
};

fn plainLiteral(pattern: []const u8) bool {
    return std.mem.indexOfAny(u8, pattern, "\\.+*?()|[]{}^$") == null;
}

test "literal set matcher preserves boundary ties global winner and mutable input reuse" {
    var words = try Matcher.init(std.testing.allocator, &.{ "a", "ab", "missing" }, .{ .word = true });
    defer words.deinit();
    const match = (try words.findCaptures("ab a", 0)).?;
    try std.testing.expectEqual(@as(usize, 1), match.pattern_index);
    try std.testing.expectEqualStrings("ab", match.group(0).?);
    try std.testing.expectEqual(Span{ .start = 3, .end = 4 }, (try words.find("ab a", 3)).?);
    var empty = try Matcher.init(std.testing.allocator, &.{ "missing", "", "a" }, .{});
    defer empty.deinit();
    try std.testing.expectEqual(@as(usize, 1), (try empty.findCaptures("a", 0)).?.pattern_index);
    var mutable: [2]u8 = .{ 'a', 'b' };
    var literals = try Matcher.init(std.testing.allocator, &.{ "missing", "ab", "cd" }, .{});
    defer literals.deinit();
    try std.testing.expectEqual(@as(usize, 1), (try literals.findCaptures(&mutable, 0)).?.pattern_index);
    mutable = .{ 'c', 'd' };
    try std.testing.expectEqual(@as(usize, 2), (try literals.findCaptures(&mutable, 0)).?.pattern_index);
}

fn literalSetAllocationScenario(allocator: std.mem.Allocator) !void {
    var matcher = try Matcher.init(allocator, &.{ "missing", "ab", "a" }, .{ .word = true });
    defer matcher.deinit();
    try std.testing.expectEqual(@as(usize, 1), (try matcher.findCaptures("ab", 0)).?.pattern_index);
}

test "literal set matcher frees descriptors and entries on every allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, literalSetAllocationScenario, .{});
}

test "unified Unicode literal scanning preserves original capture winners and scoped flags" {
    var folded = try Matcher.init(std.testing.allocator, &.{ "élan", "σ", "k" }, .{ .fixed_strings = true, .case_insensitive = true });
    defer folded.deinit();
    const input = "ÉLAN Σ K";
    try std.testing.expectEqual(Span{ .start = 0, .end = 5 }, (try folded.find(input, 0)).?);
    try std.testing.expectEqual(Span{ .start = 6, .end = 8 }, (try folded.find(input, 5)).?);
    try std.testing.expectEqual(Span{ .start = 9, .end = 12 }, (try folded.find(input, 8)).?);
    const captured = (try folded.findCaptures(input, 8)).?;
    try std.testing.expectEqual(@as(usize, 2), captured.pattern_index);
    try std.testing.expectEqualStrings("K", captured.group(0).?);
    var scoped = try Matcher.init(std.testing.allocator, &.{ "(?i)a", "B" }, .{});
    defer scoped.deinit();
    try std.testing.expectEqual(Span{ .start = 0, .end = 1 }, (try scoped.find("A", 0)).?);
    try std.testing.expect((try scoped.find("b", 0)) == null);
}

test "whole-input metadata accepts literal alternations and keeps assertions and empty branches local" {
    var alternation = try Matcher.init(std.testing.allocator, &.{"猫|café"}, .{});
    defer alternation.deinit();
    try std.testing.expect(alternation.canSearchWhole('\n'));
    var captured = try Matcher.init(std.testing.allocator, &.{"(alpha)"}, .{});
    defer captured.deinit();
    try std.testing.expect(captured.canSearchWhole('\n'));
    for ([_][]const u8{ "^alpha|beta", "alpha|", "a$", "(?m:^a)" }) |pattern| {
        var anchored = try Matcher.init(std.testing.allocator, &.{pattern}, .{});
        defer anchored.deinit();
        try std.testing.expect(!anchored.canSearchWhole('\n'));
    }
}

test "Unicode whole words reject malformed neighbours and interior empty positions" {
    var word = try Matcher.init(std.testing.allocator, &.{"a"}, .{ .word = true });
    defer word.deinit();
    for ([_][]const u8{ "a\xff", "\xffa", "a\x80", "\x80a" }) |input| try std.testing.expect((try word.find(input, 0)) == null);
    var empty = try Matcher.init(std.testing.allocator, &.{ "missing", "" }, .{ .word = true });
    defer empty.deinit();
    try std.testing.expect((try empty.find("猫", 0)) == null);
    try std.testing.expectEqual(Span{ .start = 4, .end = 4 }, (try empty.find("猫  猫", 0)).?);
    var bytes = try Matcher.init(std.testing.allocator, &.{ "missing", "a" }, .{ .word = true, .unicode = false });
    defer bytes.deinit();
    try std.testing.expectEqual(Span{ .start = 0, .end = 1 }, (try bytes.find("a\xff", 0)).?);
}

fn regexLiteralSetAllocationScenario(allocator: std.mem.Allocator) !void {
    var matcher = try Matcher.init(allocator, &.{"(?P<x>alpha)|(?P<y>beta)"}, .{});
    defer matcher.deinit();
    try std.testing.expectEqual(Span{ .start = 0, .end = 4 }, (try matcher.find("beta", 0)).?);
    const capture = (try matcher.findCaptures("beta", 0)).?;
    try std.testing.expect(capture.group(1) == null);
    try std.testing.expectEqualStrings("beta", capture.namedGroup("y").?);
}

test "compiled literal alternation scans preserve captures and clean up every allocation" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, regexLiteralSetAllocationScenario, .{});
    var matcher = try Matcher.init(std.testing.allocator, &.{"(a)|(bb)"}, .{});
    defer matcher.deinit();
    try std.testing.expectEqual(Span{ .start = 2, .end = 4 }, (try matcher.find("a bb", 1)).?);
    const capture = (try matcher.findCaptures("a bb", 1)).?;
    try std.testing.expect(capture.group(1) == null);
    try std.testing.expectEqualStrings("bb", capture.group(2).?);
}

test "literal cursors cache a two-pattern competitor while larger sets use the joint scan" {
    var matcher = try Matcher.init(std.testing.allocator, &.{ "missing", "needle" }, .{});
    defer matcher.deinit();
    const input = "token\nneedle token\n";
    var cursor = matcher.literalCursor(input).?;
    for ([_]usize{ 0, 5, 6, 12, 13, 18, 19, 0, 6 }) |from|
        try std.testing.expectEqualDeep(try matcher.find(input, from), try cursor.next(from));
    var larger = try Matcher.init(std.testing.allocator, &.{ "missing", "needle", "token" }, .{});
    defer larger.deinit();
    try std.testing.expect(larger.literalCursor(input) == null);
    var regular = try Matcher.init(std.testing.allocator, &.{"猫|café"}, .{});
    defer regular.deinit();
    const unicode_input = "猫 café\nnone\n猫\n";
    var unicode_cursor = regular.literalCursor(unicode_input).?;
    for (0..unicode_input.len + 2) |from|
        try std.testing.expectEqual(try regular.find(unicode_input, from), try unicode_cursor.next(from));
    try std.testing.expectEqual(try regular.find(unicode_input, 0), try unicode_cursor.next(0));
}

fn makeWordSet(allocator: std.mem.Allocator) !regexz.model.Set {
    var regex = try regexz.Regex.init(allocator, word_class, .{});
    defer regex.deinit();
    for (regex.program.instructions) |instruction| switch (instruction) {
        .consume => |consume| {
            var set = consume.set;
            set.ranges = try allocator.dupe(regexz.model.Range, set.ranges);
            return set;
        },
        else => {},
    };
    return error.UnsupportedRegexFeature;
}

const Rune = struct { value: u21, len: usize };
fn runeAt(input: []const u8, at: usize) ?Rune {
    if (at >= input.len) return null;
    const len = std.unicode.utf8ByteSequenceLength(input[at]) catch return null;
    if (len > input.len - at) return null;
    return .{ .value = std.unicode.utf8Decode(input[at..][0..len]) catch return null, .len = len };
}

fn runeBefore(input: []const u8, at: usize) ?Rune {
    if (at == 0) return null;
    var start = at - 1;
    const limit = at -| 4;
    while (start > limit and input[start] & 0xc0 == 0x80) start -= 1;
    return runeAt(input[0..at], start);
}

fn isBoundary(input: []const u8, at: usize) bool {
    if (at == 0 or at == input.len or input[at] & 0xc0 != 0x80) return true;
    var back: usize = 1;
    while (back <= @min(at, 3)) : (back += 1) {
        if (runeAt(input, at - back)) |rune| {
            if (rune.len > back) return false;
        }
    }
    return true;
}

fn inProperty(property: anytype, rune: u21) bool {
    var first: usize = 0;
    var last = property.count;
    while (first < last) {
        const middle = first + (last - first) / 2;
        const range = property.range(middle);
        if (rune < range.first) last = middle else if (rune > range.last) first = middle + 1 else return true;
    }
    return false;
}

fn isWord(rune: u21, unicode_enabled: bool) bool {
    if (rune < 128) return std.ascii.isAlphanumeric(@intCast(rune)) or rune == '_';
    if (!unicode_enabled) return false;
    return rune == 0x200c or rune == 0x200d or
        inProperty(unicode.lookupProperty("Alphabetic").?, rune) or
        inProperty(unicode.lookup("M").?, rune) or
        inProperty(unicode.lookup("Nd").?, rune) or
        inProperty(unicode.lookup("Pc").?, rune);
}

fn wordBefore(input: []const u8, at: usize, unicode_enabled: bool) bool {
    if (!unicode_enabled) return at != 0 and isWord(input[at - 1], false);
    const rune = runeBefore(input, at) orelse return false;
    return isWord(rune.value, unicode_enabled);
}

fn wordAt(input: []const u8, at: usize, unicode_enabled: bool) bool {
    const rune = runeAt(input, at) orelse return false;
    return isWord(rune.value, unicode_enabled);
}

fn lineStart(input: []const u8, at: usize, options: Options) bool {
    if (at == 0) return true;
    if (!options.crlf) return input[at - 1] == (if (options.multiline) @as(u8, '\n') else options.terminator);
    if (input[at - 1] == '\n') return true;
    return input[at - 1] == '\r' and (at == input.len or input[at] != '\n');
}

fn lineEnd(input: []const u8, at: usize, options: Options) bool {
    if (at == input.len) return true;
    if (!options.crlf) return input[at] == (if (options.multiline) @as(u8, '\n') else options.terminator);
    return input[at] == '\r' or (input[at] == '\n' and (at == 0 or input[at - 1] != '\r'));
}

fn hasUppercase(pattern: []const u8, fixed: bool) bool {
    var at: usize = 0;
    var quoted = fixed;
    while (at < pattern.len) {
        if (!fixed and pattern[at] == '\\' and at + 1 < pattern.len) {
            const escape = pattern[at + 1];
            if (escape == 'Q') {
                quoted = true;
                at += 2;
                continue;
            }
            if (quoted and escape == 'E') {
                quoted = false;
                at += 2;
                continue;
            }
            if (!quoted) {
                at += 2;
                if (escape == 'x' or escape == 'u' or escape == 'U') {
                    if (escapedScalar(pattern, &at, escape)) |scalar| {
                        if (isUppercase(scalar)) return true;
                    }
                    continue;
                }
                // Property names and named backreferences are syntax.
                if (at < pattern.len and ((escape == 'p' or escape == 'P') and pattern[at] == '{' or
                    escape == 'k' and (pattern[at] == '<' or pattern[at] == '\'')))
                {
                    const close: u8 = switch (pattern[at]) {
                        '{' => '}',
                        '<' => '>',
                        else => '\'',
                    };
                    while (at < pattern.len and pattern[at] != close) at += 1;
                    if (at < pattern.len) at += 1;
                }
                continue;
            }
        }
        if (!fixed and !quoted and pattern[at] == '(' and pattern.len - at >= 3 and pattern[at + 1] == '?') {
            const kind = pattern[at + 2];
            if (kind == '#') {
                while (at < pattern.len and pattern[at] != ')') at += 1;
                if (at < pattern.len) at += 1;
                continue;
            }
            var name_start: ?usize = null;
            if (kind == 'P' and pattern.len - at >= 4 and pattern[at + 3] == '<') name_start = at + 4;
            if (kind == '<' and pattern.len - at >= 4 and pattern[at + 3] != '=' and pattern[at + 3] != '!') name_start = at + 3;
            if (name_start) |start| {
                at = start;
                while (at < pattern.len and pattern[at] != '>') at += 1;
                if (at < pattern.len) at += 1;
                continue;
            }
            if (std.mem.indexOfScalar(u8, "imsxUunJra-", kind) != null) {
                at += 2;
                while (at < pattern.len and std.mem.indexOfScalar(u8, "imsxUunJra-", pattern[at]) != null) at += 1;
                continue;
            }
        }
        const rune = runeAt(pattern, at) orelse {
            at += 1;
            continue;
        };
        if (isUppercase(rune.value)) return true;
        at += rune.len;
    }
    return false;
}

fn isUppercase(rune: u21) bool {
    return if (rune < 128) std.ascii.isUpper(@intCast(rune)) else inProperty(unicode.lookupProperty("Uppercase").?, rune);
}

fn escapedScalar(pattern: []const u8, at: *usize, escape: u8) ?u21 {
    const braced = at.* < pattern.len and pattern[at.*] == '{';
    if (braced) at.* += 1;
    const width: usize = switch (escape) {
        'x' => 2,
        'u' => 4,
        else => 8,
    };
    const start = at.*;
    while (at.* < pattern.len and (if (braced) pattern[at.*] != '}' else at.* - start < width)) at.* += 1;
    const bytes = pattern[start..at.*];
    if (braced) {
        if (at.* == pattern.len) return null;
        at.* += 1;
    } else if (bytes.len != width) return null;
    const value = std.fmt.parseInt(u21, bytes, 16) catch return null;
    return if (std.unicode.utf8ValidCodepoint(value)) value else null;
}

fn expectSpan(patterns: []const []const u8, options: Options, input: []const u8, from: usize, expected: ?Span) !void {
    var matcher = try Matcher.init(std.testing.allocator, patterns, options);
    defer matcher.deinit();
    try std.testing.expectEqualDeep(expected, try matcher.find(input, from));
}

test "regex syntax leftmost search and pattern order" {
    try expectSpan(&.{"a+"}, .{}, "baaa", 0, .{ .start = 1, .end = 4 });
    try expectSpan(&.{ "later", "early" }, .{}, "early later", 0, .{ .start = 0, .end = 5 });
    try expectSpan(&.{ "a", "aa" }, .{}, "aa", 0, .{ .start = 0, .end = 1 });
    try expectSpan(&.{ "aa", "a" }, .{}, "aa", 0, .{ .start = 0, .end = 2 });
    try expectSpan(&.{}, .{}, "anything", 0, null);
    try expectSpan(&.{"a+"}, .{}, "aaa", 4, null);
}

test "fixed strings automatic literal path and buffer eligibility" {
    try expectSpan(&.{"a+b"}, .{ .fixed_strings = true }, "xa+b", 0, .{ .start = 1, .end = 4 });
    var matcher = try Matcher.init(std.testing.allocator, &.{ "foo", "bar" }, .{});
    defer matcher.deinit();
    try std.testing.expect(matcher.canSearchWhole('\n'));
    var anchored = try Matcher.init(std.testing.allocator, &.{"foo"}, .{ .whole_line = true });
    defer anchored.deinit();
    try std.testing.expect(!anchored.canSearchWhole('\n'));
    var folded = try Matcher.init(std.testing.allocator, &.{"foo"}, .{ .case_insensitive = true });
    defer folded.deinit();
    try std.testing.expect(folded.canSearchWhole('\n'));
}

test "regular literal prefixes allow whole-buffer scans" {
    var digits = try Matcher.init(std.testing.allocator, &.{"needle[0-9]+"}, .{});
    defer digits.deinit();
    try std.testing.expect(digits.canSearchWhole('\n'));
    var space = try Matcher.init(std.testing.allocator, &.{"foo\\s+"}, .{});
    defer space.deinit();
    try std.testing.expect(!space.canSearchWhole('\n'));
    var start_anchor = try Matcher.init(std.testing.allocator, &.{"^foo"}, .{});
    defer start_anchor.deinit();
    try std.testing.expect(!start_anchor.canSearchWhole('\n'));
    var end_anchor = try Matcher.init(std.testing.allocator, &.{"foo$"}, .{});
    defer end_anchor.deinit();
    try std.testing.expect(!end_anchor.canSearchWhole('\n'));
}

test "Unicode classes match Rust word digits and whitespace" {
    try expectSpan(&.{"\\w+"}, .{}, "@猫\u{200c}३", 0, .{ .start = 1, .end = 10 });
    try expectSpan(&.{"\\w"}, .{}, "²", 0, null);
    try expectSpan(&.{"\\W+"}, .{}, "²!", 0, .{ .start = 0, .end = 3 });
    try expectSpan(&.{"[\\w]+"}, .{}, "猫\u{200d}", 0, .{ .start = 0, .end = 6 });
    try expectSpan(&.{"\\d+"}, .{}, "x٣४", 0, .{ .start = 1, .end = 6 });
    try expectSpan(&.{"\\s+"}, .{}, "x\u{a0}\u{2003}", 0, .{ .start = 1, .end = 6 });
    try expectSpan(&.{"\\b猫\\b"}, .{}, "猫\u{200c}", 0, null);
    try expectSpan(&.{"\\b猫\\b"}, .{}, "猫²", 0, .{ .start = 0, .end = 3 });
}

test "word matching checks surrounding characters and retries alternatives" {
    try expectSpan(&.{"@"}, .{ .word = true }, " @ ", 0, .{ .start = 1, .end = 2 });
    try expectSpan(&.{"@"}, .{ .word = true }, "a@ ", 0, null);
    try expectSpan(&.{"foo"}, .{ .word = true }, "éfoo foo", 0, .{ .start = 6, .end = 9 });
    try expectSpan(&.{"a|ab"}, .{ .word = true }, "ab", 0, .{ .start = 0, .end = 2 });
    try expectSpan(&.{"猫"}, .{ .word = true }, "猫\u{200d}", 0, null);
}

test "case insensitive folding and smart case across patterns" {
    try expectSpan(&.{"foo"}, .{ .smart_case = true }, "FOO", 0, .{ .start = 0, .end = 3 });
    try expectSpan(&.{ "foo", "Bar" }, .{ .smart_case = true }, "FOO", 0, null);
    try expectSpan(&.{"É"}, .{ .case_insensitive = true }, "é", 0, .{ .start = 0, .end = 2 });
    try expectSpan(&.{"k"}, .{ .fixed_strings = true, .case_insensitive = true }, "K", 0, .{ .start = 0, .end = 3 });
    try expectSpan(&.{"\\Sfoo"}, .{ .smart_case = true }, "xFOO", 0, .{ .start = 0, .end = 4 });
    try expectSpan(&.{"\\x46oo"}, .{ .smart_case = true }, "foo", 0, null);
    try expectSpan(&.{"(?P<NAME>foo)"}, .{ .smart_case = true }, "FOO", 0, .{ .start = 0, .end = 3 });
}

test "anchors always use lines strict dollar remains available and CRLF works" {
    try expectSpan(&.{"^foo"}, .{ .multiline = true }, "bar\nfoo\n", 0, .{ .start = 4, .end = 7 });
    try expectSpan(&.{"(?-m:a+$)"}, .{}, "aaa\n", 0, null);
    try expectSpan(&.{"foo|foobar"}, .{ .whole_line = true }, "foobar\n", 0, .{ .start = 0, .end = 6 });
    try expectSpan(&.{"foo"}, .{ .whole_line = true, .crlf = true }, "bar\r\nfoo\r\n", 0, .{ .start = 5, .end = 8 });
    try expectSpan(&.{"^foo$"}, .{ .crlf = true }, "bar\r\nfoo\r\n", 0, .{ .start = 5, .end = 8 });
    try expectSpan(&.{"^foo$"}, .{ .crlf = true }, "bar\nfoo\n", 0, .{ .start = 4, .end = 7 });
    try expectSpan(&.{"^foo$"}, .{ .crlf = true }, "bar\rfoo\r", 0, .{ .start = 4, .end = 7 });
    try expectSpan(&.{"foo"}, .{ .whole_line = true, .crlf = true }, "bar\rfoo\r", 0, .{ .start = 4, .end = 7 });
    try expectSpan(&.{"a.b"}, .{ .crlf = true, .multiline = true }, "a\rb", 0, null);
    try expectSpan(&.{"a.b"}, .{ .crlf = true, .dotall = true, .multiline = true }, "a\rb", 0, .{ .start = 0, .end = 3 });
}

test "Unicode dot rejects invalid UTF8 and empty spans use byte offsets" {
    try expectSpan(&.{"."}, .{}, "\xffé", 0, .{ .start = 1, .end = 3 });
    try expectSpan(&.{"."}, .{}, "\xff", 0, null);
    try expectSpan(&.{"."}, .{ .unicode = false }, "\xff", 0, .{ .start = 0, .end = 1 });
    try expectSpan(&.{""}, .{}, "éx", 1, .{ .start = 1, .end = 1 });
    try expectSpan(&.{"a*"}, .{}, "éx", 1, .{ .start = 1, .end = 1 });
    try expectSpan(&.{"a.b"}, .{}, "a\nb", 0, null);
    try expectSpan(&.{"a.b"}, .{ .dotall = true, .multiline = true }, "a\nb", 0, .{ .start = 0, .end = 3 });
}

test "invalid regex errors propagate with complete initialization cleanup" {
    try std.testing.expectError(error.InvalidRegex, Matcher.init(std.testing.allocator, &.{ "valid", "(" }, .{}));
}

test "literal line terminators require multiline mode after decoding" {
    for ([_][]const u8{
        "a\nb",  "a\\nb",     "a\\x0Ab", "a\\x{a}b", "a\\u000Ab", "a\\u{a}b", "a\\U0000000Ab",
        "[\\n]", "[^[^\\n]]", "\\n?",    "\\n|ab",   "\\n|a|ab",
    }) |pattern| {
        try std.testing.expectError(error.LineTerminatorInPattern, Matcher.init(std.testing.allocator, &.{pattern}, .{}));
    }
    try std.testing.expectError(error.LineTerminatorInPattern, Matcher.init(std.testing.allocator, &.{"a\nb"}, .{ .fixed_strings = true }));
    try expectSpan(&.{"a\nb"}, .{ .fixed_strings = true, .multiline = true }, "xa\nb", 0, .{ .start = 1, .end = 4 });
    try expectSpan(&.{"a\\u{a}b"}, .{ .multiline = true }, "a\nb", 0, .{ .start = 0, .end = 3 });
    try expectSpan(&.{"\\n{0}"}, .{}, "a", 0, .{ .start = 0, .end = 0 });
}

test "classes and complete single-character alternations may include a terminator" {
    for ([_][]const u8{ "[\\na]", "[\\s\\S]", "\\n|a", "(?:\\n)|(?:a)", "(\\n|a)", "(?:\\n|a)+" }) |pattern| {
        try expectSpan(&.{pattern}, .{}, "a", 0, .{ .start = 0, .end = 1 });
    }
    try expectSpan(&.{"[\\r\\n]"}, .{}, "\r", 0, .{ .start = 0, .end = 1 });
    try std.testing.expectError(error.LineTerminatorInPattern, Matcher.init(std.testing.allocator, &.{"[\\r\\n]"}, .{ .crlf = true }));
    try std.testing.expectError(error.LineTerminatorInPattern, Matcher.init(std.testing.allocator, &.{"a\\rb"}, .{ .crlf = true }));
    try expectSpan(&.{"[\\ra]"}, .{ .crlf = true }, "a", 0, .{ .start = 0, .end = 1 });
    try expectSpan(&.{"a\rb"}, .{}, "a\rb", 0, .{ .start = 0, .end = 3 });
}

test "NUL terminators ban literal NUL and configure line anchors" {
    try std.testing.expectError(error.LineTerminatorInPattern, Matcher.init(std.testing.allocator, &.{"a\\x00b"}, .{ .terminator = 0 }));
    try std.testing.expectError(error.LineTerminatorInPattern, Matcher.init(std.testing.allocator, &.{"[\\x00]"}, .{ .terminator = 0 }));
    try expectSpan(&.{"[\\x00a]"}, .{ .terminator = 0 }, "a", 0, .{ .start = 0, .end = 1 });
    try expectSpan(&.{"a\\nb"}, .{ .terminator = 0 }, "a\nb", 0, .{ .start = 0, .end = 3 });
    try expectSpan(&.{"^b$"}, .{ .terminator = 0 }, "a\x00b\x00", 0, .{ .start = 2, .end = 3 });
    try expectSpan(&.{"b"}, .{ .terminator = 0, .whole_line = true }, "a\x00b\x00", 0, .{ .start = 2, .end = 3 });
    try expectSpan(&.{"a\\x00b"}, .{ .terminator = 0, .multiline = true }, "a\x00b", 0, .{ .start = 0, .end = 3 });
}

test "banned binary bytes reject literals and singleton classes in every mode" {
    for ([_][]const u8{ "\\x00", "a\\x00b", "[\\x00]", "[^[^\\x00]]", "\\x00|ab" }) |pattern| {
        for ([_]bool{ false, true }) |multiline| {
            try std.testing.expectError(error.BannedByteInPattern, Matcher.init(std.testing.allocator, &.{pattern}, .{ .banned_byte = 0, .multiline = multiline }));
        }
    }
    try std.testing.expectError(error.BannedByteInPattern, Matcher.init(std.testing.allocator, &.{"a\x00b"}, .{ .fixed_strings = true, .banned_byte = 0, .multiline = true }));
    try expectSpan(&.{"a\x00b"}, .{ .fixed_strings = true, .multiline = true }, "a\x00b", 0, .{ .start = 0, .end = 3 });
    try expectSpan(&.{"\\x00"}, .{ .multiline = true }, "\x00", 0, .{ .start = 0, .end = 1 });
}

test "binary-byte bans preserve multi-character classes and stay independent of terminators" {
    try expectSpan(&.{"\\x00|a"}, .{ .banned_byte = 0 }, "a", 0, .{ .start = 0, .end = 1 });
    try expectSpan(&.{"[\\x00a]"}, .{ .banned_byte = 0 }, "a", 0, .{ .start = 0, .end = 1 });
    try expectSpan(&.{"[^\\x00]"}, .{ .banned_byte = 0 }, "a", 0, .{ .start = 0, .end = 1 });
    // Each independent check sees a two-character class. Combining NUL and
    // LF into one exclusion set would incorrectly reject this pattern.
    var matcher = try Matcher.init(std.testing.allocator, &.{"[\\n\\x00]"}, .{ .banned_byte = 0 });
    defer matcher.deinit();
    try std.testing.expect((try matcher.find("a", 0)) == null);
}

test "captures preserve earliest winner and pattern ties after later searches" {
    var matcher = try Matcher.init(std.testing.allocator, &.{ "(?P<early>a+)", "(?P<late>z+)" }, .{});
    defer matcher.deinit();
    const first = (try matcher.findCaptures("xaa zz", 0)).?;
    try std.testing.expectEqual(@as(usize, 0), first.pattern_index);
    try std.testing.expectEqualDeep(Span{ .start = 1, .end = 3 }, first.span);
    try std.testing.expectEqualStrings("aa", first.group(0).?);
    try std.testing.expectEqualStrings("aa", first.group(1).?);
    try std.testing.expectEqualStrings("aa", first.namedGroup("early").?);
    try std.testing.expect(first.group(2) == null);
    try std.testing.expect(first.namedGroup("late") == null);

    const second = (try matcher.findCaptures("zz aa", 0)).?;
    try std.testing.expectEqual(@as(usize, 1), second.pattern_index);
    try std.testing.expectEqualStrings("zz", second.group(2).?);
    try std.testing.expect(second.group(1) == null);

    var tied = try Matcher.init(std.testing.allocator, &.{ "(a)", "(aa)" }, .{});
    defer tied.deinit();
    const tie = (try tied.findCaptures("xaa", 0)).?;
    try std.testing.expectEqual(@as(usize, 0), tie.pattern_index);
    try std.testing.expectEqualStrings("a", tie.group(1).?);
    try std.testing.expect(tie.group(2) == null);
    try std.testing.expectEqualDeep(@as(?Span, tie.span), try tied.find("xaa", 0));
}

test "capture metadata uses global pattern group offsets and absent groups are null" {
    var matcher = try Matcher.init(std.testing.allocator, &.{ "(a)(b)?", "literal", "(?P<tail>z+)" }, .{});
    defer matcher.deinit();
    try std.testing.expectEqual(@as(usize, 3), matcher.captureCount());
    try std.testing.expectEqual(@as(?usize, 3), matcher.groupIndex("tail"));
    try std.testing.expectEqualStrings("tail", matcher.groupName(3).?);
    try std.testing.expect(matcher.groupIndex("missing") == null);
    try std.testing.expect(matcher.groupName(0) == null);
    try std.testing.expect(matcher.groupName(1) == null);
    try std.testing.expect(matcher.groupName(4) == null);

    const tail = (try matcher.findCaptures("zz", 0)).?;
    try std.testing.expectEqual(@as(usize, 2), tail.pattern_index);
    try std.testing.expectEqualStrings("zz", tail.group(3).?);
    try std.testing.expect(tail.group(1) == null and tail.group(2) == null);
    const optional = (try matcher.findCaptures("a", 0)).?;
    try std.testing.expectEqualStrings("a", optional.group(1).?);
    try std.testing.expect(optional.group(2) == null and optional.group(3) == null);
    try std.testing.expect(optional.namedGroup("tail") == null);

    const literal = (try matcher.findCaptures("literal", 0)).?;
    try std.testing.expectEqualStrings("literal", literal.group(0).?);
    try std.testing.expect(literal.group(1) == null and literal.group(3) == null);
    try std.testing.expect((try matcher.findCaptures("", 0)) == null);
    try std.testing.expect((try matcher.findCaptures("a", 2)) == null);

    var empty = try Matcher.init(std.testing.allocator, &.{"(a*)"}, .{});
    defer empty.deinit();
    const empty_group = (try empty.findCaptures("é", 1)).?;
    try std.testing.expectEqualDeep(Span{ .start = 1, .end = 1 }, empty_group.span);
    try std.testing.expectEqualStrings("", empty_group.group(0).?);
    try std.testing.expectEqualStrings("", empty_group.group(1).?);
}

test "literal fixed and Unicode-folded matches synthesize group zero without groups" {
    var fixed = try Matcher.init(std.testing.allocator, &.{"(a).*"}, .{ .fixed_strings = true });
    defer fixed.deinit();
    try std.testing.expectEqual(@as(usize, 0), fixed.captureCount());
    const literal = (try fixed.findCaptures("x(a).*", 0)).?;
    try std.testing.expectEqualStrings("(a).*", literal.group(0).?);
    try std.testing.expect(literal.group(1) == null);

    var folded = try Matcher.init(std.testing.allocator, &.{"k"}, .{ .fixed_strings = true, .case_insensitive = true });
    defer folded.deinit();
    const unicode_match = (try folded.findCaptures("K", 0)).?;
    try std.testing.expectEqualStrings("K", unicode_match.group(0).?);
    try std.testing.expectEqual(@as(usize, 0), folded.captureCount());
    try std.testing.expect(unicode_match.group(1) == null);
}

test "capture names are owned by compiled patterns and duplicates across patterns fail" {
    var pattern = "(?P<owned>a+)".*;
    var matcher = try Matcher.init(std.testing.allocator, &.{pattern[0..]}, .{});
    defer matcher.deinit();
    @memset(pattern[0..], 'x');
    try std.testing.expectEqual(@as(?usize, 1), matcher.groupIndex("owned"));
    const matched = (try matcher.findCaptures("aaa", 0)).?;
    try std.testing.expectEqualStrings("aaa", matched.namedGroup("owned").?);
    try std.testing.expectError(error.DuplicateCaptureName, Matcher.init(std.testing.allocator, &.{ "(?P<same>a)", "(?P<same>b)" }, .{}));

    try std.testing.expectError(error.InvalidRegex, Matcher.init(std.testing.allocator, &.{"(?=a)(?P<look>a)"}, .{}));
    try std.testing.expectError(error.InvalidRegex, Matcher.init(std.testing.allocator, &.{"(?J)(?:(?<name>a)|(?<name>b))"}, .{}));
    var repeated = try Matcher.init(std.testing.allocator, &.{"(?:(?<left>a)|(?<right>b))"}, .{});
    defer repeated.deinit();
    try std.testing.expectEqual(@as(?usize, 1), repeated.groupIndex("left"));
    try std.testing.expectEqualStrings("right", repeated.groupName(2).?);
    const participating = (try repeated.findCaptures("b", 0)).?;
    try std.testing.expect(participating.group(1) == null);
    try std.testing.expectEqualStrings("b", participating.namedGroup("right").?);
}

test "findCaptures executes a winning native search without a budget VM" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"\\A(?-u:(?P<value>a+))"}, .{});
    defer matcher.deinit();
    const regex = &matcher.entries[0].regular.regex;
    try std.testing.expect(regex.program.linear_bytes and !regex.program.extended);
    regex.limits.max_execution_steps = 1;
    regex.limits.max_backtrack_choices = 1;
    const matched = (try matcher.findCaptures("aaa", 0)).?;
    try std.testing.expectEqualStrings("aaa", matched.namedGroup("value").?);
    try std.testing.expect(regex.replace_workspace.?.pike_workspace != null);
    try std.testing.expect(regex.replace_workspace.?.backtrack_workspace == null);
}

fn capturesAllocationScenario(allocator: std.mem.Allocator) !void {
    var matcher = try Matcher.init(allocator, &.{ "(?P<left>a)(x)?", "literal", "(?P<right>b+)", "\\b(?P<word>猫)\\b" }, .{});
    defer matcher.deinit();
    try std.testing.expectEqual(@as(usize, 4), matcher.captureCount());
    const matched = (try matcher.findCaptures("xx bbb 猫 a", 0)).?;
    try std.testing.expectEqualStrings("bbb", matched.group(3).?);
    try std.testing.expectEqualStrings("bbb", matched.namedGroup("right").?);
    try std.testing.expect(matched.group(1) == null);
    const optional = (try matcher.findCaptures("a", 0)).?;
    try std.testing.expectEqualStrings("a", optional.group(1).?);
    try std.testing.expect(optional.group(2) == null);
    try std.testing.expectEqualDeep(@as(?Span, .{ .start = 0, .end = 3 }), try matcher.find("猫", 0));
}

fn duplicateCaptureAllocationScenario(allocator: std.mem.Allocator) !void {
    var matcher = Matcher.init(allocator, &.{ "(?P<same>a)", "(?P<same>b)" }, .{}) catch |err| {
        if (err == error.OutOfMemory) return err;
        try std.testing.expectEqual(error.DuplicateCaptureName, err);
        return;
    };
    defer matcher.deinit();
    return error.ExpectedDuplicateCaptureName;
}

test "captures lifecycle releases metadata compilation and search allocations on every failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, capturesAllocationScenario, .{});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, duplicateCaptureAllocationScenario, .{});
}

test "literal find and capture views need no allocation after initialization" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var matcher = try Matcher.init(failing.allocator(), &.{"literal"}, .{});
    defer matcher.deinit();
    const initialized_allocations = failing.alloc_index;
    failing.fail_index = failing.alloc_index;
    const matched = (try matcher.findCaptures("literal", 0)).?;
    try std.testing.expectEqualStrings("literal", matched.group(0).?);
    try std.testing.expectEqualDeep(@as(?Span, .{ .start = 0, .end = 7 }), try matcher.find("literal", 0));
    try std.testing.expectEqual(initialized_allocations, failing.alloc_index);
}

test "multiline dispatch keeps source anchors and consuming terms distinct from empty word assertions" {
    for ([_][]const u8{ "alpha", "a*", "", "\\w+", "\\b", "\\B", "(?-u:)", "(?-u:\\b)" }) |pattern| {
        var matcher = try Matcher.init(std.testing.allocator, &.{pattern}, .{ .multiline = true });
        defer matcher.deinit();
        try std.testing.expect(!matcher.canMatchTerminator('\n'));
        try std.testing.expect(!matcher.multilineWithMatcher('\n'));
    }
    for ([_][]const u8{ "$", "^alpha$", "aaa\nbbb", "\\s+", "(?s)." }) |pattern| {
        var matcher = try Matcher.init(std.testing.allocator, &.{pattern}, .{ .multiline = true });
        defer matcher.deinit();
        try std.testing.expect(matcher.canMatchTerminator('\n'));
        try std.testing.expect(matcher.multilineWithMatcher('\n'));
    }
    var ordinary = try Matcher.init(std.testing.allocator, &.{"\\s+"}, .{});
    defer ordinary.deinit();
    try std.testing.expect(!ordinary.multilineWithMatcher('\n'));
}

test "Rust capture name punctuation is public while backend names stay valid" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"(?P<name.part>foo)(?P<a[0]>bar)?"}, .{});
    defer matcher.deinit();
    try std.testing.expectEqual(@as(?usize, 1), matcher.groupIndex("name.part"));
    try std.testing.expectEqual(@as(?usize, 2), matcher.groupIndex("a[0]"));
    try std.testing.expectEqualStrings("name.part", matcher.groupName(1).?);
    try std.testing.expectEqualStrings("a[0]", matcher.groupName(2).?);
    const matched = (try matcher.findCaptures("foobar", 0)).?;
    try std.testing.expectEqualStrings("foo", matched.namedGroup("name.part").?);
    try std.testing.expectEqualStrings("bar", matched.namedGroup("a[0]").?);
    const absent = (try matcher.findCaptures("foo", 0)).?;
    try std.testing.expect(absent.namedGroup("a[0]") == null);
    try std.testing.expectError(error.DuplicateCaptureName, Matcher.init(std.testing.allocator, &.{ "(?P<name.part>a)", "(?P<name.part>b)" }, .{}));
}

test "byte regex atoms capture invalid and continuation bytes without Unicode decoding" {
    var global = try Matcher.init(std.testing.allocator, &.{"(\\xFF)"}, .{ .unicode = false });
    defer global.deinit();
    const raw = (try global.findCaptures("x\xffy", 0)).?;
    try std.testing.expectEqualDeep(Span{ .start = 1, .end = 2 }, raw.span);
    try std.testing.expectEqualStrings("\xff", raw.group(1).?);
    try std.testing.expect(!global.canMatchTerminator('\n'));

    var local = try Matcher.init(std.testing.allocator, &.{"(?-u:(\\xFF+))"}, .{});
    defer local.deinit();
    const repeated = (try local.findCaptures("\xff\xff", 0)).?;
    try std.testing.expectEqualStrings("\xff\xff", repeated.group(0).?);
    try std.testing.expectEqualStrings("\xff\xff", repeated.group(1).?);
    try expectSpan(&.{"(?-u:(\\xA9))"}, .{}, "é", 0, .{ .start = 1, .end = 2 });
    try expectSpan(&.{"(?-u:[\\x80-\\xFF])"}, .{}, "é", 0, .{ .start = 0, .end = 1 });
    try expectSpan(&.{"(?-u:[^\\xFF])"}, .{}, "\xffx", 0, .{ .start = 1, .end = 2 });
    try expectSpan(&.{"(?-u:\\x{FF})"}, .{}, "ÿ", 0, .{ .start = 0, .end = 2 });
    try expectSpan(&.{"(?-u:\\u{FF})"}, .{}, "\xff", 0, null);
}

test "Unicode flags restore through nested and unscoped groups" {
    var nested = try Matcher.init(std.testing.allocator, &.{"(?-u:(\\xFF)(?u:(\\w)))(\\w)"}, .{});
    defer nested.deinit();
    const captures = (try nested.findCaptures("\xff猫猫", 0)).?;
    try std.testing.expectEqualStrings("\xff", captures.group(1).?);
    try std.testing.expectEqualStrings("猫", captures.group(2).?);
    try std.testing.expectEqualStrings("猫", captures.group(3).?);
    try expectSpan(&.{"(?-u)\\xFF(?u)\\w"}, .{}, "\xff猫", 0, .{ .start = 0, .end = 4 });
    try expectSpan(&.{"(?-u:(?:\\xFF))\\w"}, .{}, "\xff猫", 0, .{ .start = 0, .end = 4 });
    try expectSpan(&.{"(?-u:.)(?u:.)"}, .{}, "\xffé", 0, .{ .start = 0, .end = 3 });
    try expectSpan(&.{"(?u:.)"}, .{ .unicode = false }, "\xff", 0, null);
}

test "byte classes folding dot and local Unicode classes use their own flags" {
    try expectSpan(&.{"(?-u:\\w+)"}, .{}, "éfoo", 0, .{ .start = 2, .end = 5 });
    try expectSpan(&.{"(?-u:\\W)"}, .{}, "\xff", 0, .{ .start = 0, .end = 1 });
    try expectSpan(&.{"(?-u:\\d+)"}, .{}, "٣35", 0, .{ .start = 2, .end = 4 });
    try expectSpan(&.{"(?-u:[[:lower:]])"}, .{ .case_insensitive = true }, "M", 0, .{ .start = 0, .end = 1 });
    try expectSpan(&.{"(?i-u:k)"}, .{}, "KK", 0, .{ .start = 3, .end = 4 });
    try expectSpan(&.{"(?i-u:k)"}, .{}, "K", 0, null);
    try expectSpan(&.{"(?u:k)"}, .{ .unicode = false, .case_insensitive = true }, "K", 0, .{ .start = 0, .end = 3 });
    try expectSpan(&.{"(?-u:.)"}, .{ .multiline = true }, "\n", 0, null);
    try expectSpan(&.{"(?s-u:.)"}, .{ .multiline = true }, "\n", 0, .{ .start = 0, .end = 1 });
    try expectSpan(&.{"(?-su:.)"}, .{ .multiline = true, .dotall = true }, "\n", 0, null);
    try expectSpan(&.{"(?x-u: \\xFF # ignored (?u)\n )"}, .{}, "\xff", 0, .{ .start = 0, .end = 1 });
}

test "byte and Unicode boundaries stay distinct in mixed scopes" {
    try expectSpan(&.{"(?-u:\\B)"}, .{}, "aéa", 0, .{ .start = 2, .end = 2 });
    try expectSpan(&.{"(?-u:\\b)a"}, .{}, "\xffa", 0, .{ .start = 1, .end = 2 });
    try expectSpan(&.{"(?-u:\\xFF)|(?u:\\b)"}, .{}, "aéa", 1, .{ .start = 4, .end = 4 });
    try expectSpan(&.{"(?u:\\B)"}, .{}, "\xff", 0, null);
    try expectSpan(&.{"(?u:\\b)"}, .{}, "a\xff", 1, .{ .start = 1, .end = 1 });
}

test "byte lowering metadata ignores artificial scan prefix and reports limits" {
    for ([_][]const u8{ "(?-u:(a))", "(?-u:\\w+)", "(?-u:.)" }) |pattern| {
        var matcher = try Matcher.init(std.testing.allocator, &.{pattern}, .{ .multiline = true });
        defer matcher.deinit();
        try std.testing.expect(!matcher.multilineWithMatcher('\n'));
    }
    var crossing = try Matcher.init(std.testing.allocator, &.{"(?s-u:.)"}, .{ .multiline = true });
    defer crossing.deinit();
    try std.testing.expect(crossing.multilineWithMatcher('\n'));
    try std.testing.expectError(error.UnsupportedRegexFeature, Matcher.init(std.testing.allocator, &.{"(?-u:\\pL)"}, .{}));
    try std.testing.expectError(error.InvalidRegex, Matcher.init(std.testing.allocator, &.{"(?-u:(?=a)a)"}, .{}));
    try std.testing.expectError(error.InvalidRegex, Matcher.init(std.testing.allocator, &.{"(?<=(?-u:a))b"}, .{}));
    try expectSpan(&.{"(?-u:a)\\x{F0000}"}, .{}, "a\u{f0000}", 0, .{ .start = 0, .end = 5 });
    try std.testing.expectError(error.InvalidRegex, Matcher.init(std.testing.allocator, &.{"(?-u:[é])"}, .{}));
    try std.testing.expectError(error.InvalidRegex, Matcher.init(std.testing.allocator, &.{"(?-u:[\\x{FF}])"}, .{}));
    try std.testing.expectError(error.InvalidRegex, Matcher.init(std.testing.allocator, &.{"(?u-:a)"}, .{}));
}

fn byteFlagsAllocationScenario(allocator: std.mem.Allocator) !void {
    var matcher = try Matcher.init(allocator, &.{"(?-u:(?P<name.part>[\\xFE-\\xFF]+))(?u:(?P<tail>\\w))"}, .{});
    defer matcher.deinit();
    const matched = (try matcher.findCaptures("\xff猫", 0)).?;
    try std.testing.expectEqualStrings("\xff", matched.namedGroup("name.part").?);
    try std.testing.expectEqualStrings("猫", matched.namedGroup("tail").?);
}

test "byte scopes and rich names release all initialization and VM allocations" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, byteFlagsAllocationScenario, .{});
}

const markerRangeClass = "[\\p{Co}&&[^\\x{0}-\\x{EFFFF}\\x{F0100}-\\x{10FFFF}]]";

test "mixed byte Unicode dot positive and negative classes retain their own consumption" {
    try expectSpan(&.{"(?-u:\\xFF)(?u:.)"}, .{}, "\xffé", 0, .{ .start = 0, .end = 3 });
    try expectSpan(&.{"(?-u:\\xFF)(?u:[\\s\\S])"}, .{}, "\xff猫", 0, .{ .start = 0, .end = 4 });
    try expectSpan(&.{"(?-u:\\xFF)(?u:[^a])"}, .{}, "\xffb", 0, .{ .start = 0, .end = 2 });
    try expectSpan(&.{"(?-u:\\xFF)(?u:.)"}, .{}, "\xff\xfe", 0, null);
    try expectSpan(&.{"(?-u:\\xA9)(?u:.)"}, .{}, "éa", 0, .{ .start = 1, .end = 3 });
    try expectSpan(&.{"(?-u:\\xFF)(?u:.)"}, .{}, "é\xffa", 0, .{ .start = 2, .end = 4 });
    try expectSpan(&.{"(?-u:\\xFF)|(?u:.)"}, .{}, "\xff", 0, .{ .start = 0, .end = 1 });
    try expectSpan(&.{"(?-u:\\xC3)|(?u:.)"}, .{}, "é", 0, .{ .start = 0, .end = 1 });
    try expectSpan(&.{"(?u:.)|(?-u:\\xC3)"}, .{}, "é", 0, .{ .start = 0, .end = 2 });
}

test "natural Unicode marker-only classes repetitions and alternation stay Unicode" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"(?-u:(\\xFF))(?u:(" ++ markerRangeClass ++ "+))"}, .{ .multiline = true });
    defer matcher.deinit();
    const matched = (try matcher.findCaptures("\xff\u{f0001}\u{f0002}", 0)).?;
    try std.testing.expectEqualDeep(Span{ .start = 0, .end = 9 }, matched.span);
    try std.testing.expectEqualStrings("\xff", matched.group(1).?);
    try std.testing.expectEqualStrings("\u{f0001}\u{f0002}", matched.group(2).?);
    try std.testing.expectEqual(@as(usize, 2), matcher.captureCount());
    try std.testing.expect(!matcher.canMatchTerminator('\n'));

    var repeated = try Matcher.init(std.testing.allocator, &.{"(?-u:\\xFF)(?u:(" ++ markerRangeClass ++ "*))"}, .{});
    defer repeated.deinit();
    const empty = (try repeated.findCaptures("\xff", 0)).?;
    try std.testing.expectEqualStrings("", empty.group(1).?);
    try expectSpan(&.{"(?-u:\\xFF)(?u:" ++ markerRangeClass ++ "{2})"}, .{}, "\xff\u{f0001}\u{f0002}", 0, .{ .start = 0, .end = 9 });

    var alternation = try Matcher.init(std.testing.allocator, &.{"(?-u:(\\xFF))|(?u:(" ++ markerRangeClass ++ "))"}, .{});
    defer alternation.deinit();
    const first = (try alternation.findCaptures("\xff\u{f0001}", 0)).?;
    try std.testing.expectEqualStrings("\xff", first.group(1).?);
    try std.testing.expect(first.group(2) == null);
    const second = (try alternation.findCaptures("\xff\u{f0001}", 1)).?;
    try std.testing.expect(second.group(1) == null);
    try std.testing.expectEqualStrings("\u{f0001}", second.group(2).?);
}

test "explicit private-use literals and classes do not collide with generated byte markers" {
    const Case = struct { pattern: []const u8, input: []const u8, end: usize };
    for ([_]Case{
        .{ .pattern = "(?-u:\\xFF)\\x{F0001}", .input = "\xff\u{f0001}", .end = 5 },
        .{ .pattern = "(?-u:\\xFF)(?u:\\x{F00FF})", .input = "\xff\u{f00ff}", .end = 5 },
        .{ .pattern = "(?u:\\x{F00FF})(?-u:\\xFF)", .input = "\u{f00ff}\xff", .end = 5 },
        .{ .pattern = "(?-u:\\xFF)(?u:[\\x{F0001}])", .input = "\xff\u{f0001}", .end = 5 },
        .{ .pattern = "(?-u:\\xFF)(?u:[\\x{F0000}-\\x{F00FF}])", .input = "\xff\u{f0001}", .end = 5 },
        .{ .pattern = "(?-u:\\xFF)(?u:[^\\x{F0001}])", .input = "\xff\u{f0002}", .end = 5 },
        .{ .pattern = "(?-u:\u{f00ff})", .input = "\u{f00ff}", .end = 4 },
        .{ .pattern = "(?-u:\\x{F00FF})", .input = "\u{f00ff}", .end = 4 },
    }) |case| try expectSpan(&.{case.pattern}, .{}, case.input, 0, .{ .start = 0, .end = case.end });
    try expectSpan(&.{"(?-u:\\xFF)(?u:[^\\x{F0001}])"}, .{}, "\xff\u{f0001}", 0, null);
}

test "tagged byte quantifiers preserve multi-pattern captures and byte bans" {
    var matcher = try Matcher.init(std.testing.allocator, &.{ "(?-u:(?P<byte>\\xFF{1,3}))(?u:(?P<unicode>.))", "(?u:(?P<natural>\\x{F00FF}))" }, .{});
    defer matcher.deinit();
    try std.testing.expectEqual(@as(usize, 3), matcher.captureCount());
    const data = "\u{f00ff}\xff\xffa";
    const natural = (try matcher.findCaptures(data, 0)).?;
    try std.testing.expectEqual(@as(usize, 1), natural.pattern_index);
    try std.testing.expectEqualStrings("\u{f00ff}", natural.namedGroup("natural").?);
    try std.testing.expect(natural.group(1) == null and natural.group(2) == null);
    const bytes = (try matcher.findCaptures(data, 4)).?;
    try std.testing.expectEqual(@as(usize, 0), bytes.pattern_index);
    try std.testing.expectEqualStrings("\xff\xff", bytes.namedGroup("byte").?);
    try std.testing.expectEqualStrings("a", bytes.namedGroup("unicode").?);
    try std.testing.expect(bytes.group(3) == null);

    var mixed_class = try Matcher.init(std.testing.allocator, &.{"(?-u:[\\x00\\xFF])(?u:.)"}, .{ .banned_byte = 0 });
    defer mixed_class.deinit();
    try std.testing.expectEqualDeep(@as(?Span, .{ .start = 0, .end = 2 }), try mixed_class.find("\xffa", 0));
    try std.testing.expectError(error.BannedByteInPattern, Matcher.init(std.testing.allocator, &.{"(?-u:\\x00)(?u:.)"}, .{ .banned_byte = 0 }));
    try std.testing.expectError(error.LineTerminatorInPattern, Matcher.init(std.testing.allocator, &.{"(?-u:\\x0A)(?u:.)"}, .{}));
}

test "mixed Unicode scalar captures and empty matches retain standard UTF8 offsets" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"(?-u:)(?u:(.*))"}, .{});
    defer matcher.deinit();
    const scalar_match = (try matcher.findCaptures("é猫", 0)).?;
    try std.testing.expectEqualDeep(Span{ .start = 0, .end = 5 }, scalar_match.span);
    try std.testing.expectEqualStrings("é猫", scalar_match.group(1).?);
    const empty = (try matcher.findCaptures("", 0)).?;
    try std.testing.expectEqualStrings("", empty.group(0).?);
    try std.testing.expectEqualStrings("", empty.group(1).?);
    try expectSpan(&.{"(?-u:\\xFF)?(?u:(a*))"}, .{}, "é", 1, .{ .start = 1, .end = 1 });
}

fn mixedUnicodeAllocationScenario(allocator: std.mem.Allocator) !void {
    var matcher = try Matcher.init(allocator, &.{ "(?-u:(?P<byte.part>[\\x00\\xFF]+))(?u:(?P<natural>" ++ markerRangeClass ++ "*))", "(?u:(?P<literal>\\x{F00FF}))" }, .{ .banned_byte = 0 });
    defer matcher.deinit();
    const matched = (try matcher.findCaptures("\xff\u{f0001}", 0)).?;
    try std.testing.expectEqualStrings("\xff", matched.namedGroup("byte.part").?);
    try std.testing.expectEqualStrings("\u{f0001}", matched.namedGroup("natural").?);
    try std.testing.expect(matched.namedGroup("literal") == null);
}

test "mixed marker Unicode initialization and search clean up every allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, mixedUnicodeAllocationScenario, .{});
}
