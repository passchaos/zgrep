//! Adapt scoped Rust u flags to regexz's Unicode and byte instructions.
//! Byte programs reuse the bounded VM; no separate regex engine is added.
const std = @import("std");
const regexz = @import("regexz");
const marker_base: u21 = 0xf0000;
const word = "[\\p{Alphabetic}\\p{M}\\p{Nd}\\p{Pc}\\x{200c}\\x{200d}]";
const nonword = "[^\\p{Alphabetic}\\p{M}\\p{Nd}\\p{Pc}\\x{200c}\\x{200d}]";
pub const Options = struct { unicode: bool, insensitive: bool, dotall: bool, crlf: bool };
const State = struct { unicode: bool, insensitive: bool, dotall: bool, extended: bool = false };
const Mask = [4]u64;

pub const Lowered = struct {
    bytes: []u8,
    byte_mode: bool,
    byte_mask: Mask,

    pub fn deinit(self: *Lowered, allocator: std.mem.Allocator) void {
        allocator.free(self.bytes);
    }

    /// Only generated tagged atomic byte atoms turn markers into comparisons.
    /// Natural Unicode literals/classes retain their Unicode interpretation.
    /// Drop derived caches,
    /// whose literal/rune summaries described the temporary marker program.
    /// The generated lazy byte prefix and reset-start preserve full context
    /// while searching continuation-byte positions that regexz otherwise skips.
    pub fn patch(self: Lowered, regex: *regexz.Regex) !usize {
        if (!self.byte_mode) return regex.program.instructions.len;
        const old = regex.program;
        var body_limit: ?usize = null;
        const instructions = @constCast(old.instructions);
        for (instructions, 0..) |*instruction, index| switch (instruction.*) {
            .atomic => |atomic| {
                // A positive empty lookahead is a noncapturing provenance
                // tag emitted only by byteSet. Rust has no user lookahead,
                // and mixed regexz lookarounds are rejected by lower().
                const tag = instructions[atomic.child];
                if (tag != .lookaround or tag.lookaround.negative or tag.lookaround.behind or
                    instructions[tag.lookaround.child] != .sub_accept) continue;
                try patchByteTree(instructions, tag.lookaround.next);
            },
            .reset_start => body_limit = index,
            else => {},
        };
        regex.program = .{
            .instructions = old.instructions,
            .start = old.start,
            .body = old.body,
            .accept = old.accept,
            .capture_count = old.capture_count,
            .extra_slots = old.extra_slots,
            .extended = true,
            .no_start_opt = true,
            .newline = old.newline,
            .notempty = old.notempty,
            .notempty_atstart = old.notempty_atstart,
            .limit_match = old.limit_match,
            .limit_depth = old.limit_depth,
            .limit_heap_choices = old.limit_heap_choices,
            .group_names = old.group_names,
            .ucp_word = old.ucp_word,
            .marks = old.marks,
            .callouts = old.callouts,
            .dispatches = old.dispatches,
        };
        return body_limit orelse error.UnsupportedRegexFeature;
    }
};

pub fn needs(pattern: []const u8, unicode: bool) bool {
    if (!unicode) return true;
    var at: usize = 0;
    while (at + 2 < pattern.len) : (at += 1) {
        if (pattern[at] == '\\') {
            at += 1;
            continue;
        }
        if (pattern[at] != '(' or pattern[at + 1] != '?') continue;
        var end = at + 2;
        var has_u = false;
        while (end < pattern.len and std.mem.indexOfScalar(u8, "uimsxUJnr-", pattern[end]) != null) : (end += 1) has_u = has_u or pattern[end] == 'u';
        if (has_u and end < pattern.len and (pattern[end] == ':' or pattern[end] == ')')) return true;
    }
    return false;
}

pub fn lower(allocator: std.mem.Allocator, pattern: []const u8, options: Options) !Lowered {
    var engine: Lowerer = .{
        .allocator = allocator,
        .pattern = pattern,
        .state = .{ .unicode = options.unicode, .insensitive = options.insensitive, .dotall = options.dotall },
        .crlf = options.crlf,
    };
    errdefer engine.out.deinit(allocator);
    try engine.run();
    if (engine.byte_mode and engine.extended_groups) return error.UnsupportedRegexFeature;
    return .{ .bytes = try engine.out.toOwnedSlice(allocator), .byte_mode = engine.byte_mode, .byte_mask = engine.byte_mask };
}

