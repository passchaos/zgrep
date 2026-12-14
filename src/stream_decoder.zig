//! Incremental automatic BOM decoding with a reusable UTF-8 output buffer.
const std = @import("std");
const utf16 = @import("icuz").utf16;

const Mode = enum { detect, raw, utf16_le, utf16_be };
const State = struct {
    mode: Mode = .detect,
    prefix: [3]u8 = undefined,
    prefix_len: u2 = 0,
    odd: ?u8 = null,
    high: ?u16 = null,
    payload_start: bool = true,
    finished: bool = false,
};

pub const Decoder = struct {
    allocator: std.mem.Allocator,
    output: std.ArrayList(u8) = .empty,
    state: State = .{},

    pub fn init(allocator: std.mem.Allocator) Decoder {
        return .{ .allocator = allocator };
    }

    /// Release reusable storage and reset the decoder to its initial state.
    pub fn deinit(self: *Decoder) void {
        self.output.deinit(self.allocator);
        self.* = init(self.allocator);
    }

    /// Return newly decoded bytes, which either borrow input or use the
    /// decoder's reusable buffer. Consume them before the next feed/deinit;
    /// borrowed input must remain alive for that duration. An incomplete BOM,
    /// UTF-16 unit, or surrogate pair can produce an empty result.
    ///
    /// Unmarked input and UTF-8 BOM input pass through without UTF-8 validation.
    /// eof flushes pending bytes and may accompany empty input. After a
    /// successful eof, every further feed returns error.StreamFinished.
    /// Allocation failure preserves parsing state so the same input can be retried.
    pub fn feed(self: *Decoder, input: []const u8, eof: bool) ![]const u8 {
        if (self.state.finished) return error.StreamFinished;
        const previous = self.state;
        self.output.clearRetainingCapacity();
        errdefer {
            self.state = previous;
            self.output.clearRetainingCapacity();
        }

        var remaining = input;
        if (self.state.mode == .detect) {
            const previous_prefix_len = self.state.prefix_len;
            var cursor: usize = 0;
            while (self.state.mode == .detect and cursor < input.len) : (cursor += 1) {
                self.state.prefix[self.state.prefix_len] = input[cursor];
                self.state.prefix_len += 1;
                self.detectPrefix();
            }
            if (self.state.mode == .detect) {
                if (!eof) return "";
                self.state.mode = .raw;
            }
            remaining = input[cursor..];
            if (self.state.mode == .raw and self.state.prefix_len != 0) {
                if (previous_prefix_len == 0) {
                    // Every inspected byte belongs to this input, so it can
                    // pass through directly after a BOM mismatch.
                    remaining = input;
                } else {
                    try self.output.appendSlice(self.allocator, self.state.prefix[0..self.state.prefix_len]);
                }
                self.state.prefix_len = 0;
            }
        }

        if (self.state.mode == .raw) {
            if (self.output.items.len == 0) {
                self.state.finished = eof;
                return remaining;
            }
            try self.output.appendSlice(self.allocator, remaining);
        } else {
            try self.feedUtf16(remaining, eof);
        }
        self.state.finished = eof;
        return self.output.items;
    }

    fn detectPrefix(self: *Decoder) void {
        const prefix = self.state.prefix;
        switch (self.state.prefix_len) {
            1 => {
                if (prefix[0] != 0xef and prefix[0] != 0xff and prefix[0] != 0xfe) {
                    self.state.mode = .raw;
                }
            },
            2 => {
                if (prefix[0] == 0xff and prefix[1] == 0xfe) {
                    self.state.mode = .utf16_le;
                    self.state.prefix_len = 0;
                } else if (prefix[0] == 0xfe and prefix[1] == 0xff) {
                    self.state.mode = .utf16_be;
                    self.state.prefix_len = 0;
                } else if (prefix[0] != 0xef or prefix[1] != 0xbb) {
                    self.state.mode = .raw;
                }
            },
            3 => {
                self.state.mode = .raw;
                if (std.mem.eql(u8, &prefix, "\xef\xbb\xbf")) self.state.prefix_len = 0;
            },
            else => unreachable,
        }
    }

    fn feedUtf16(self: *Decoder, input: []const u8, eof: bool) !void {
        const endian: std.builtin.Endian = if (self.state.mode == .utf16_le) .little else .big;
        var cursor: usize = 0;
        if (self.state.odd) |first| {
            if (input.len != 0) {
                const pair = [2]u8{ first, input[0] };
                self.state.odd = null;
                try self.acceptUnit(std.mem.readInt(u16, &pair, endian));
                cursor = 1;
            }
        }
        while (input.len - cursor >= 2) : (cursor += 2) {
            try self.acceptUnit(std.mem.readInt(u16, input[cursor..][0..2], endian));
        }
        if (cursor < input.len) self.state.odd = input[cursor];

        if (eof) {
            if (self.state.high != null) {
                // A pending high surrogate and an odd final byte form one
                // malformed sequence in encoding_rs, yielding one replacement.
                try self.appendCodepoint(0xfffd);
                self.state.high = null;
                self.state.odd = null;
            } else if (self.state.odd != null) {
                try self.appendCodepoint(0xfffd);
                self.state.odd = null;
            }
        }
    }

    fn acceptUnit(self: *Decoder, unit: u16) !void {
        if (self.state.payload_start) {
            self.state.payload_start = false;
            // Match the reader's source-BOM removal followed by encoding_rs's
            // removal of one matching initial payload BOM.
            if (unit == 0xfeff) return;
        }
        if (self.state.high) |high| {
            const pair = [2]u16{ high, unit };
            const decoded = utf16.decodePacked(&pair, 0);
            if (decoded != utf16.packed_invalid) {
                try self.appendCodepoint(utf16.packedCodepoint(decoded));
                self.state.high = null;
                return;
            }
            try self.appendCodepoint(0xfffd);
            self.state.high = null;
        }

        const units = [1]u16{unit};
        const decoded = utf16.decodePacked(&units, 0);
        if (decoded != utf16.packed_invalid) {
            try self.appendCodepoint(utf16.packedCodepoint(decoded));
        } else if (unit <= 0xdbff) {
            self.state.high = unit;
        } else {
            try self.appendCodepoint(0xfffd);
        }
    }

    fn appendCodepoint(self: *Decoder, codepoint: u21) !void {
        var bytes: [4]u8 = undefined;
        const length = std.unicode.utf8Encode(codepoint, &bytes) catch unreachable;
        try self.output.appendSlice(self.allocator, bytes[0..length]);
    }
};

