//! Adapt Rust flags to regexz's Unicode and byte instructions.
//! Byte programs reuse the bounded VM; no separate regex engine is added.
const std = @import("std");
const regexz = @import("regexz");
const marker_base: u21 = 0xf0000;
const word = "[\\p{Alphabetic}\\p{M}\\p{Nd}\\p{Pc}\\x{200c}\\x{200d}]";
const nonword = "[^\\p{Alphabetic}\\p{M}\\p{Nd}\\p{Pc}\\x{200c}\\x{200d}]";
/// Unicode non-boundaries and CLI word halves must distinguish an invalid
/// UTF-8 neighbour from a decoded non-word scalar. These guards also reject
/// continuation positions.
/// Keep them in the VM so a rejected end can retry an alternative at the
/// same start, before Matcher applies its final adjacency check.
pub const scalar_before = "(?:(?<=[\\s\\S])|\\A)";
pub const scalar_after = "(?:(?=[\\s\\S])|\\z)";
pub const Options = struct {
    unicode: bool,
    insensitive: bool,
    dotall: bool,
    crlf: bool,
    /// Regex m, independently of the CLI's multiline search mode.
    multiline: bool = true,
    /// LF normally, or the configured line terminator for line searches.
    /// Rust's R assertions ignore this option.
    terminator: u8 = '\n',
};
const State = struct { unicode: bool, insensitive: bool, dotall: bool, crlf: bool, multiline: bool, extended: bool = false };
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

/// Normalized parser source plus typed atoms. Spans address bytes in this
/// source, after scope/class rewriting, and borrow no input pattern storage.
/// The compiler owns its resulting program; this adapter owns only these two
/// slices. Consumption bans belong to SourceBridge's semantic AST config.
pub const Bridged = struct {
    bytes: []u8,
    atoms: []regexz.AtomSpan,
    byte_mode: bool,
    byte_mask: Mask,

    pub fn deinit(self: *Bridged, allocator: std.mem.Allocator) void {
        allocator.free(self.bytes);
        allocator.free(self.atoms);
    }

    pub fn bridge(self: Bridged, config: regexz.source_bridge.Config) regexz.SourceBridge {
        return .{ .source = self.bytes, .atoms = self.atoms, .config = config };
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
        if (pattern[at] == '[' and pattern[at + 1] == ':') return true;
        if (pattern[at] != '(' or pattern[at + 1] != '?') continue;
        var end = at + 2;
        while (end < pattern.len and std.mem.indexOfScalar(u8, "uimsxUR-", pattern[end]) != null) : (end += 1) {}
        if (end > at + 2 and end < pattern.len and (pattern[end] == ':' or pattern[end] == ')')) return true;
    }
    return false;
}

pub fn lower(allocator: std.mem.Allocator, pattern: []const u8, options: Options) !Lowered {
    var engine: Lowerer = .{
        .allocator = allocator,
        .pattern = pattern,
        .state = .{ .unicode = options.unicode, .insensitive = options.insensitive, .dotall = options.dotall, .crlf = options.crlf, .multiline = options.multiline },
        .terminator = options.terminator,
    };
    errdefer engine.out.deinit(allocator);
    defer engine.spill.deinit(allocator);
    try engine.run();
    if (engine.byte_mode and engine.extended_groups) return error.UnsupportedRegexFeature;
    return .{ .bytes = try engine.out.toOwnedSlice(allocator), .byte_mode = engine.byte_mode, .byte_mask = engine.byte_mask };
}

/// Reuse the legacy flag/class scanner while emitting native linear atoms.
/// CLI wrappers and capture-name rewriting are supplied by the caller; any
/// added source prefix must shift the returned spans by its byte length.
pub fn lowerBridged(allocator: std.mem.Allocator, pattern: []const u8, options: Options) !Bridged {
    var engine: Lowerer = .{
        .allocator = allocator,
        .pattern = pattern,
        .state = .{ .unicode = options.unicode, .insensitive = options.insensitive, .dotall = options.dotall, .crlf = options.crlf, .multiline = options.multiline },
        .terminator = options.terminator,
        .bridge_mode = true,
    };
    errdefer engine.out.deinit(allocator);
    errdefer engine.atoms.deinit(allocator);
    defer engine.spill.deinit(allocator);
    try engine.run();
    if (engine.extended_groups) return error.UnsupportedRegexFeature;
    const bytes = try engine.out.toOwnedSlice(allocator);
    errdefer allocator.free(bytes);
    return .{
        .bytes = bytes,
        .atoms = try engine.atoms.toOwnedSlice(allocator),
        .byte_mode = engine.byte_mode,
        .byte_mask = engine.byte_mask,
    };
}