const Lowerer = struct {
    allocator: std.mem.Allocator,
    pattern: []const u8,
    out: std.ArrayList(u8) = .empty,
    state: State,
    crlf: bool,
    stack: [64]State = undefined,
    depth: usize = 0,
    byte_mode: bool = false,
    extended_groups: bool = false,
    byte_mask: Mask = @splat(0),

    fn append(self: *Lowerer, text: []const u8) !void {
        try self.out.appendSlice(self.allocator, text);
    }
    fn push(self: *Lowerer) !void {
        if (self.depth == self.stack.len) return error.RegexLimitExceeded;
        self.stack[self.depth] = self.state;
        self.depth += 1;
    }
    fn run(self: *Lowerer) !void {
        var at: usize = 0;
        var quoted = false;
        while (at < self.pattern.len) {
            const byte = self.pattern[at];
            if (byte == '\\') {
                if (at + 1 == self.pattern.len) return error.InvalidRegex;
                const escaped_byte = self.pattern[at + 1];
                if (!quoted and escaped_byte == 'Q') {
                    quoted = true;
                    at += 2;
                    continue;
                }
                if (quoted and escaped_byte == 'E') {
                    quoted = false;
                    at += 2;
                    continue;
                }
                if (!quoted) {
                    try self.escape(&at);
                    continue;
                }
            }
            if (quoted) {
                try self.literal(&at, true);
                continue;
            }
            if (self.state.extended and byte == '#') {
                const end = std.mem.indexOfScalarPos(u8, self.pattern, at, '\n') orelse self.pattern.len;
                try self.append(self.pattern[at..end]);
                at = end;
                continue;
            }
            if (self.state.extended and std.ascii.isWhitespace(byte)) {
                try self.out.append(self.allocator, byte);
                at += 1;
                continue;
            }
            if (byte == '(') {
                if (try self.flags(&at)) continue;
                if (std.mem.startsWith(u8, self.pattern[at..], "(?#")) {
                    const end = std.mem.indexOfScalarPos(u8, self.pattern, at + 3, ')') orelse return error.InvalidRegex;
                    try self.append(self.pattern[at .. end + 1]);
                    at = end + 1;
                    continue;
                }
                if (at + 1 < self.pattern.len and self.pattern[at + 1] == '*') return error.UnsupportedRegexFeature;
                var end = at + 1;
                if (std.mem.startsWith(u8, self.pattern[at..], "(?P<")) {
                    end = (std.mem.indexOfScalarPos(u8, self.pattern, at + 4, '>') orelse return error.InvalidRegex) + 1;
                } else if (std.mem.startsWith(u8, self.pattern[at..], "(?<") and at + 3 < self.pattern.len and self.pattern[at + 3] != '=' and self.pattern[at + 3] != '!') {
                    end = (std.mem.indexOfScalarPos(u8, self.pattern, at + 3, '>') orelse return error.InvalidRegex) + 1;
                } else if (std.mem.startsWith(u8, self.pattern[at..], "(?")) {
                    if (at + 2 < self.pattern.len and self.pattern[at + 2] == ':') end = at + 3 else if (!self.state.unicode) return error.UnsupportedRegexFeature;
                    if (end == at + 1) self.extended_groups = true;
                }
                try self.push();
                try self.append(self.pattern[at..end]);
                at = end;
                continue;
            }
            if (byte == ')') {
                if (self.depth == 0) return error.InvalidRegex;
                self.depth -= 1;
                self.state = self.stack[self.depth];
                try self.out.append(self.allocator, byte);
                at += 1;
                continue;
            }
            if (byte == '[') {
                const end = try classEnd(self.pattern, at);
                if (self.state.unicode) try self.unicodeClass(self.pattern[at..end]) else try self.byteClass(self.pattern[at..end]);
                at = end;
                continue;
            }
            if (byte == '.' and !self.state.unicode) {
                var allowed: [256]bool = @splat(true);
                if (!self.state.dotall) {
                    allowed['\n'] = false;
                    if (self.crlf) allowed['\r'] = false;
                }
                try self.byteSet(allowed);
                at += 1;
                continue;
            }
            if (byte == '{') {
                if (at + 1 < self.pattern.len and (std.ascii.isDigit(self.pattern[at + 1]) or self.pattern[at + 1] == ',')) {
                    const end = std.mem.indexOfScalarPos(u8, self.pattern, at + 1, '}') orelse return error.InvalidRegex;
                    try self.append(self.pattern[at .. end + 1]);
                    at = end + 1;
                    continue;
                }
            }
            if (std.mem.indexOfScalar(u8, "*+?|.^$}", byte) != null) {
                try self.out.append(self.allocator, byte);
                at += 1;
                continue;
            }
            try self.literal(&at, false);
        }
        if (self.depth != 0) return error.InvalidRegex;
    }

    fn flags(self: *Lowerer, at: *usize) !bool {
        if (!std.mem.startsWith(u8, self.pattern[at.*..], "(?")) return false;
        var end = at.* + 2;
        var state = self.state;
        var negative = false;
        var seen = false;
        var positive: [16]u8 = undefined;
        var minus: [16]u8 = undefined;
        var npositive: usize = 0;
        var nminus: usize = 0;
        var negative_flags: usize = 0;
        while (end < self.pattern.len) : (end += 1) {
            const flag = self.pattern[end];
            if (flag == '-') {
                if (negative) return error.InvalidRegex;
                negative = true;
                continue;
            }
            if (std.mem.indexOfScalar(u8, "uimsxUJnr", flag) == null) break;
            seen = true;
            if (negative) negative_flags += 1;
            switch (flag) {
                'u' => state.unicode = !negative,
                'i' => state.insensitive = !negative,
                's' => state.dotall = !negative,
                'x' => state.extended = !negative,
                'r' => return error.UnsupportedRegexFeature,
                else => {},
            }
            if (flag == 'u') continue;
            if (negative) {
                if (nminus == minus.len) return error.InvalidRegex;
                minus[nminus] = flag;
                nminus += 1;
            } else {
                if (npositive == positive.len) return error.InvalidRegex;
                positive[npositive] = flag;
                npositive += 1;
            }
        }
        if (!seen or end == self.pattern.len or (self.pattern[end] != ')' and self.pattern[end] != ':')) return false;
        if (negative and negative_flags == 0) return error.InvalidRegex;
        const scoped = self.pattern[end] == ':';
        if (scoped) try self.push();
        try self.append("(?");
        try self.append(positive[0..npositive]);
        if (nminus != 0) {
            try self.append("-");
            try self.append(minus[0..nminus]);
        }
        if (npositive == 0 and nminus == 0) {
            try self.append(if (scoped) ":" else ":)");
        } else try self.append(if (scoped) ":" else ")");
        self.state = state;
        at.* = end + 1;
        return true;
    }

    fn literal(self: *Lowerer, at: *usize, quoted: bool) !void {
        const value = try scalar(self.pattern, at);
        if (!self.state.unicode) {
            var encoded: [4]u8 = undefined;
            const length = try std.unicode.utf8Encode(value, &encoded);
            for (encoded[0..length]) |byte| try self.byteLiteral(byte);
        } else {
            var buffer: [16]u8 = undefined;
            if (quoted) try self.append(try std.fmt.bufPrint(&buffer, "\\x{{{x}}}", .{value})) else {
                var encoded: [4]u8 = undefined;
                const length = try std.unicode.utf8Encode(value, &encoded);
                try self.append(encoded[0..length]);
            }
        }
    }
    fn escape(self: *Lowerer, at: *usize) !void {
        const begin = at.*;
        const escape_byte = self.pattern[begin + 1];
        at.* += 2;
        if (escape_byte == 'x' or escape_byte == 'u' or escape_byte == 'U') {
            const braced = at.* < self.pattern.len and self.pattern[at.*] == '{';
            const value = try hex(self.pattern, at, escape_byte);
            if (!self.state.unicode and escape_byte == 'x' and !braced) return self.byteLiteral(@intCast(value));
            if (!self.state.unicode) {
                var encoded: [4]u8 = undefined;
                const length = try std.unicode.utf8Encode(value, &encoded);
                for (encoded[0..length]) |byte| try self.byteLiteral(byte);
            } else {
                var buffer: [16]u8 = undefined;
                try self.append(try std.fmt.bufPrint(&buffer, "\\x{{{x}}}", .{value}));
            }
            return;
        }
        if (std.mem.indexOfScalar(u8, "wWdDsS", escape_byte) != null) {
            if (self.state.unicode) {
                try self.append(if (escape_byte == 'w') word else if (escape_byte == 'W') nonword else self.pattern[begin..at.*]);
            } else {
                var allowed: [256]bool = undefined;
                for (&allowed, 0..) |*present, byte| {
                    const b: u8 = @intCast(byte);
                    const positive = switch (std.ascii.toLower(escape_byte)) {
                        'w' => std.ascii.isAlphanumeric(b) or b == '_',
                        'd' => std.ascii.isDigit(b),
                        else => std.mem.indexOfScalar(u8, "\t\n\x0b\x0c\r ", b) != null,
                    };
                    present.* = positive != std.ascii.isUpper(escape_byte);
                }
                try self.byteSet(allowed);
            }
            return;
        }
        if (escape_byte == 'b' or escape_byte == 'B') {
            if (!self.state.unicode) {
                self.byte_mode = true;
                try self.append(if (escape_byte == 'b') "(?aW:\\b)" else "(?aW:\\B)");
            } else {
                // Unicode boundaries must not split a valid UTF-8 scalar.
                // A boundary may sit beside invalid bytes when its other
                // side is a word rune; a non-boundary requires valid sides.
                if (escape_byte == 'b') try self.append("(?:(?<=[\\s\\S])|(?=[\\s\\S])|\\A|\\z)\\b") else try self.append("(?:(?<=[\\s\\S])|\\A)(?:(?=[\\s\\S])|\\z)\\B");
            }
            return;
        }
        if (escape_byte == 'p' or escape_byte == 'P') {
            if (!self.state.unicode) return error.UnsupportedRegexFeature;
            if (at.* < self.pattern.len and self.pattern[at.*] == '{') at.* = (std.mem.indexOfScalarPos(u8, self.pattern, at.* + 1, '}') orelse return error.InvalidRegex) + 1 else if (at.* < self.pattern.len) at.* += 1;
            try self.append(self.pattern[begin..at.*]);
            return;
        }
        if (std.mem.indexOfScalar(u8, "KgkNRX", escape_byte) != null) return error.UnsupportedRegexFeature;
        if (!self.state.unicode) {
            const value: u8 = switch (escape_byte) {
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                'v' => 11,
                'f' => 12,
                'a' => 7,
                'C' => {
                    try self.byteSet(@splat(true));
                    return;
                },
                else => if (std.ascii.isAlphanumeric(escape_byte)) return error.UnsupportedRegexFeature else escape_byte,
            };
            try self.byteLiteral(value);
        } else try self.append(self.pattern[begin..at.*]);
    }

    fn byteLiteral(self: *Lowerer, byte: u8) !void {
        var allowed: [256]bool = @splat(false);
        allowed[byte] = true;
        try self.byteSet(allowed);
    }
    fn byteSet(self: *Lowerer, initial: [256]bool) !void {
        var allowed = initial;
        if (self.state.insensitive) for ('A'..'Z' + 1) |upper| {
            const lower_byte = upper + 32;
            if (allowed[upper] or allowed[lower_byte]) {
                allowed[upper] = true;
                allowed[lower_byte] = true;
            }
        };
        self.byte_mode = true;
        for (allowed, 0..) |present, byte| if (present) {
            self.byte_mask[byte >> 6] |= @as(u64, 1) << @intCast(byte & 63);
        };
        const all_high = for (allowed[128..]) |present| {
            if (!present) break false;
        } else true;
        try self.append("(?-i:");
        if (all_high) {
            var excluded: [256]bool = @splat(false);
            for (0..128) |byte| excluded[byte] = !allowed[byte];
            const any_excluded = std.mem.indexOfScalar(bool, excluded[0..128], true) != null;
            if (any_excluded) {
                try self.append("(?!");
                try self.asciiSet(excluded);
                try self.append(")");
            }
            try self.append("\\C");
        } else {
            const has_markers = std.mem.indexOfScalar(bool, allowed[128..], true) != null;
            // Keep the whole byte class separate from adjacent Unicode
            // alternatives. The empty lookahead tags its instruction tree
            // without adding a capture or consuming input. Keeping the class
            // alternatives together also preserves compile-time byte bans.
            try self.append(if (has_markers) "(?>(?=)(?:" else "(?:");
            var emitted = false;
            if (std.mem.indexOfScalar(bool, allowed[0..128], true) != null) {
                try self.asciiSet(allowed);
                emitted = true;
            }
            for (128..256) |byte| if (allowed[byte]) {
                if (emitted) try self.append("|");
                var buffer: [20]u8 = undefined;
                try self.append(try std.fmt.bufPrint(&buffer, "\\x{{{x}}}", .{marker_base + byte}));
                emitted = true;
            };
            if (!emitted) try self.append("(?!)");
            try self.append(if (has_markers) "))" else ")");
        }
        try self.append(")");
    }
    fn asciiSet(self: *Lowerer, allowed: [256]bool) !void {
        try self.append("[");
        var byte: usize = 0;
        while (byte < 128) {
            if (!allowed[byte]) {
                byte += 1;
                continue;
            }
            const first = byte;
            while (byte + 1 < 128 and allowed[byte + 1]) byte += 1;
            var buffer: [32]u8 = undefined;
            if (byte == first) try self.append(try std.fmt.bufPrint(&buffer, "\\x{{{x}}}", .{first})) else try self.append(try std.fmt.bufPrint(&buffer, "\\x{{{x}}}-\\x{{{x}}}", .{ first, byte }));
            byte += 1;
        }
        try self.append("]");
    }

    fn unicodeClass(self: *Lowerer, text: []const u8) !void {
        var at: usize = 0;
        while (at < text.len) {
            if (text[at] == '\\' and at + 1 < text.len) {
                const escape_byte = text[at + 1];
                if (escape_byte == 'w' or escape_byte == 'W') {
                    try self.append(if (escape_byte == 'w') word else nonword);
                    at += 2;
                    continue;
                }
                if (escape_byte == 'u' or escape_byte == 'U' or escape_byte == 'x') {
                    at += 2;
                    const value = try hex(text, &at, escape_byte);
                    var buffer: [16]u8 = undefined;
                    try self.append(try std.fmt.bufPrint(&buffer, "\\x{{{x}}}", .{value}));
                    continue;
                }
                try self.append(text[at..][0..2]);
                at += 2;
                continue;
            }
            if (text[at] >= 128) {
                const start = at;
                _ = try scalar(text, &at);
                try self.append(text[start..at]);
            } else {
                try self.out.append(self.allocator, text[at]);
                at += 1;
            }
        }
    }
    fn byteClass(self: *Lowerer, text: []const u8) !void {
        var at: usize = 0;
        var normalized: std.ArrayList(u8) = .empty;
        defer normalized.deinit(self.allocator);
        while (at < text.len) {
            if (text[at] >= 128) return error.InvalidRegex;
            if (text[at] == '\\' and at + 1 < text.len) {
                const escape_byte = text[at + 1];
                if (escape_byte == 'p' or escape_byte == 'P') return error.UnsupportedRegexFeature;
                if (escape_byte == 'x' or escape_byte == 'u' or escape_byte == 'U') {
                    const begin = at;
                    at += 2;
                    const braced = at < text.len and text[at] == '{';
                    const value = try hex(text, &at, escape_byte);
                    if (value > 255 or ((escape_byte != 'x' or braced) and value >= 128)) return error.InvalidRegex;
                    _ = begin;
                    var buffer: [16]u8 = undefined;
                    try normalized.appendSlice(self.allocator, try std.fmt.bufPrint(&buffer, "\\x{{{x}}}", .{value}));
                    continue;
                }
                try normalized.appendSlice(self.allocator, text[at..][0..2]);
                at += 2;
                continue;
            }
            try normalized.append(self.allocator, text[at]);
            at += 1;
        }
        var regex = try regexz.Regex.init(self.allocator, normalized.items, .{});
        defer regex.deinit();
        var allowed: [256]bool = @splat(false);
        var found = false;
        for (regex.program.instructions) |instruction| switch (instruction) {
            .consume => |consume| {
                for (&allowed, 0..) |*present, byte| present.* = consume.set.matches(@intCast(byte));
                found = true;
            },
            .literal_byte => |atom| {
                allowed[atom.value] = true;
                found = true;
            },
            .literal_rune => |atom| {
                if (atom.value > 255) return error.InvalidRegex;
                allowed[atom.value] = true;
                found = true;
            },
            else => {},
        };
        if (!found) return error.UnsupportedRegexFeature;
        try self.byteSet(allowed);
    }
};

