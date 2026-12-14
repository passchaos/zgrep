//! globset classes parse scalar endpoints, then match UTF-8 code units.
const std = @import("std");
pub const Error = error{InvalidPattern};
pub const Class = struct { next: usize, matched: bool };
const Range = struct { low: u21, high: u21 };
const Set = struct {
    bits: [4]u64 = @splat(0),
    fn add(self: *Set, byte: u8) void {
        self.bits[byte >> 6] |= @as(u64, 1) << @intCast(byte & 63);
    }
    fn has(self: Set, byte: u8) bool {
        return self.bits[byte >> 6] & (@as(u64, 1) << @intCast(byte & 63)) != 0;
    }
    fn addRange(self: *Set, range: Range) void {
        var low: [4]u8 = undefined;
        var high: [4]u8 = undefined;
        const nlow = std.unicode.utf8Encode(range.low, &low) catch unreachable;
        const nhigh = std.unicode.utf8Encode(range.high, &high) catch unreachable;
        if (range.low == range.high) {
            for (low[0..nlow]) |byte| self.add(byte);
            return;
        }
        // globset emits [escaped(low)-escaped(high)] in a byte regex:
        // prefix/suffix bytes are literal class members, and the hyphen
        // connects the last byte of low to the first byte of high.
        for (low[0 .. nlow - 1]) |byte| self.add(byte);
        var byte: u16 = low[nlow - 1];
        while (byte <= high[0]) : (byte += 1) self.add(@intCast(byte));
        for (high[1..nhigh]) |tail| self.add(tail);
    }
};

pub fn scan(pattern: []const u8, start: usize, byte: u8, insensitive: bool) Error!?Class {
    var i = start + 1;
    var negated = false;
    if (i < pattern.len and (pattern[i] == '!' or pattern[i] == '^')) {
        negated = true;
        i += 1;
    }
    var first = true;
    var pending: ?Range = null;
    var in_range = false;
    var set: Set = .{};
    while (i < pattern.len) {
        const at = i;
        const c = try scalar(pattern, &i);
        if (c == ']' and !first) {
            if (pending) |range| set.addRange(range);
            if (in_range) set.add('-');
            const member = set.has(byte) or (insensitive and (set.has(std.ascii.toLower(byte)) or set.has(std.ascii.toUpper(byte))));
            return .{ .next = i, .matched = byte != '/' and (member != negated) };
        }
        if (c == '-' and !first) {
            if (in_range) {
                pending.?.high = '-';
                if (pending.?.low > pending.?.high) return error.InvalidPattern;
                in_range = false;
            } else in_range = true;
        } else if (in_range) {
            pending.?.high = c;
            if (pending.?.low > c) return error.InvalidPattern;
            in_range = false;
        } else if (c == '[' and i < pattern.len and pattern[i] == ':') {
            if (posix(pattern, at)) |named| {
                if (pending) |range| set.addRange(range);
                pending = null;
                if (named.ranges) |ranges| {
                    for (ranges) |range| {
                        if (pending) |previous| set.addRange(previous);
                        pending = range;
                    }
                } else pending = .{ .low = '[', .high = '[' };
                i = named.next;
            } else {
                if (pending) |range| set.addRange(range);
                pending = .{ .low = '[', .high = '[' };
            }
        } else {
            if (pending) |range| set.addRange(range);
            pending = .{ .low = c, .high = c };
        }
        first = false;
    }
    return null;
}

fn scalar(pattern: []const u8, i: *usize) Error!u21 {
    const length = std.unicode.utf8ByteSequenceLength(pattern[i.*]) catch return error.InvalidPattern;
    if (length > pattern.len - i.*) return error.InvalidPattern;
    const value = std.unicode.utf8Decode(pattern[i.*..][0..length]) catch return error.InvalidPattern;
    i.* += length;
    return value;
}

const Named = struct { next: usize, ranges: ?[]const Range };
fn posix(pattern: []const u8, start: usize) ?Named {
    var i = start + 2;
    const name_start = i;
    while (i < pattern.len) : (i += 1) {
        if (pattern[i] == ':' and i + 1 < pattern.len and pattern[i + 1] == ']')
            return .{ .next = i + 2, .ranges = namedRanges(pattern[name_start..i]) };
        if (!std.ascii.isLower(pattern[i]) or i - name_start >= 8) return null;
    }
    return null;
}

fn namedRanges(name: []const u8) ?[]const Range {
    const Definition = struct { name: []const u8, ranges: []const Range };
    const definitions = [_]Definition{
        .{ .name = "alnum", .ranges = &.{ .{ .low = '0', .high = '9' }, .{ .low = 'A', .high = 'Z' }, .{ .low = 'a', .high = 'z' } } },
        .{ .name = "alpha", .ranges = &.{ .{ .low = 'A', .high = 'Z' }, .{ .low = 'a', .high = 'z' } } },
        .{ .name = "blank", .ranges = &.{ .{ .low = '\t', .high = '\t' }, .{ .low = ' ', .high = ' ' } } },
        .{ .name = "cntrl", .ranges = &.{ .{ .low = 0, .high = 31 }, .{ .low = 127, .high = 127 } } },
        .{ .name = "digit", .ranges = &.{.{ .low = '0', .high = '9' }} },
        .{ .name = "graph", .ranges = &.{.{ .low = '!', .high = '~' }} },
        .{ .name = "lower", .ranges = &.{.{ .low = 'a', .high = 'z' }} },
        .{ .name = "print", .ranges = &.{.{ .low = ' ', .high = '~' }} },
        .{ .name = "punct", .ranges = &.{ .{ .low = '!', .high = '/' }, .{ .low = ':', .high = '@' }, .{ .low = '[', .high = '`' }, .{ .low = '{', .high = '~' } } },
        .{ .name = "space", .ranges = &.{ .{ .low = '\t', .high = '\r' }, .{ .low = ' ', .high = ' ' } } },
        .{ .name = "upper", .ranges = &.{.{ .low = 'A', .high = 'Z' }} },
        .{ .name = "xdigit", .ranges = &.{ .{ .low = '0', .high = '9' }, .{ .low = 'A', .high = 'F' }, .{ .low = 'a', .high = 'f' } } },
    };
    for (definitions) |definition| {
        if (std.mem.eql(u8, name, definition.name)) return definition.ranges;
    }
    return null;
}
