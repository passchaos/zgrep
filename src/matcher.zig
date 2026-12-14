//! Ordered, leftmost-first regex and literal matching.
const std = @import("std");
const regexz = @import("regexz");
const unicode = regexz.model.unicode;
const Literal = @import("literal.zig").Literal;
const capture_mod = @import("regex/captures.zig");
const names_mod = @import("regex/names.zig");
const unicode_flags = @import("regex/unicode_flags.zig");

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
    /// A literal compiled for Unicode folding still has no line assertions.
    source_literal: ?[]u8 = null,
};
const Entry = union(enum) {
    literal: Literal,
    regular: Regular,

    fn deinit(self: *Entry, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .literal => |*value| value.deinit(),
            .regular => |*value| {
                value.captures.deinit(allocator);
                value.regex.deinit();
                if (value.source_literal) |bytes| allocator.free(bytes);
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

    /// Patterns are copied or compiled; their input storage may be released.
    /// No patterns means no matches. An empty pattern matches an empty span.
    pub fn init(allocator: std.mem.Allocator, patterns: []const []const u8, options: Options) !Matcher {
        if (options.terminator >= 128) return error.InvalidLineTerminator;
        if (options.banned_byte) |byte| {
            if (byte >= 128) return error.InvalidBannedByte;
        }
        var self: Matcher = .{ .allocator = allocator, .options = options, .entries = try allocator.alloc(Entry, patterns.len) };
        var initialized: usize = 0;
        var names: std.ArrayList(capture_mod.Name) = .empty;
        errdefer names.deinit(allocator);
        errdefer {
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
            if (options.fixed_strings or plainLiteral(pattern)) {
                for (pattern) |byte| {
                    if (options.banned_byte) |banned| {
                        if (byte == banned) return error.BannedByteInPattern;
                    }
                    if (!options.multiline and lineBan(options).matches(byte)) return error.LineTerminatorInPattern;
                }
            }
            // Unicode folding can match an ASCII letter with a non-ASCII
            // rune (K with Kelvin sign), so it uses regexz rather than bytes.
            if ((options.fixed_strings or plainLiteral(pattern)) and (!insensitive or !options.unicode)) {
                self.entries[index] = .{ .literal = try Literal.init(allocator, pattern, insensitive) };
            } else {
                self.entries[index] = .{ .regular = try self.compileRegular(pattern, insensitive) };
            }
            initialized += 1;
            switch (self.entries[index]) {
                .literal => {},
                .regular => |*regular| {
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
        self.capture_names = try names.toOwnedSlice(allocator);
        return self;
    }

    pub fn deinit(self: *Matcher) void {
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
        var best: ?Span = null;
        var pattern_index: usize = 0;
        for (self.entries, 0..) |*entry, index| {
            const candidate = try self.findEntry(entry, input, from) orelse continue;
            if (best == null or candidate.start < best.?.start) {
                best = candidate;
                pattern_index = index;
            }
            if (candidate.start == from) break;
        }
        const span = best orelse return null;
        var result: CaptureMatch = .{ .span = span, .pattern_index = pattern_index, .input = input, .names = self.capture_names };
        switch (self.entries[pattern_index]) {
            .literal => {},
            .regular => |regular| {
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
        for (self.entries) |entry| {
            const needle = switch (entry) {
                .regular => |value| value.source_literal orelse return false,
                .literal => |value| value.needle,
            };
            if (needle.len == 0 or std.mem.indexOfScalar(u8, needle, terminator) != null) return false;
            if (self.options.crlf and terminator == '\n' and std.mem.indexOfScalar(u8, needle, '\r') != null) return false;
        }
        return true;
    }

    /// Conservative consumption metadata for dispatching multiline search.
    /// Literal/ordinary consuming programs can prove a terminator impossible;
    /// assertion-only and dynamic consumers retain multiline handling.
    pub fn canMatchTerminator(self: *const Matcher, terminator: u8) bool {
        for (self.entries) |entry| switch (entry) {
            .literal => |literal| {
                if (std.mem.indexOfScalar(u8, literal.needle, terminator) != null) return true;
            },
            .regular => |regular| {
                if (regular.source_literal) |literal| {
                    if (literal.len == 0) continue;
                }
                var consuming = false;
                var assertion = false;
                if (regular.byte_mask) |mask| {
                    if (mask[terminator >> 6] & (@as(u64, 1) << @intCast(terminator & 63)) != 0) return true;
                }
                const instructions = regular.regex.program.instructions;
                for (instructions[0..@min(instructions.len, regular.metadata_instruction_limit)]) |instruction| switch (instruction) {
                    .literal_byte => |literal| {
                        consuming = true;
                        if (literal.value == terminator) return true;
                    },
                    .literal_rune => |literal| {
                        consuming = true;
                        if (literal.value == terminator) return true;
                    },
                    .consume => |consume| {
                        consuming = true;
                        if (consume.set.matches(terminator)) return true;
                    },
                    .star => |star| {
                        consuming = true;
                        if (star.set.matches(terminator)) return true;
                    },
                    .byte => {
                        if (regular.byte_mask == null) return true;
                        consuming = true;
                    },
                    .backref, .grapheme, .string_property, .call, .scan_substring => return true,
                    .assertion, .lookahead, .lookaround, .conditional_assert => assertion = true,
                    else => {},
                };
                if (!consuming and assertion) return true;
            },
        };
        return false;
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
                    const match = try value.regex.findFrom(self.allocator, input, offset, &value.captures) orelse return null;
                    break :blk .{ .start = match.start, .end = match.end };
                },
            };
            const byte_mode = switch (entry.*) {
                .literal => false,
                .regular => |regular| regular.allows_byte_matches,
            };
            const boundaries = span.start == span.end or byte_mode or !self.options.unicode or (isBoundary(input, span.start) and isBoundary(input, span.end));
            const word_ok = !self.options.word or (!wordBefore(input, span.start, self.options.unicode) and !wordAt(input, span.end, self.options.unicode));
            const line_ok = !self.options.whole_line or (lineStart(input, span.start, self.options) and lineEnd(input, span.end, self.options));
            if (boundaries and word_ok and line_ok) return span;
            if (span.start == input.len) return null;
            offset = span.start + 1;
        }
        return null;
    }

    fn compileRegular(self: *Matcher, pattern: []const u8, insensitive: bool) !Regular {
        const escaped = if (self.options.fixed_strings) try regexz.escape(self.allocator, pattern) else null;
        defer if (escaped) |bytes| self.allocator.free(bytes);
        var mapped_names = try names_mod.lower(self.allocator, escaped orelse pattern);
        defer mapped_names.deinit(self.allocator);
        var lowered_flags: ?unicode_flags.Lowered = null;
        const lowered = if (unicode_flags.needs(mapped_names.source, self.options.unicode)) blk: {
            lowered_flags = try unicode_flags.lower(self.allocator, mapped_names.source, .{ .unicode = self.options.unicode, .insensitive = insensitive, .dotall = self.options.dotall, .crlf = self.options.crlf });
            break :blk lowered_flags.?.bytes;
        } else try lowerPattern(self.allocator, mapped_names.source, self.options);
        defer if (lowered_flags) |*flags| flags.deinit(self.allocator) else self.allocator.free(lowered);
        const byte_mode = if (lowered_flags) |flags| flags.byte_mode else false;
        if (byte_mode and self.options.word and self.options.unicode) return error.UnsupportedRegexFeature;
        var source: std.ArrayList(u8) = .empty;
        defer source.deinit(self.allocator);
        // Rust's CRLF mode recognizes CR, LF and CRLF as line breaks and
        // never places an anchor between the bytes of a CRLF pair.
        if (self.options.crlf) try source.appendSlice(self.allocator, "(*ANYCRLF)");
        if (!self.options.crlf and !self.options.multiline and self.options.terminator == 0) try source.appendSlice(self.allocator, "(*NUL)");
        if (!self.options.crlf and !self.options.multiline and self.options.terminator == '\r') try source.appendSlice(self.allocator, "(*CR)");
        // Like grep/rg, anchors always refer to lines. `multiline` controls
        // how the searcher supplies input, independently of regex flags.
        try source.appendSlice(self.allocator, "(?m)");
        if (insensitive) try source.appendSlice(self.allocator, if (self.options.unicode or lowered_flags != null) "(?i)" else "(?ir)");
        if (self.options.dotall) try source.appendSlice(self.allocator, "(?s)");
        if (byte_mode) try source.appendSlice(self.allocator, "\\G(*COMMIT)(?:\\C)*?\\K(?:");
        if (self.options.whole_line) try source.appendSlice(self.allocator, "^(?:");
        if (self.options.word) {
            try source.appendSlice(self.allocator, if (self.options.unicode) "(?<!" ++ word_class ++ ")(?:" else "(?<![A-Za-z0-9_])(?:");
        }
        try source.appendSlice(self.allocator, lowered);
        if (self.options.word) try source.appendSlice(self.allocator, if (self.options.unicode) ")(?!" ++ word_class ++ ")" else ")(?![A-Za-z0-9_])");
        if (self.options.whole_line) try source.appendSlice(self.allocator, ")$");
        if (byte_mode) try source.appendSlice(self.allocator, ")");
        var regex = try regexz.Regex.init(self.allocator, source.items, .{ .unicode_perl_classes = self.options.unicode or lowered_flags != null, .dollar_endonly = true });
        errdefer regex.deinit();
        try mapped_names.restore(&regex);
        const metadata_limit = if (lowered_flags) |flags| try flags.patch(&regex) else regex.program.instructions.len;
        if (self.options.banned_byte) |byte| try checkBannedByte(self.allocator, regex.program, byte);
        if (!self.options.multiline) try checkLineTerminator(self.allocator, regex.program, self.options);
        if (regex.program.ucp_word != null) {
            if (self.word_set == null) self.word_set = try makeWordSet(self.allocator);
            regex.program.ucp_word = self.word_set;
        }
        const source_literal = if (self.options.fixed_strings or plainLiteral(pattern)) try self.allocator.dupe(u8, pattern) else null;
        errdefer if (source_literal) |bytes| self.allocator.free(bytes);
        const captures = try regexz.Captures.init(self.allocator, regex.program);
        return .{ .regex = regex, .captures = captures, .source_literal = source_literal, .allows_byte_matches = byte_mode, .byte_mask = if (byte_mode) lowered_flags.?.byte_mask else null, .metadata_instruction_limit = metadata_limit };
    }
};

fn plainLiteral(pattern: []const u8) bool {
    return std.mem.indexOfAny(u8, pattern, "\\.+*?()|[]{}^$") == null;
}

fn lowerPattern(allocator: std.mem.Allocator, pattern: []const u8, options: Options) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var index: usize = 0;
    var quoted = false;
    var class_depth: usize = 0;
    while (index < pattern.len) {
        const byte = pattern[index];
        if (byte == '\\' and index + 1 < pattern.len) {
            const escaped = pattern[index + 1];
            if (!quoted and (escaped == 'u' or escaped == 'U')) {
                var end = index + 2;
                const scalar = escapedScalar(pattern, &end, escaped) orelse return error.InvalidRegex;
                var buffer: [16]u8 = undefined;
                const replacement = std.fmt.bufPrint(&buffer, "\\x{{{x}}}", .{scalar}) catch unreachable;
                try out.appendSlice(allocator, replacement);
                index = end;
                continue;
            }
            if (!quoted and escaped == 'Q') quoted = true else if (quoted and escaped == 'E') quoted = false else if (!quoted and options.unicode and (escaped == 'w' or escaped == 'W')) {
                try out.appendSlice(allocator, if (escaped == 'w') word_class else nonword_class);
                index += 2;
                continue;
            }
            try out.appendSlice(allocator, pattern[index..][0..2]);
            index += 2;
            continue;
        }
        if (!quoted) {
            if (byte == '[') class_depth += 1;
            if (byte == ']' and class_depth != 0) class_depth -= 1;
            if (byte == '.' and class_depth == 0 and !options.unicode) {
                try out.appendSlice(allocator, if (options.dotall) "\\C" else if (options.crlf) "(?![\\r\\n])\\C" else "(?!\\n)\\C");
                index += 1;
                continue;
            }
        }
        try out.append(allocator, byte);
        index += 1;
    }
    return out.toOwnedSlice(allocator);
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

const Ban = struct {
    first: u8,
    second: ?u8 = null,

    fn matches(self: Ban, rune: u21) bool {
        return rune == self.first or (if (self.second) |second| rune == second else false);
    }
};

fn lineBan(options: Options) Ban {
    // CRLF mode takes precedence over a byte terminator, as in ripgrep.
    return if (options.crlf) .{ .first = '\r', .second = '\n' } else .{ .first = options.terminator };
}

fn setOnlyBanned(set: regexz.model.Set, ban: Ban) bool {
    if (set.ranges.len == 0) return false;
    for (set.ranges) |range| {
        var rune: u21 = range.first;
        while (true) : (rune += 1) {
            if (!ban.matches(rune)) return false;
            if (rune == range.last) break;
        }
    }
    return true;
}

const ClassAlternation = struct {
    next: ?usize = null,
    has_allowed: bool = false,
    has_banned: bool = false,
    leaves: std.ArrayList(usize) = .empty,
};

/// Rust HIR merges an alternation made entirely of character classes into a
/// single class. Preserve that rule: `\n|a` is allowed, `\n|ab` is rejected.
fn collectClassAlternation(allocator: std.mem.Allocator, instructions: []const regexz.model.Instruction, index: usize, ban: Ban, summary: *ClassAlternation) std.mem.Allocator.Error!bool {
    const next: usize = switch (instructions[index]) {
        .split => |split| {
            if (!split.alternation) return false;
            return try collectClassAlternation(allocator, instructions, split.left, ban, summary) and
                try collectClassAlternation(allocator, instructions, split.right, ban, summary);
        },
        .literal_byte => |literal| blk: {
            summary.has_allowed = summary.has_allowed or !ban.matches(literal.value);
            summary.has_banned = summary.has_banned or ban.matches(literal.value);
            break :blk literal.next;
        },
        .literal_rune => |literal| blk: {
            summary.has_allowed = summary.has_allowed or !ban.matches(literal.value);
            summary.has_banned = summary.has_banned or ban.matches(literal.value);
            break :blk literal.next;
        },
        .consume => |consume| blk: {
            summary.has_allowed = summary.has_allowed or (consume.set.ranges.len != 0 and !setOnlyBanned(consume.set, ban));
            summary.has_banned = summary.has_banned or setOnlyBanned(consume.set, ban);
            break :blk consume.next;
        },
        else => return false,
    };
    if (summary.next) |previous| {
        if (previous != next) return false;
    } else summary.next = next;
    try summary.leaves.append(allocator, index);
    return true;
}

/// Check decoded consuming atoms, so hex/Unicode escapes and singleton
/// nested classes have the same behavior as literal line terminators.
fn checkLineTerminator(allocator: std.mem.Allocator, program: regexz.Program, options: Options) !void {
    checkBan(allocator, program, lineBan(options)) catch |err| {
        if (err == error.BannedByteInPattern) return error.LineTerminatorInPattern;
        return err;
    };
}

fn checkBannedByte(allocator: std.mem.Allocator, program: regexz.Program, byte: u8) !void {
    try checkBan(allocator, program, .{ .first = byte });
}

fn checkBan(allocator: std.mem.Allocator, program: regexz.Program, ban: Ban) !void {
    const instructions = program.instructions;
    const joined = try allocator.alloc(bool, instructions.len);
    defer allocator.free(joined);
    @memset(joined, false);
    const nested_alternation = try allocator.alloc(bool, instructions.len);
    defer allocator.free(nested_alternation);
    @memset(nested_alternation, false);
    for (instructions) |instruction| {
        if (instruction == .split and instruction.split.alternation) {
            const split = instruction.split;
            if (instructions[split.left] == .split and instructions[split.left].split.alternation) nested_alternation[split.left] = true;
            if (instructions[split.right] == .split and instructions[split.right].split.alternation) nested_alternation[split.right] = true;
        }
    }
    var summary: ClassAlternation = .{};
    defer summary.leaves.deinit(allocator);
    for (instructions, 0..) |instruction, index| {
        if (instruction != .split or !instruction.split.alternation or nested_alternation[index]) continue;
        summary.next = null;
        summary.has_allowed = false;
        summary.has_banned = false;
        summary.leaves.clearRetainingCapacity();
        if (try collectClassAlternation(allocator, instructions, index, ban, &summary)) {
            if (!summary.has_allowed and summary.has_banned) return error.BannedByteInPattern;
            for (summary.leaves.items) |leaf| joined[leaf] = true;
        }
    }
    for (instructions, 0..) |instruction, index| {
        if (joined[index]) continue;
        const banned = switch (instruction) {
            .literal_byte => |literal| ban.matches(literal.value),
            .literal_rune => |literal| ban.matches(literal.value),
            .consume => |consume| setOnlyBanned(consume.set, ban),
            .star => |star| setOnlyBanned(star.set, ban),
            else => false,
        };
        if (banned) return error.BannedByteInPattern;
    }
}

const Rune = struct { value: u21, len: usize };
fn runeAt(input: []const u8, at: usize) ?Rune {
    if (at >= input.len) return null;
    const len = std.unicode.utf8ByteSequenceLength(input[at]) catch return null;
    if (len > input.len - at) return null;
    return .{ .value = std.unicode.utf8Decode(input[at..][0..len]) catch return null, .len = len };
}

fn runeBefore(input: []const u8, at: usize) ?Rune {
    var length: usize = 1;
    while (length <= @min(at, 4)) : (length += 1) {
        if (runeAt(input, at - length)) |rune| {
            if (rune.len == length) return rune;
        }
    }
    return null;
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

    var extended = try Matcher.init(std.testing.allocator, &.{"(?=a)(?P<look>a)"}, .{});
    defer extended.deinit();
    try std.testing.expectEqualStrings("a", (try extended.findCaptures("a", 0)).?.namedGroup("look").?);

    // Explicit regexz duplicate-name syntax remains available inside a single
    // pattern. Collection-level duplicate names remain an initialization error.
    var repeated = try Matcher.init(std.testing.allocator, &.{"(?J)(?:(?<name>a)|(?<name>b))"}, .{});
    defer repeated.deinit();
    try std.testing.expectEqual(@as(?usize, 1), repeated.groupIndex("name"));
    try std.testing.expectEqualStrings("name", repeated.groupName(2).?);
    const participating = (try repeated.findCaptures("b", 0)).?;
    try std.testing.expect(participating.group(1) == null);
    try std.testing.expectEqualStrings("b", participating.namedGroup("name").?);
}

test "findCaptures executes a winning VM search once" {
    const Counter = struct {
        calls: usize = 0,
        fn call(context: ?*anyopaque, _: regexz.CalloutSpec, _: usize) regexz.CalloutAction {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.calls += 1;
            return .proceed;
        }
    };
    var matcher = try Matcher.init(std.testing.allocator, &.{"\\A(?C1)(?P<value>a+)"}, .{});
    defer matcher.deinit();
    var counter: Counter = .{};
    matcher.entries[0].regular.regex.limits.callout = .{ .context = &counter, .function = Counter.call };
    const matched = (try matcher.findCaptures("aaa", 0)).?;
    try std.testing.expectEqualStrings("aaa", matched.namedGroup("value").?);
    try std.testing.expectEqual(@as(usize, 1), counter.calls);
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

test "multiline dispatch excludes proven ordinary consumers and retains assertions" {
    for ([_][]const u8{ "alpha", "a*", "", "^alpha$", "\\w+" }) |pattern| {
        var matcher = try Matcher.init(std.testing.allocator, &.{pattern}, .{ .multiline = true });
        defer matcher.deinit();
        try std.testing.expect(!matcher.canMatchTerminator('\n'));
        try std.testing.expect(!matcher.multilineWithMatcher('\n'));
    }
    for ([_][]const u8{ "$", "aaa\nbbb", "\\s+", "(?s)." }) |pattern| {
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
    try std.testing.expectError(error.UnsupportedRegexFeature, Matcher.init(std.testing.allocator, &.{"(?-u:(?=a)a)"}, .{}));
    try std.testing.expectError(error.UnsupportedRegexFeature, Matcher.init(std.testing.allocator, &.{"(?<=(?-u:a))b"}, .{}));
    try std.testing.expectError(error.UnsupportedRegexFeature, Matcher.init(std.testing.allocator, &.{"(?-u:a)\\x{F0000}"}, .{}));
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