fn scalar(text: []const u8, at: *usize) !u21 {
    const length = std.unicode.utf8ByteSequenceLength(text[at.*]) catch return error.InvalidRegex;
    if (length > text.len - at.*) return error.InvalidRegex;
    const value = std.unicode.utf8Decode(text[at.*..][0..length]) catch return error.InvalidRegex;
    at.* += length;
    return value;
}
fn hex(text: []const u8, at: *usize, escape_byte: u8) !u21 {
    const braced = at.* < text.len and text[at.*] == '{';
    if (braced) at.* += 1;
    const begin = at.*;
    const width: usize = if (escape_byte == 'x') 2 else if (escape_byte == 'u') 4 else 8;
    while (at.* < text.len and (if (braced) text[at.*] != '}' else at.* - begin < width)) at.* += 1;
    if (braced) {
        if (at.* == text.len) return error.InvalidRegex;
    } else if (at.* - begin != width) return error.InvalidRegex;
    const value = std.fmt.parseInt(u21, text[begin..at.*], 16) catch return error.InvalidRegex;
    if (!std.unicode.utf8ValidCodepoint(value)) return error.InvalidRegex;
    if (braced) at.* += 1;
    return value;
}
fn classEnd(text: []const u8, begin: usize) !usize {
    var depth: usize = 1;
    var at = begin + 1;
    while (at < text.len) : (at += 1) {
        if (text[at] == '\\') {
            at += 1;
            continue;
        }
        if (text[at] == '[') depth += 1;
        if (text[at] == ']') {
            depth -= 1;
            if (depth == 0) return at + 1;
        }
    }
    return error.InvalidRegex;
}
fn isMarker(value: u21) bool {
    return value >= marker_base and value < marker_base + 256;
}

/// The compiler emits a tagged byte atom as one class leaf or an alternation
/// of leaves, all ending at sub_accept. Check that invariant before modifying
/// instructions; no Unicode set outside this generated tree is inspected.
fn patchByteTree(instructions: []regexz.model.Instruction, index: usize) regexz.Error!void {
    switch (instructions[index]) {
        .split => |split| {
            if (!split.alternation) return error.UnsupportedRegexFeature;
            try patchByteTree(instructions, split.left);
            try patchByteTree(instructions, split.right);
        },
        .literal_rune => |literal| {
            if (!isMarker(literal.value) or instructions[literal.next] != .sub_accept) return error.UnsupportedRegexFeature;
            instructions[index] = .{ .literal_byte = .{ .value = @intCast(literal.value - marker_base), .next = literal.next } };
        },
        .literal_byte => |literal| {
            if (instructions[literal.next] != .sub_accept) return error.UnsupportedRegexFeature;
        },
        .consume => |consume| {
            if (!consume.set.ascii_only or instructions[consume.next] != .sub_accept) return error.UnsupportedRegexFeature;
        },
        else => return error.UnsupportedRegexFeature,
    }
}