fn checkPartition(allocator: std.mem.Allocator, input: []const u8, expected: []const u8, cuts: usize, eof_on_last: bool) !void {
    var decoder = Decoder.init(allocator);
    defer decoder.deinit();
    var actual: std.ArrayList(u8) = .empty;
    defer actual.deinit(std.testing.allocator);
    var start: usize = 0;
    for (1..input.len + 1) |end| {
        const last = end == input.len;
        if (!last and cuts & (@as(usize, 1) << @intCast(end - 1)) == 0) continue;
        try std.testing.expectEqualStrings("", try decoder.feed("", false));
        try actual.appendSlice(std.testing.allocator, try decoder.feed(input[start..end], last and eof_on_last));
        start = end;
    }
    if (!eof_on_last or input.len == 0) {
        try actual.appendSlice(std.testing.allocator, try decoder.feed("", true));
    }
    try std.testing.expectEqualStrings(expected, actual.items);
    try std.testing.expectError(error.StreamFinished, decoder.feed("", true));
    try std.testing.expectError(error.StreamFinished, decoder.feed("more", false));
}

test "stream decoder every partition matches whole-buffer BOM decoding" {
    const encoding = @import("encoding.zig");
    const samples = [_][]const u8{
        "",
        "A",
        "\x00\xff",
        "\xef",
        "\xef\xbb",
        "\xff",
        "\xfe",
        "\xffX",
        "\xef\xbbX",
        "\xef\xbb\xbf",
        "\xef\xbb\xbf\xff\n",
        "\xef\xbb\xbf\xef\xbb\xbf",
        "\xff\xfe",
        "\xfe\xff",
        "\xff\xfeA\x00\xe9\x00",
        "\xfe\xff\x00A\x00\xe9",
        "\xff\xfe\x3d\xd8\x00\xde",
        "\xfe\xff\xd8\x3d\xde\x00",
        "\xff\xfeA\x00\x3d\xd8\x00\xde",
        "\xfe\xff\x00A\xd8\x3d\xde\x00",
        "\xff\xfe\xff\xfeA\x00",
        "\xfe\xff\xfe\xff\x00A",
        "\xff\xfe\xff\xfe\xff\xfeA\x00",
        "\xfe\xff\xfe\xff\xfe\xff\x00A",
        "\xff\xfeA\x00\xff\xfeB\x00",
        "\xfe\xff\x00A\xfe\xff\x00B",
        "\xff\xfe\xfe\xffA\x00",
        "\xfe\xff\xff\xfe\x00A",
        "\xff\xfe\x00\xd8",
        "\xfe\xff\xdc\x00",
        "\xff\xfe\x00\xd8A\x00",
        "\xfe\xff\xd8\x00\x00A",
        "\xff\xfe\x00\xd8\x00\xd8\x00\xdc",
        "\xfe\xff\xd8\x00\xd8\x00\xdc\x00",
        "\xff\xfeA",
        "\xfe\xffA",
        "\xff\xfe\x00\xd8A",
        "\xfe\xff\xd8\x00A",
        "\xff\xfe\x00\xdcA",
        "\xfe\xff\xdc\x00A",
        "\xff\xfe\x3d\xd8\x00\xdeA",
        "\xfe\xff\xd8\x3d\xde\x00A",
        "\xff\xfe\x00\xd8A\x00\n\x00z",
        "\xfe\xff\xd8\x00\x00A\x00\nz",
    };
    for (samples) |input| {
        std.debug.assert(input.len <= 10);
        var expected = try encoding.decode(std.testing.allocator, input);
        defer expected.deinit(std.testing.allocator);
        const partitions = if (input.len < 2) 1 else @as(usize, 1) << @intCast(input.len - 1);
        for (0..partitions) |cuts| {
            inline for (.{ false, true }) |eof_on_last| {
                try checkPartition(std.testing.allocator, input, expected.bytes, cuts, eof_on_last);
            }
        }
    }
}

