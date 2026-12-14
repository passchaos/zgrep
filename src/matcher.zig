//! Ordered, leftmost-first regex and literal matching.
const std = @import("std");
const regexz = @import("regexz");
const unicode = regexz.model.unicode;
const Literal = @import("literal.zig").Literal;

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

pub const Span = struct { start: usize, end: usize };

// Rust regex's Unicode word class. In particular, other numbers are not
// word characters, while Join_Control and Other_Alphabetic are included.
const word_contents = "\\p{Alphabetic}\\p{M}\\p{Nd}\\p{Pc}\\x{200c}\\x{200d}";
const word_class = "[" ++ word_contents ++ "]";
const nonword_class = "[^" ++ word_contents ++ "]";

const Regular = struct {
    regex: regexz.Regex,
    captures: regexz.Captures,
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

    /// Patterns are copied or compiled; their input storage may be released.
    /// No patterns means no matches. An empty pattern matches an empty span.
    pub fn init(allocator: std.mem.Allocator, patterns: []const []const u8, options: Options) !Matcher {
        if (options.terminator >= 128) return error.InvalidLineTerminator;
        if (options.banned_byte) |byte| {
            if (byte >= 128) return error.InvalidBannedByte;
        }
        var self: Matcher = .{ .allocator = allocator, .options = options, .entries = try allocator.alloc(Entry, patterns.len) };
        var initialized: usize = 0;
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
        }
        return self;
    }

    pub fn deinit(self: *Matcher) void {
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
            const boundaries = span.start == span.end or !self.options.unicode or (isBoundary(input, span.start) and isBoundary(input, span.end));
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
        const lowered = try lowerPattern(self.allocator, escaped orelse pattern, self.options);
        defer self.allocator.free(lowered);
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
        if (insensitive) try source.appendSlice(self.allocator, if (self.options.unicode) "(?i)" else "(?ir)");
        if (self.options.dotall) try source.appendSlice(self.allocator, "(?s)");
        if (self.options.whole_line) try source.appendSlice(self.allocator, "^(?:");
        if (self.options.word) {
            try source.appendSlice(self.allocator, if (self.options.unicode) "(?<!" ++ word_class ++ ")(?:" else "(?<![A-Za-z0-9_])(?:");
        }
        try source.appendSlice(self.allocator, lowered);
        if (self.options.word) try source.appendSlice(self.allocator, if (self.options.unicode) ")(?!" ++ word_class ++ ")" else ")(?![A-Za-z0-9_])");
        if (self.options.whole_line) try source.appendSlice(self.allocator, ")$");
        var regex = try regexz.Regex.init(self.allocator, source.items, .{ .unicode_perl_classes = self.options.unicode, .dollar_endonly = true });
        errdefer regex.deinit();
        if (self.options.banned_byte) |byte| try checkBannedByte(self.allocator, regex.program, byte);
        if (!self.options.multiline) try checkLineTerminator(self.allocator, regex.program, self.options);
        if (regex.program.ucp_word != null) {
            if (self.word_set == null) self.word_set = try makeWordSet(self.allocator);
            regex.program.ucp_word = self.word_set;
        }
        const source_literal = if (self.options.fixed_strings or plainLiteral(pattern)) try self.allocator.dupe(u8, pattern) else null;
        errdefer if (source_literal) |bytes| self.allocator.free(bytes);
        const captures = try regexz.Captures.init(self.allocator, regex.program);
        return .{ .regex = regex, .captures = captures, .source_literal = source_literal };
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
