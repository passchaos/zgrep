//! Main-program consumption metadata and decoded byte bans.
//! Reuse regexz instructions while excluding lookaround inspection children.
const std = @import("std");
const regexz = @import("regexz");

/// Borrowed set of a pure single-atom repetition. The matcher owns its ranges.
pub const SetRepeat = struct {
    set: regexz.model.Set,
    byte_mode: bool,
    kind: enum { greedy_star, lazy_plus },
};

/// Recognize only a complete repetition with an assertion-free exit. Captures
/// and source/CLI boundaries are excluded by the caller, not by syntax text.
pub fn singleSetRepeat(program: regexz.Program) ?SetRepeat {
    if (program.extended or program.capture_count != 0) return null;
    const head = skipSaves(program, program.body) orelse return null;
    switch (program.instructions[head]) {
        .star => |star| {
            if (!acceptTail(program, star.next)) return null;
            return .{ .set = star.set, .byte_mode = false, .kind = .greedy_star };
        },
        .consume => |consume| {
            const loop = skipSaves(program, consume.next) orelse return null;
            if (program.instructions[loop] != .split) return null;
            const split = program.instructions[loop].split;
            if (split.alternation or split.progress != null or !acceptTail(program, split.left)) return null;
            const body = skipSaves(program, split.right) orelse return null;
            if (program.instructions[body] != .consume) return null;
            const repeated = program.instructions[body].consume;
            if (repeated.byte_mode != consume.byte_mode or (skipSaves(program, repeated.next) orelse return null) != loop) return null;
            if (body != head and !sameSet(consume.set, repeated.set)) return null;
            return .{ .set = consume.set, .byte_mode = consume.byte_mode, .kind = .lazy_plus };
        },
        .split => |split| {
            // Native byte stars use a consume/back-edge rather than .star.
            if (split.alternation or split.progress != null or !acceptTail(program, split.right)) return null;
            const body = skipSaves(program, split.left) orelse return null;
            if (program.instructions[body] != .consume) return null;
            const consume = program.instructions[body].consume;
            if ((skipSaves(program, consume.next) orelse return null) != head) return null;
            return .{ .set = consume.set, .byte_mode = consume.byte_mode, .kind = .greedy_star };
        },
        else => return null,
    }
}

fn skipSaves(program: regexz.Program, start: usize) ?usize {
    var index = start;
    for (0..program.instructions.len) |_| switch (program.instructions[index]) {
        .save => |save| {
            if (save.slot > 1) return null;
            index = save.next;
        },
        else => return index,
    };
    return null;
}

fn acceptTail(program: regexz.Program, start: usize) bool {
    const index = skipSaves(program, start) orelse return false;
    return program.instructions[index] == .accept;
}

fn sameSet(a: regexz.model.Set, b: regexz.model.Set) bool {
    if (a.ascii_only != b.ascii_only or a.ascii[0] != b.ascii[0] or a.ascii[1] != b.ascii[1] or a.ranges.len != b.ranges.len) return false;
    if (a.ranges.ptr == b.ranges.ptr) return true;
    for (a.ranges, b.ranges) |x, y| if (x.first != y.first or x.last != y.last) return false;
    return true;
}

/// Extract only a fixed, single-path body from compiled instructions. Source
/// assertions are rejected by the caller; these permitted assertions belong
/// solely to the CLI word/whole-line wrappers. Captures remain in the regex.
pub fn fixedBody(allocator: std.mem.Allocator, program: regexz.Program, cli_assertions: bool) !?[]u8 {
    if (program.extended) return null;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(allocator);
    var index = program.body;
    for (0..program.instructions.len) |_| switch (program.instructions[index]) {
        .accept => return try bytes.toOwnedSlice(allocator),
        .save => |save| index = save.next,
        .literal_byte => |literal| {
            try bytes.append(allocator, literal.value);
            index = literal.next;
        },
        .literal_rune => |literal| {
            var encoded: [4]u8 = undefined;
            const length = try std.unicode.utf8Encode(literal.value, &encoded);
            try bytes.appendSlice(allocator, encoded[0..length]);
            index = literal.next;
        },
        .consume => |consume| {
            if (consume.set.ranges.len != 1 or consume.set.ranges[0].first != consume.set.ranges[0].last) return null;
            const value = consume.set.ranges[0].first;
            if (consume.byte_mode) {
                if (value > 255) return null;
                try bytes.append(allocator, @intCast(value));
            } else {
                var encoded: [4]u8 = undefined;
                const length = try std.unicode.utf8Encode(value, &encoded);
                try bytes.appendSlice(allocator, encoded[0..length]);
            }
            index = consume.next;
        },
        .native_assertion => |assertion| {
            if (!cli_assertions) return null;
            switch (assertion.value.kind) {
                .start_line, .end_line, .start_crlf, .end_crlf, .word_start_half_ascii, .word_end_half_ascii, .word_start_half_unicode, .word_end_half_unicode => {},
                else => return null,
            }
            index = assertion.next;
        },
        else => return null,
    };
    return null;
}