test "stream decoder passthrough borrows input without allocations" {
    const testing = std.testing;
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    var raw = Decoder.init(failing.allocator());
    defer raw.deinit();
    const input = "raw\x00\xff";
    const first = try raw.feed(input, false);
    try testing.expectEqual(input.ptr, first.ptr);
    try testing.expectEqualStrings(input, first);
    const middle_bom = "\xef\xbb\xbfmore";
    try testing.expectEqualStrings(middle_bom, try raw.feed(middle_bom, true));

    var utf8 = Decoder.init(failing.allocator());
    defer utf8.deinit();
    try testing.expectEqualStrings("", try utf8.feed("\xef", false));
    try testing.expectEqualStrings("", try utf8.feed("\xbb", false));
    const tail = "\xbfhello\xff";
    const result = try utf8.feed(tail, true);
    try testing.expectEqualStrings("hello\xff", result);
    try testing.expectEqual(tail.ptr + 1, result.ptr);
    try testing.expectEqual(@as(usize, 0), failing.alloc_index);
}

test "stream decoder copies a split non-BOM prefix and reuses UTF-16 output" {
    const testing = std.testing;
    var raw = Decoder.init(testing.allocator);
    defer raw.deinit();
    try testing.expectEqualStrings("", try raw.feed("\xef", false));
    try testing.expectEqualStrings("\xefX", try raw.feed("X", false));
    const tail = "rest";
    const borrowed = try raw.feed(tail, true);
    try testing.expectEqual(tail.ptr, borrowed.ptr);

    var utf = Decoder.init(testing.allocator);
    defer utf.deinit();
    const first = try utf.feed("\xff\xfeA\x00", false);
    try testing.expectEqualStrings("A", first);
    const pointer = first.ptr;
    const second = try utf.feed("B\x00", true);
    try testing.expectEqualStrings("B", second);
    try testing.expectEqual(pointer, second.ptr);
}

fn allocationTest(allocator: std.mem.Allocator, input: []const u8) !void {
    var expected = try @import("encoding.zig").decode(std.testing.allocator, input);
    defer expected.deinit(std.testing.allocator);
    var decoder = Decoder.init(allocator);
    defer decoder.deinit();
    var actual: std.ArrayList(u8) = .empty;
    defer actual.deinit(std.testing.allocator);
    for (input) |byte| {
        const chunk = [1]u8{byte};
        try actual.appendSlice(std.testing.allocator, try decoder.feed(&chunk, false));
    }
    try actual.appendSlice(std.testing.allocator, try decoder.feed("", true));
    try std.testing.expectEqualStrings(expected.bytes, actual.items);
}

fn allocationGrowthTest(allocator: std.mem.Allocator) !void {
    var decoder = Decoder.init(allocator);
    defer decoder.deinit();
    const input = "\xff\xfe" ++ ("A\x00" ** 512);
    try std.testing.expectEqualStrings("A" ** 512, try decoder.feed(input, true));
}

test "stream decoder frees reusable output on allocation failure" {
    const testing = std.testing;
    try testing.checkAllAllocationFailures(testing.allocator, allocationTest, .{"\xefX"});
    try testing.checkAllAllocationFailures(testing.allocator, allocationTest, .{"\xff\xfeA\x00\x00\xd8\x00\xdc\x00\xdcz"});
    try testing.checkAllAllocationFailures(testing.allocator, allocationTest, .{"\xfe\xff\xd8\x00z"});
    try testing.checkAllAllocationFailures(testing.allocator, allocationGrowthTest, .{});
}

fn retryAfterFailure(prefix: []const u8, input: []const u8, expected: []const u8) !void {
    const testing = std.testing;
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    var decoder = Decoder.init(failing.allocator());
    defer decoder.deinit();
    try testing.expectEqualStrings("", try decoder.feed(prefix, false));
    try testing.expectError(error.OutOfMemory, decoder.feed(input, true));
    failing.fail_index = std.math.maxInt(usize);
    try testing.expectEqualStrings(expected, try decoder.feed(input, true));
    try testing.expectError(error.StreamFinished, decoder.feed("", true));
}

test "stream decoder allocation failure preserves pending state for retry" {
    try retryAfterFailure("\xff\xfe\x00\xd8", "A\x00", "�A");
    try retryAfterFailure("\xff\xfe\x00\xd8z", "", "�");
    try retryAfterFailure("\xef", "X", "\xefX");
}