const Lowerer = struct {
    allocator: std.mem.Allocator,
    pattern: []const u8,
    out: std.ArrayList(u8) = .empty,
    bridge_mode: bool = false,
    atoms: std.ArrayList(regexz.AtomSpan) = .empty,
    state: State,
    terminator: u8,
    stack: [64]State = undefined,
    /// States beyond the inline stack. Rust accepts 249 nested groups, so the
    /// flag scope cannot keep its former 64-level ceiling.
    spill: std.ArrayList(State) = .empty,
    depth: usize = 0,
    byte_mode: bool = false,
    extended_groups: bool = false,
    byte_mask: Mask = @splat(0),

    fn append(self: *Lowerer, text: []const u8) !void {
        try self.out.appendSlice(self.allocator, text);
    }
    fn native(self: *Lowerer, atom: regexz.model.NativeAtom) !void {
        const start = self.out.items.len;
        // A parser-safe complete atom outside classes; its meaning comes
        // solely from the exact span, not from any special Unicode marker.
        try self.append(".");
        try self.atoms.append(self.allocator, .{ .start = start, .end = self.out.items.len, .atom = atom });
    }
    fn assertion(self: *Lowerer, kind: regexz.native_types.Kind) !void {
        try self.native(.{ .assertion = .{ .kind = kind, .terminator = self.terminator } });
    }
    fn push(self: *Lowerer) !void {
        if (self.depth < self.stack.len) {
            self.stack[self.depth] = self.state;
        } else try self.spill.append(self.allocator, self.state);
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
            if (self.state.extended and try skipExtended(self.pattern, &at)) continue;
            if (byte == '(') {
                var header = at + 1;
                if (self.state.extended) while (header < self.pattern.len and try skipExtended(self.pattern, &header)) {};
                if (try self.flags(&at, header)) continue;
                if (std.mem.startsWith(u8, self.pattern[at..], "(?#")) {
                    const end = std.mem.indexOfScalarPos(u8, self.pattern, at + 3, ')') orelse return error.InvalidRegex;
                    try self.append(self.pattern[at .. end + 1]);
                    at = end + 1;
                    continue;
                }
                if (header < self.pattern.len and self.pattern[header] == '*') return error.UnsupportedRegexFeature;
                var end = header;
                if (std.mem.startsWith(u8, self.pattern[header..], "?P<")) {
                    end = (std.mem.indexOfScalarPos(u8, self.pattern, header + 3, '>') orelse return error.InvalidRegex) + 1;
                } else if (std.mem.startsWith(u8, self.pattern[header..], "?<") and header + 2 < self.pattern.len and self.pattern[header + 2] != '=' and self.pattern[header + 2] != '!') {
                    end = (std.mem.indexOfScalarPos(u8, self.pattern, header + 2, '>') orelse return error.InvalidRegex) + 1;
                } else if (std.mem.startsWith(u8, self.pattern[header..], "?")) {
                    if (header + 1 < self.pattern.len and self.pattern[header + 1] == ':') end = header + 2 else if (!self.state.unicode) return error.UnsupportedRegexFeature;
                    if (end == header) self.extended_groups = true;
                }
                try self.push();
                try self.append("(");
                try self.append(self.pattern[header..end]);
                at = end;
                continue;
            }
            if (byte == ')') {
                if (self.depth == 0) return error.InvalidRegex;
                self.depth -= 1;
                self.state = if (self.depth < self.stack.len)
                    self.stack[self.depth]
                else
                    self.spill.items[self.depth - self.stack.len];
                try self.out.append(self.allocator, byte);
                at += 1;
                continue;
            }
            if (byte == '[') {
                const end = try classEnd(self.allocator, self.pattern, at, self.state.extended);
                var normalized: std.ArrayList(u8) = .empty;
                defer normalized.deinit(self.allocator);
                const text = if (self.state.extended) blk: {
                    try self.normalizeExtended(&normalized, self.pattern[at..end]);
                    break :blk normalized.items;
                } else self.pattern[at..end];
                if (self.state.unicode) try self.unicodeClass(text) else try self.byteClass(text);
                at = end;
                continue;
            }
            if (byte == '.') {
                try self.dot();
                at += 1;
                continue;
            }
            if (byte == '^' or byte == '$') {
                try self.anchor(byte);
                at += 1;
                continue;
            }
            if (byte == '{') {
                const end = try self.repeatEnd(at);
                if (self.state.extended) try self.normalizeExtended(&self.out, self.pattern[at..end]) else try self.append(self.pattern[at..end]);
                at = end;
                continue;
            }
            if (std.mem.indexOfScalar(u8, "*+?|}", byte) != null) {
                try self.out.append(self.allocator, byte);
                at += 1;
                continue;
            }
            try self.literal(&at, false);
        }
        if (self.depth != 0) return error.InvalidRegex;
    }

    fn flags(self: *Lowerer, at: *usize, header: usize) !bool {
        if (header >= self.pattern.len or self.pattern[header] != '?') return false;
        var end = header + 1;
        var state = self.state;
        var negative = false;
        var seen = false;
        var positive: [7]u8 = undefined;
        var minus: [7]u8 = undefined;
        var npositive: usize = 0;
        var nminus: usize = 0;
        var negative_flags: usize = 0;
        var seen_flags: u8 = 0;
        while (end < self.pattern.len) : (end += 1) {
            const flag = self.pattern[end];
            if (flag == '-') {
                if (negative) return error.InvalidRegex;
                negative = true;
                continue;
            }
            const flag_index = std.mem.indexOfScalar(u8, "uimsxUR", flag) orelse break;
            const flag_mask = @as(u8, 1) << @intCast(flag_index);
            if (seen_flags & flag_mask != 0) return error.InvalidRegex;
            seen_flags |= flag_mask;
            seen = true;
            if (negative) negative_flags += 1;
            switch (flag) {
                'u' => state.unicode = !negative,
                'i' => state.insensitive = !negative,
                's' => state.dotall = !negative,
                'm' => state.multiline = !negative,
                'x' => state.extended = !negative,
                'R' => state.crlf = !negative,
                else => {},
            }
            // x is removed here: Rust also ignores whitespace and comments
            // inside classes, and Unicode whitespace, unlike PCRE2 x/xx.
            if (flag == 'u' or flag == 'R' or flag == 'x') continue;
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
        if (!seen) {
            if (negative and end < self.pattern.len and (self.pattern[end] == ')' or self.pattern[end] == ':')) return error.InvalidRegex;
            return false;
        }
        if (end == self.pattern.len or (self.pattern[end] != ')' and self.pattern[end] != ':')) return false;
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

    fn dot(self: *Lowerer) !void {
        if (self.state.unicode) {
            try self.append(if (self.state.dotall) "[\\s\\S]" else if (self.state.crlf) "[^\\r\\n]" else "[^\\n]");
        } else {
            var allowed: [256]bool = @splat(true);
            if (!self.state.dotall) {
                allowed['\n'] = false;
                if (self.state.crlf) allowed['\r'] = false;
            }
            try self.byteSet(allowed);
        }
    }

    fn anchor(self: *Lowerer, byte: u8) !void {
        if (self.bridge_mode) {
            return self.assertion(if (!self.state.multiline)
                (if (byte == '^') .start_text else .end_text)
            else if (self.state.crlf)
                (if (byte == '^') .start_crlf else .end_crlf)
            else
                (if (byte == '^') .start_line else .end_line));
        }
        if (!self.state.multiline) return self.append(if (byte == '^') "\\A" else "\\z");
        if (self.state.crlf) {
            // CR, LF and CRLF are line breaks, with no position between
            // the CR and LF of a pair. The configured terminator is ignored.
            try self.append(if (byte == '^') "(?:\\A|(?<=\\n)|(?<=\\r)(?!\\n))" else "(?:\\z|(?=\\r)|(?<!\\r)(?=\\n))");
        } else {
            var buffer: [48]u8 = undefined;
            try self.append(if (byte == '^') try std.fmt.bufPrint(&buffer, "(?:\\A|(?<=\\x{{{x}}}))", .{self.terminator}) else try std.fmt.bufPrint(&buffer, "(?:\\z|(?=\\x{{{x}}}))", .{self.terminator}));
        }
    }

    fn normalizeExtended(self: *Lowerer, out: *std.ArrayList(u8), text: []const u8) !void {
        var at: usize = 0;
        while (at < text.len) {
            if (text[at] == '\\') {
                if (at + 1 >= text.len) return error.InvalidRegex;
                const begin = at;
                at += 1;
                _ = try scalar(text, &at);
                try out.appendSlice(self.allocator, text[begin..at]);
            } else if (!try skipExtended(text, &at)) {
                const begin = at;
                _ = try scalar(text, &at);
                try out.appendSlice(self.allocator, text[begin..at]);
            }
        }
    }

    fn repeatEnd(self: *Lowerer, begin: usize) !usize {
        var at = begin + 1;
        while (at < self.pattern.len) {
            if (self.state.extended and try skipExtended(self.pattern, &at)) continue;
            if (self.pattern[at] == '}') return at + 1;
            at += 1;
        }
        return error.InvalidRegex;
    }

    fn literal(self: *Lowerer, at: *usize, quoted: bool) !void {
        const value = try scalar(self.pattern, at);
        if (!self.state.unicode) {
            try self.byteScalar(value);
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
            if (self.state.extended) while (at.* < self.pattern.len and try skipExtended(self.pattern, at)) {};
            const braced = at.* < self.pattern.len and self.pattern[at.*] == '{';
            const value = try hex(self.pattern, at, escape_byte, self.state.extended);
            if (!self.state.unicode and escape_byte == 'x' and !braced) return self.byteLiteral(@intCast(value));
            if (!self.state.unicode) {
                try self.byteScalar(value);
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
            if (self.bridge_mode) {
                if (!self.state.unicode) self.byte_mode = true;
                return self.assertion(if (self.state.unicode)
                    (if (escape_byte == 'b') .word_boundary_unicode else .not_word_boundary_unicode)
                else
                    (if (escape_byte == 'b') .word_boundary_ascii else .not_word_boundary_ascii));
            }
            if (!self.state.unicode) {
                self.byte_mode = true;
                try self.append(if (escape_byte == 'b') "(?aW:\\b)" else "(?aW:\\B)");
            } else {
                // Native Unicode b uses Rust's bounded reverse decoder,
                // including its boundary beside malformed continuation bytes.
                // B instead requires decoded neighbours on both sides.
                if (escape_byte == 'b') try self.append("\\b") else try self.append(scalar_before ++ scalar_after ++ "\\B");
            }
            return;
        }
        if (escape_byte == 'p' or escape_byte == 'P') {
            if (!self.state.unicode) return error.UnsupportedRegexFeature;
            if (self.state.extended) while (at.* < self.pattern.len and try skipExtended(self.pattern, at)) {};
            if (at.* < self.pattern.len and self.pattern[at.*] == '{') {
                const property = at.*;
                at.* += 1;
                while (at.* < self.pattern.len) {
                    if (self.state.extended and try skipExtended(self.pattern, at)) continue;
                    if (self.pattern[at.*] == '}') break;
                    at.* += 1;
                }
                if (at.* == self.pattern.len) return error.InvalidRegex;
                at.* += 1;
                try self.append(self.pattern[begin..][0..2]);
                if (self.state.extended) try self.normalizeExtended(&self.out, self.pattern[property..at.*]) else try self.append(self.pattern[property..at.*]);
            } else {
                if (at.* == self.pattern.len) return error.InvalidRegex;
                try self.append(self.pattern[begin..][0..2]);
                try self.append(self.pattern[at.*..][0..1]);
                at.* += 1;
            }
            return;
        }
        // Text assertions are independent of Unicode mode. Treating these
        // letters as byte literals rejected valid mixed/byte expressions.
        if (escape_byte == 'A' or escape_byte == 'z') {
            if (self.bridge_mode) return self.assertion(if (escape_byte == 'A') .start_text else .end_text);
            return self.append(self.pattern[begin..at.*]);
        }
        if (std.ascii.isDigit(escape_byte) or std.mem.indexOfScalar(u8, "CKgkNRX", escape_byte) != null) return error.UnsupportedRegexFeature;
        if (!self.state.unicode) {
            const value: u8 = switch (escape_byte) {
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                'v' => 11,
                'f' => 12,
                'a' => 7,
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
    fn byteScalar(self: *Lowerer, value: u21) !void {
        var encoded: [4]u8 = undefined;
        const length = try std.unicode.utf8Encode(value, &encoded);
        // One Rust scalar remains one atom even when its UTF-8 bytes use
        // several VM instructions. Quantifiers apply to the complete scalar.
        if (length > 1) try self.append("(?:");
        for (encoded[0..length]) |byte| try self.byteLiteral(byte);
        if (length > 1) try self.append(")");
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
        var mask: Mask = @splat(0);
        for (allowed, 0..) |present, byte| if (present) {
            const bit = @as(u64, 1) << @intCast(byte & 63);
            mask[byte >> 6] |= bit;
            self.byte_mask[byte >> 6] |= bit;
        };
        if (self.bridge_mode) return self.native(.{ .byte_set = mask });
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
            // Rust POSIX classes are ASCII even in a Unicode expression.
            // regexz's UCP option also expands POSIX classes, so materialize
            // their ASCII ranges before handing the class algebra to it.
            // Only a nested [:name:] is POSIX; [:alpha:] on its own is an
            // ordinary class containing colons and the name's letters.
            if (at != 0 and std.mem.startsWith(u8, text[at..], "[:")) {
                const end = std.mem.indexOfPos(u8, text, at + 2, ":]") orelse return error.InvalidRegex;
                var name = text[at + 2 .. end];
                const negated = name.len != 0 and name[0] == '^';
                if (negated) name = name[1..];
                const contents = posixContents(name) orelse return error.InvalidRegex;
                try self.append(if (negated) "[^" else "[");
                try self.append(contents);
                try self.append("]");
                at = end + 2;
                continue;
            }
            if (text[at] == '\\' and at + 1 < text.len) {
                const escape_byte = text[at + 1];
                if (escape_byte == 'w' or escape_byte == 'W') {
                    try self.append(if (escape_byte == 'w') word else nonword);
                    at += 2;
                    continue;
                }
                if (escape_byte == 'u' or escape_byte == 'U' or escape_byte == 'x') {
                    at += 2;
                    const value = try hex(text, &at, escape_byte, false);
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
        // Fold each class operand before negation and set algebra. Folding
        // the final complement would put an excluded lowercase letter back
        // when its uppercase counterpart was present. regexz's r flag keeps
        // this byte-class fold ASCII, as required by Rust's disabled u mode.
        if (self.state.insensitive) try normalized.appendSlice(self.allocator, "(?ir:");
        while (at < text.len) {
            if (text[at] >= 128) return error.InvalidRegex;
            if (text[at] == '\\' and at + 1 < text.len) {
                const escape_byte = text[at + 1];
                if (escape_byte == 'p' or escape_byte == 'P') return error.UnsupportedRegexFeature;
                if (escape_byte == 'x' or escape_byte == 'u' or escape_byte == 'U') {
                    const begin = at;
                    at += 2;
                    const braced = at < text.len and text[at] == '{';
                    const value = try hex(text, &at, escape_byte, false);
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
        if (self.state.insensitive) try normalized.append(self.allocator, ')');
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

fn posixContents(name: []const u8) ?[]const u8 {
    const Entry = struct { name: []const u8, contents: []const u8 };
    for ([_]Entry{
        .{ .name = "alnum", .contents = "0-9A-Za-z" },
        .{ .name = "alpha", .contents = "A-Za-z" },
        .{ .name = "ascii", .contents = "\\x{0}-\\x{7f}" },
        .{ .name = "blank", .contents = "\\x{9}\\x{20}" },
        .{ .name = "cntrl", .contents = "\\x{0}-\\x{1f}\\x{7f}" },
        .{ .name = "digit", .contents = "0-9" },
        .{ .name = "graph", .contents = "\\x{21}-\\x{7e}" },
        .{ .name = "lower", .contents = "a-z" },
        .{ .name = "print", .contents = "\\x{20}-\\x{7e}" },
        .{ .name = "punct", .contents = "\\x{21}-\\x{2f}\\x{3a}-\\x{40}\\x{5b}-\\x{60}\\x{7b}-\\x{7e}" },
        .{ .name = "space", .contents = "\\x{9}-\\x{d}\\x{20}" },
        .{ .name = "upper", .contents = "A-Z" },
        .{ .name = "word", .contents = "0-9A-Z_a-z" },
        .{ .name = "xdigit", .contents = "0-9A-Fa-f" },
    }) |entry| if (std.mem.eql(u8, entry.name, name)) return entry.contents;
    return null;
}

fn scalar(text: []const u8, at: *usize) !u21 {
    const length = std.unicode.utf8ByteSequenceLength(text[at.*]) catch return error.InvalidRegex;
    if (length > text.len - at.*) return error.InvalidRegex;
    const value = std.unicode.utf8Decode(text[at.*..][0..length]) catch return error.InvalidRegex;
    at.* += length;
    return value;
}
fn hex(text: []const u8, at: *usize, escape_byte: u8, extended: bool) !u21 {
    const braced = at.* < text.len and text[at.*] == '{';
    if (braced) at.* += 1;
    const width: usize = if (escape_byte == 'x') 2 else if (escape_byte == 'u') 4 else 8;
    var digits: usize = 0;
    var value: u21 = 0;
    while (at.* < text.len and (braced or digits < width)) {
        if (extended and try skipExtended(text, at)) continue;
        if (braced and text[at.*] == '}') break;
        const digit: u8 = switch (text[at.*]) {
            '0'...'9' => text[at.*] - '0',
            'a'...'f' => text[at.*] - 'a' + 10,
            'A'...'F' => text[at.*] - 'A' + 10,
            else => return error.InvalidRegex,
        };
        const next = @as(u32, value) * 16 + digit;
        if (next > 0x10ffff) return error.InvalidRegex;
        value = @intCast(next);
        at.* += 1;
        digits += 1;
    }
    if (digits == 0 or (braced and at.* == text.len) or (!braced and digits != width)) return error.InvalidRegex;
    if (!std.unicode.utf8ValidCodepoint(value)) return error.InvalidRegex;
    if (braced) at.* += 1;
    return value;
}
/// Rust x uses Unicode White_Space and removes # comments even in classes.
/// Escapes are handled by the caller before reaching this helper.
fn skipExtended(text: []const u8, at: *usize) !bool {
    if (text[at.*] == '#') {
        at.* = std.mem.indexOfScalarPos(u8, text, at.*, '\n') orelse text.len;
        return true;
    }
    var end = at.*;
    const value = try scalar(text, &end);
    const whitespace = switch (value) {
        9...13, 0x20, 0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => true,
        else => false,
    };
    if (whitespace) at.* = end;
    return whitespace;
}

/// Per-level class-leading-`]` state. Deeply nested classes spill past the
/// inline marks so Rust's accepted nesting is not cut at 64 levels.
const ClassMarks = struct {
    inline_marks: [64]u2 = @splat(0),
    spill: std.ArrayList(u2) = .empty,

    fn get(self: *const ClassMarks, index: usize) u2 {
        return if (index < self.inline_marks.len) self.inline_marks[index] else self.spill.items[index - self.inline_marks.len];
    }
    fn set(self: *ClassMarks, allocator: std.mem.Allocator, index: usize, value: u2) !void {
        if (index < self.inline_marks.len) {
            self.inline_marks[index] = value;
            return;
        }
        const slot = index - self.inline_marks.len;
        if (slot == self.spill.items.len) {
            try self.spill.append(allocator, value);
        } else self.spill.items[slot] = value;
    }
    fn deinit(self: *ClassMarks, allocator: std.mem.Allocator) void {
        self.spill.deinit(allocator);
    }
};

fn classEnd(allocator: std.mem.Allocator, text: []const u8, begin: usize, extended: bool) !usize {
    var depth: usize = 1;
    // Leading ] is literal, including after a class's initial ^. Keep this
    // state per nested class, after ignoring x whitespace/comments.
    var marks: ClassMarks = .{};
    defer marks.deinit(allocator);
    var at = begin + 1;
    while (at < text.len) {
        if (text[at] == '\\') {
            try marks.set(allocator, depth - 1, 2);
            at += 1;
            if (at == text.len) return error.InvalidRegex;
            _ = try scalar(text, &at);
            continue;
        }
        if (extended and try skipExtended(text, &at)) continue;
        if (text[at] == '^' and marks.get(depth - 1) == 0) {
            try marks.set(allocator, depth - 1, 1);
            at += 1;
            continue;
        }
        if (text[at] == ']') {
            if (marks.get(depth - 1) < 2) {
                try marks.set(allocator, depth - 1, 2);
            } else {
                depth -= 1;
                if (depth == 0) return at + 1;
            }
        }
        try marks.set(allocator, depth - 1, 2);
        if (text[at] == '[') {
            if (depth >= 1 << 20) return error.RegexLimitExceeded;
            try marks.set(allocator, depth, 0);
            depth += 1;
        }
        at += 1;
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