pub const LiteralAlternatives = struct {
    items: [][]const u8,
    pub fn deinit(self: LiteralAlternatives, allocator: std.mem.Allocator) void {
        for (self.items) |item| allocator.free(item);
        allocator.free(self.items);
    }
};

/// Enumerate a bounded fixed language in compiled left-branch priority order.
/// Repetition splits, cycles, source predicates and variable classes stay on
/// the original regex. Both duplicate and empty paths retain their priority.
pub fn fixedAlternatives(allocator: std.mem.Allocator, program: regexz.Program, cli_assertions: bool) !?LiteralAlternatives {
    if (program.extended) return null;
    const Builder = struct {
        program: regexz.Program,
        cli_assertions: bool,
        ancestors: [256]usize = undefined,
        prefix: [64]u8 = undefined,
        paths: [8][64]u8 = undefined,
        lengths: [8]usize = undefined,
        count: usize = 0,
        total: usize = 0,

        fn walk(self: *@This(), index: usize, length: usize, depth: usize) bool {
            if (depth == self.ancestors.len) return false;
            for (self.ancestors[0..depth]) |previous| if (previous == index) return false;
            self.ancestors[depth] = index;
            switch (self.program.instructions[index]) {
                .accept => {
                    if (self.count == self.paths.len or self.total + length > 64) return false;
                    @memcpy(self.paths[self.count][0..length], self.prefix[0..length]);
                    self.lengths[self.count] = length;
                    self.count += 1;
                    self.total += length;
                    return true;
                },
                .save => |save| return self.walk(save.next, length, depth + 1),
                .literal_byte => |literal| return self.append(literal.value, true, literal.next, length, depth),
                .literal_rune => |literal| return self.append(literal.value, false, literal.next, length, depth),
                .consume => |consume| {
                    if (consume.set.ranges.len != 1 or consume.set.ranges[0].first != consume.set.ranges[0].last) return false;
                    return self.append(consume.set.ranges[0].first, consume.byte_mode, consume.next, length, depth);
                },
                .split => |split| {
                    if (!split.alternation or split.progress != null) return false;
                    return self.walk(split.left, length, depth + 1) and self.walk(split.right, length, depth + 1);
                },
                .native_assertion => |assertion| {
                    if (!self.cli_assertions) return false;
                    switch (assertion.value.kind) {
                        .start_line, .end_line, .start_crlf, .end_crlf, .word_start_half_ascii, .word_end_half_ascii, .word_start_half_unicode, .word_end_half_unicode => {},
                        else => return false,
                    }
                    return self.walk(assertion.next, length, depth + 1);
                },
                else => return false,
            }
        }

        fn append(self: *@This(), value: u21, byte_mode: bool, next: usize, length: usize, depth: usize) bool {
            var encoded: [4]u8 = undefined;
            const width: usize = if (byte_mode) blk: {
                if (value > 255) return false;
                encoded[0] = @intCast(value);
                break :blk 1;
            } else std.unicode.utf8Encode(value, &encoded) catch return false;
            if (length + width > self.prefix.len) return false;
            @memcpy(self.prefix[length..][0..width], encoded[0..width]);
            return self.walk(next, length + width, depth + 1);
        }
    };
    var builder: Builder = .{ .program = program, .cli_assertions = cli_assertions };
    if (!builder.walk(program.body, 0, 0) or builder.count == 0) return null;
    const items = try allocator.alloc([]const u8, builder.count);
    errdefer allocator.free(items);
    var initialized: usize = 0;
    errdefer for (items[0..initialized]) |item| allocator.free(item);
    for (items, 0..) |*item, index| {
        item.* = try allocator.dupe(u8, builder.paths[index][0..builder.lengths[index]]);
        initialized += 1;
    }
    return .{ .items = items };
}

