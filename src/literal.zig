//! Byte-oriented literal search with a SIMD candidate filter.
const std = @import("std");

pub const Literal = struct {
    allocator: std.mem.Allocator,
    needle: []u8,
    ascii_insensitive: bool,

    pub fn init(allocator: std.mem.Allocator, needle: []const u8, ascii_insensitive: bool) !Literal {
        const owned = try allocator.dupe(u8, needle);
        if (ascii_insensitive) for (owned) |*byte| {
            byte.* = std.ascii.toLower(byte.*);
        };
        return .{ .allocator = allocator, .needle = owned, .ascii_insensitive = ascii_insensitive };
    }

    pub fn deinit(self: *Literal) void {
        self.allocator.free(self.needle);
        self.* = undefined;
    }

    pub fn find(self: *const Literal, input: []const u8, from: usize) ?usize {
        if (from > input.len or self.needle.len > input.len - from) return null;
        if (self.needle.len == 0) return from;
        if (self.needle.len == 1 and !self.ascii_insensitive)
            return std.mem.indexOfScalarPos(u8, input, from, self.needle[0]);

        const Vec = @Vector(32, u8);
        const first: Vec = @splat(self.needle[0]);
        const last: Vec = @splat(self.needle[self.needle.len - 1]);
        const limit = input.len - self.needle.len;
        var offset = from;
        while (limit - offset >= 31) : (offset += 32) {
            var a: Vec = input[offset..][0..32].*;
            var b: Vec = input[offset + self.needle.len - 1 ..][0..32].*;
            if (self.ascii_insensitive) {
                a = lower(a);
                b = lower(b);
            }
            var candidates: u32 = @bitCast((a == first) & (b == last));
            while (candidates != 0) {
                const at = offset + @ctz(candidates);
                if (self.equal(input[at..][0..self.needle.len])) return at;
                candidates &= candidates - 1;
            }
            // The next vector may start beyond the last possible candidate.
            if (limit - offset < 32) return null;
        }
        while (offset <= limit) : (offset += 1) {
            const byte = if (self.ascii_insensitive) std.ascii.toLower(input[offset]) else input[offset];
            if (byte == self.needle[0] and self.equal(input[offset..][0..self.needle.len])) return offset;
        }
        return null;
    }

    fn equal(self: *const Literal, candidate: []const u8) bool {
        if (!self.ascii_insensitive) return std.mem.eql(u8, self.needle, candidate);
        for (self.needle, candidate) |expected, byte| {
            if (expected != std.ascii.toLower(byte)) return false;
        }
        return true;
    }

    fn lower(bytes: @Vector(32, u8)) @Vector(32, u8) {
        const Vec = @Vector(32, u8);
        const uppercase = (bytes >= @as(Vec, @splat('A'))) & (bytes <= @as(Vec, @splat('Z')));
        return @select(u8, uppercase, bytes | @as(Vec, @splat(0x20)), bytes);
    }
};

test "SIMD candidates preserve leftmost position and verify full literal" {
    var value = try Literal.init(std.testing.allocator, "abca", false);
    defer value.deinit();
    var input: [100]u8 = @splat('x');
    @memcpy(input[3..7], "azca"); // same first and last bytes, different middle
    @memcpy(input[31..35], "abca");
    @memcpy(input[64..68], "abca");
    try std.testing.expectEqual(@as(?usize, 31), value.find(&input, 0));
    try std.testing.expectEqual(@as(?usize, 64), value.find(&input, 32));
    try std.testing.expectEqual(@as(?usize, null), value.find(&input, 65));
}

test "literal search handles ASCII folding empty needles and short tails" {
    var value = try Literal.init(std.testing.allocator, "Foo", true);
    defer value.deinit();
    try std.testing.expectEqual(@as(?usize, 2), value.find("xxfOO", 0));
    try std.testing.expectEqual(@as(?usize, null), value.find("xxfOO", 3));
    var empty = try Literal.init(std.testing.allocator, "", false);
    defer empty.deinit();
    try std.testing.expectEqual(@as(?usize, 3), empty.find("abc", 3));
    try std.testing.expectEqual(@as(?usize, null), empty.find("abc", 4));
}

test "SIMD scan agrees with standard literal search at every offset" {
    var random = std.Random.DefaultPrng.init(0x757a_6772_6570);
    const rng = random.random();
    var input: [193]u8 = undefined;
    for (1..42) |length| {
        rng.bytes(&input);
        var needle: [41]u8 = undefined;
        rng.bytes(needle[0..length]);
        const inserted = 125 - length;
        @memcpy(input[inserted..][0..length], needle[0..length]);
        var value = try Literal.init(std.testing.allocator, needle[0..length], false);
        defer value.deinit();
        for (0..input.len + 2) |from| {
            const expected = if (from <= input.len) std.mem.indexOfPos(u8, &input, from, needle[0..length]) else null;
            try std.testing.expectEqual(expected, value.find(&input, from));
        }
    }
}