/// Reuse the compiler's mandatory literal guarantees before byte patching
/// drops derived summaries. Required alternatives also cover a leading
/// zero-width anchor alternation that stops the fixed-prefix extractor.
pub fn hasRequiredLiteral(program: regexz.Program, byte_mode: bool) bool {
    if (program.literal_prefix) |prefix| {
        if (prefix.len >= 2 and (!byte_mode or asciiLiteral(prefix))) return true;
    }
    const literals = program.required_literals orelse return false;
    if (literals.len == 0) return false;
    for (literals) |literal| {
        if (literal.len < 2 or (byte_mode and !asciiLiteral(literal))) return false;
    }
    return true;
}

fn asciiLiteral(literal: []const u8) bool {
    for (literal) |byte| if (byte >= 128) return false;
    return true;
}

/// Prove that every accepting path contains at least two consecutive fixed
/// literal bytes. Zero-width alternations can hide this guarantee from the
/// AST prefix cache, so inspect the patched compiled graph instead. A path
/// that bypasses the literals (including a nullable path) disproves it.
pub fn hasRequiredLiteralPath(allocator: std.mem.Allocator, program: regexz.Program) !bool {
    const seen = try allocator.alloc(bool, program.instructions.len * 2);
    defer allocator.free(seen);
    @memset(seen, false);
    const pending = try allocator.alloc(usize, seen.len);
    defer allocator.free(pending);
    const Graph = struct {
        seen: []bool,
        pending: []usize,
        count: usize = 0,
        fn add(self: *@This(), index: usize, run: usize) void {
            const state = index * 2 + run;
            if (self.seen[state]) return;
            self.seen[state] = true;
            self.pending[self.count] = state;
            self.count += 1;
        }
        fn literal(self: *@This(), next: usize, run: usize, wide: bool) void {
            // Once two bytes are proved, every continuation keeps that fact.
            if (wide or run == 1) return;
            self.add(next, 1);
        }
    };
    var graph: Graph = .{ .seen = seen, .pending = pending };
    graph.add(program.start, 0);
    while (graph.count != 0) {
        graph.count -= 1;
        const state = graph.pending[graph.count];
        const run = state % 2;
        switch (program.instructions[state / 2]) {
            .accept, .accept_verb => return false,
            .literal_byte => |literal| graph.literal(literal.next, run, false),
            .literal_rune => |literal| graph.literal(literal.next, run, literal.value >= 128),
            .consume => |consume| {
                if (consume.set.ranges.len == 1 and consume.set.ranges[0].first == consume.set.ranges[0].last)
                    graph.literal(consume.next, run, !consume.byte_mode and consume.set.ranges[0].first >= 128)
                else
                    graph.add(consume.next, 0);
            },
            .split => |split| {
                graph.add(split.left, run);
                graph.add(split.right, run);
            },
            .dispatch => |dispatch| for (program.dispatches[dispatch.table].branches) |branch| graph.add(branch, run),
            inline .conditional, .conditional_assert, .conditional_recursion => |value| {
                graph.add(value.yes, run);
                graph.add(value.no, run);
            },
            // Inspection children do not contribute main-match literals.
            inline .save, .assertion, .native_assertion, .lookahead, .lookaround, .skip, .mark, .callout, .reset_captures, .script_run_check, .scan_substring, .lookbehind_non_atomic, .lookbehind_accept => |value| graph.add(value.next, run),
            .prune, .commit, .then, .auto_callout => |next| graph.add(next, run),
            // These consumers have no fixed literal guarantee. Treat atomic
            // children conservatively as a barrier rather than counting their
            // private sub-program terminators as main accepts.
            inline .star, .backref, .atomic, .call, .string_property, .restore_pos => |value| graph.add(value.next, 0),
            .byte, .grapheme, .reset_start => |next| graph.add(next, 0),
            .sub_accept, .fail, .ret, .lookbehind_next => {},
        }
    }
    return true;
}

/// A lookaround's child inspects input without consuming the main match.
/// Atomic byte atoms do consume, so include their child and continuation.
/// Mark each instruction once to handle repetitions without recursive scans.
pub fn mainInstructions(allocator: std.mem.Allocator, program: regexz.Program) ![]bool {
    const main = try allocator.alloc(bool, program.instructions.len);
    errdefer allocator.free(main);
    @memset(main, false);
    const pending = try allocator.alloc(usize, program.instructions.len);
    defer allocator.free(pending);
    const Graph = struct {
        main: []bool,
        pending: []usize,
        count: usize = 0,
        fn add(self: *@This(), index: usize) void {
            if (self.main[index]) return;
            self.main[index] = true;
            self.pending[self.count] = index;
            self.count += 1;
        }
    };
    var graph: Graph = .{ .main = main, .pending = pending };
    graph.add(program.start);
    while (graph.count != 0) {
        graph.count -= 1;
        switch (program.instructions[graph.pending[graph.count]]) {
            .split => |split| {
                graph.add(split.left);
                graph.add(split.right);
            },
            .dispatch => |dispatch| for (program.dispatches[dispatch.table].branches) |branch| graph.add(branch),
            inline .atomic, .call => |value| {
                graph.add(value.child);
                graph.add(value.next);
            },
            inline .conditional, .conditional_assert, .conditional_recursion => |value| {
                graph.add(value.yes);
                graph.add(value.no);
            },
            inline .literal_byte, .literal_rune, .consume, .star, .save, .assertion, .native_assertion, .lookahead, .backref, .lookaround, .skip, .mark, .callout, .reset_captures, .restore_pos, .script_run_check, .string_property, .scan_substring, .lookbehind_non_atomic, .lookbehind_accept => |value| graph.add(value.next),
            .byte, .grapheme, .reset_start, .prune, .commit, .then, .auto_callout => |next| graph.add(next),
            .accept, .sub_accept, .fail, .accept_verb, .ret, .lookbehind_next => {},
        }
    }
    return main;
}

const Ban = struct {
    first: u8,
    second: ?u8 = null,

    pub fn matches(self: Ban, rune: u21) bool {
        return rune == self.first or (if (self.second) |second| rune == second else false);
    }
};

pub fn lineBan(options: anytype) Ban {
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
pub fn checkLineTerminator(allocator: std.mem.Allocator, program: regexz.Program, main: ?[]const bool, options: anytype) !void {
    checkBan(allocator, program, main, lineBan(options)) catch |err| {
        if (err == error.BannedByteInPattern) return error.LineTerminatorInPattern;
        return err;
    };
}

pub fn checkBannedByte(allocator: std.mem.Allocator, program: regexz.Program, main: ?[]const bool, byte: u8) !void {
    try checkBan(allocator, program, main, .{ .first = byte });
}

/// Remove the configured line bytes from consuming atoms after validation.
/// Inspection children retain their context, and the artificial byte-search
/// prefix lies beyond `limit`. New sets/instructions belong to Regex.arena,
/// including when the original program resides in regexz's compile block.
pub fn stripLineTerminator(regex: *regexz.Regex, main: ?[]const bool, limit: usize, options: anytype) !void {
    const ban = lineBan(options);
    const allocator = regex.arena.allocator();
    const old_count = regex.program.instructions.len;
    const body_limit = @min(old_count, limit);
    var bytes: usize = 0;
    for (regex.program.instructions[0..body_limit], 0..) |instruction, index| {
        if (main) |reachable| if (!reachable[index]) continue;
        if (instruction == .byte) bytes += 1;
    }
    var instructions = @constCast(regex.program.instructions);
    var byte_ban: regexz.model.Set = undefined;
    if (bytes != 0) {
        if (bytes > regex.limits.max_instructions -| old_count) return error.RegexLimitExceeded;
        instructions = try allocator.alloc(regexz.model.Instruction, old_count + bytes);
        @memcpy(instructions[0..old_count], regex.program.instructions);
        regex.program.instructions = instructions;
        byte_ban = try banSet(allocator, ban);
    }
    var changed = bytes != 0;
    const extended = regex.program.extended;
    var appended = old_count;
    for (instructions[0..body_limit], 0..) |*instruction, index| {
        if (main) |reachable| if (!reachable[index]) continue;
        switch (instruction.*) {
            .consume => |consume| if (try stripSet(allocator, consume.set, ban)) |set| {
                instruction.consume.set = set;
                changed = true;
            },
            .star => |star| if (try stripSet(allocator, star.set, ban)) |set| {
                instruction.star.set = set;
                changed = true;
            },
            .literal_byte => |literal| if (ban.matches(literal.value)) {
                instruction.* = .{ .consume = .{ .set = .{ .ranges = &.{}, .ascii_only = true }, .next = literal.next } };
                changed = true;
            },
            .literal_rune => |literal| if (ban.matches(literal.value)) {
                instruction.* = .{ .consume = .{ .set = .{ .ranges = &.{}, .ascii_only = true }, .next = literal.next } };
                changed = true;
            },
            .byte => |next| {
                // ASCII lookahead compares each banned byte exactly, while
                // malformed and continuation bytes remain valid raw atoms.
                instructions[appended] = .{ .byte = next };
                instruction.* = .{ .lookahead = .{ .set = byte_ban, .negative = true, .next = appended } };
                appended += 1;
            },
            else => {},
        }
    }
    if (changed) invalidateDerived(&regex.program, extended);
}

pub fn stripByteMask(mask: *[4]u64, options: anytype) void {
    const ban = lineBan(options);
    mask[ban.first >> 6] &= ~(@as(u64, 1) << @intCast(ban.first & 63));
    if (ban.second) |byte| mask[byte >> 6] &= ~(@as(u64, 1) << @intCast(byte & 63));
}

/// Filter impossible raw origins before the Unicode word wrapper. The union
/// of all ASCII body consumers is a safe superset of possible first bytes;
/// nullable and non-ASCII programs are excluded by the caller/these checks.
pub fn addAsciiStartGuard(regex: *regexz.Regex, main: ?[]const bool, limit: usize, mask: [4]u64) !bool {
    if (mask[2] != 0 or mask[3] != 0) return false;
    const old = regex.program;
    if (limit >= old.instructions.len or old.instructions[limit] != .reset_start) return false;
    var ascii: [2]u64 = .{ mask[0], mask[1] };
    for (old.instructions[0..limit], 0..) |instruction, index| {
        if (main) |reachable| if (!reachable[index]) continue;
        switch (instruction) {
            inline .literal_byte, .literal_rune => |literal| {
                if (literal.value >= 128) return false;
                ascii[literal.value >> 6] |= @as(u64, 1) << @intCast(literal.value & 63);
            },
            inline .consume, .star => |consume| {
                if (!consume.set.ascii_only) return false;
                ascii[0] |= consume.set.ascii[0];
                ascii[1] |= consume.set.ascii[1];
            },
            .byte, .backref, .grapheme, .string_property, .call, .scan_substring => return false,
            else => {},
        }
    }
    if (ascii[0] == 0 and ascii[1] == 0) return false;
    if (old.instructions.len >= regex.limits.max_instructions) return false;
    var ranges: [64]regexz.model.Range = undefined;
    var count: usize = 0;
    var byte: usize = 0;
    while (byte < 128) {
        if (ascii[byte >> 6] & (@as(u64, 1) << @intCast(byte & 63)) == 0) {
            byte += 1;
            continue;
        }
        const first = byte;
        byte += 1;
        while (byte < 128 and ascii[byte >> 6] & (@as(u64, 1) << @intCast(byte & 63)) != 0) byte += 1;
        ranges[count] = .{ .first = @intCast(first), .last = @intCast(byte - 1) };
        count += 1;
    }
    const allocator = regex.arena.allocator();
    const set: regexz.model.Set = .{ .ranges = try allocator.dupe(regexz.model.Range, ranges[0..count]), .ascii = ascii, .ascii_only = true };
    const instructions = try allocator.alloc(regexz.model.Instruction, old.instructions.len + 1);
    @memcpy(instructions[0..old.instructions.len], old.instructions);
    instructions[old.instructions.len] = .{ .lookahead = .{ .set = set, .negative = false, .next = old.instructions[limit].reset_start } };
    instructions[limit] = .{ .reset_start = old.instructions.len };
    regex.program.instructions = instructions;
    invalidateDerived(&regex.program, old.extended);
    return true;
}

fn sortedBan(ban: Ban) struct { first: u21, second: ?u21 } {
    if (ban.second) |second| {
        if (second < ban.first) return .{ .first = second, .second = ban.first };
    }
    return .{ .first = ban.first, .second = if (ban.second) |second| @as(u21, second) else null };
}

fn banSet(allocator: std.mem.Allocator, ban: Ban) !regexz.model.Set {
    const ordered = sortedBan(ban);
    const ranges = try allocator.alloc(regexz.model.Range, if (ordered.second != null) 2 else 1);
    ranges[0] = .{ .first = ordered.first, .last = ordered.first };
    if (ordered.second) |second| ranges[1] = .{ .first = second, .last = second };
    var set: regexz.model.Set = .{ .ranges = ranges, .ascii_only = true };
    for (ranges) |range| set.ascii[range.first >> 6] |= @as(u64, 1) << @intCast(range.first & 63);
    return set;
}

fn stripSet(allocator: std.mem.Allocator, set: regexz.model.Set, ban: Ban) !?regexz.model.Set {
    if (!set.matches(ban.first) and (if (ban.second) |second| !set.matches(second) else true)) return null;
    // Removing two singleton bytes creates at most two additional ranges.
    const ranges = try allocator.alloc(regexz.model.Range, set.ranges.len + 2);
    const ordered = sortedBan(ban);
    var count: usize = 0;
    for (set.ranges) |range| {
        var first = range.first;
        for ([_]?u21{ ordered.first, ordered.second }) |maybe_byte| if (maybe_byte) |byte| {
            if (byte < first or byte > range.last) continue;
            if (first < byte) {
                ranges[count] = .{ .first = first, .last = byte - 1 };
                count += 1;
            }
            first = byte + 1;
        };
        if (first <= range.last) {
            ranges[count] = .{ .first = first, .last = range.last };
            count += 1;
        }
    }
    var result = set;
    result.ranges = ranges[0..count];
    result.ascii[ban.first >> 6] &= ~(@as(u64, 1) << @intCast(ban.first & 63));
    if (ban.second) |byte| result.ascii[byte >> 6] &= ~(@as(u64, 1) << @intCast(byte & 63));
    return result;
}

fn invalidateDerived(program: *regexz.Program, extended: bool) void {
    const old = program.*;
    program.* = .{
        .instructions = old.instructions,
        .start = old.start,
        .body = old.body,
        .accept = old.accept,
        .capture_count = old.capture_count,
        .extra_slots = old.extra_slots,
        .linear_bytes = old.linear_bytes,
        .extended = extended,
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
}

fn checkBan(allocator: std.mem.Allocator, program: regexz.Program, main: ?[]const bool, ban: Ban) !void {
    const instructions = program.instructions;
    const joined = try allocator.alloc(bool, instructions.len);
    defer allocator.free(joined);
    @memset(joined, false);
    const nested_alternation = try allocator.alloc(bool, instructions.len);
    defer allocator.free(nested_alternation);
    @memset(nested_alternation, false);
    for (instructions, 0..) |instruction, index| {
        if (main) |reachable| if (!reachable[index]) continue;
        if (instruction == .split and instruction.split.alternation) {
            const split = instruction.split;
            if (instructions[split.left] == .split and instructions[split.left].split.alternation) nested_alternation[split.left] = true;
            if (instructions[split.right] == .split and instructions[split.right].split.alternation) nested_alternation[split.right] = true;
        }
    }
    var summary: ClassAlternation = .{};
    defer summary.leaves.deinit(allocator);
    for (instructions, 0..) |instruction, index| {
        if (main) |reachable| if (!reachable[index]) continue;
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
        if (main) |reachable| if (!reachable[index]) continue;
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
