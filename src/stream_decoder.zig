//! Incremental automatic BOM decoding with a reusable UTF-8 output buffer.
const std = @import("std");
const utf16 = @import("icuz").utf16;
const types = @import("encoding/types.zig");
const Transcoder = @import("encoding/transcoder.zig").Transcoder;
pub const Options = types.Options;

const Mode = enum { detect, raw, utf16_le, utf16_be, named };
const State = struct {
    mode: Mode = .detect,
    prefix: [3]u8 = undefined,
    prefix_len: u2 = 0,
    odd: ?u8 = null,
    high: ?u16 = null,
    payload_start: bool = true,
    transcoder: ?Transcoder = null,
    finished: bool = false,
};

pub const Decoder = struct {
    pub const Options = types.Options;

    allocator: std.mem.Allocator,
    options: types.Options = .{},
    output: std.ArrayList(u8) = .empty,
    state: State = .{},
    last_result: []const u8 = "",
    last_owned: bool = false,
    result_taken: bool = false,

    pub fn init(allocator: std.mem.Allocator) Decoder {
        return initWithOptions(allocator, .{});
    }

    pub fn initWithOptions(allocator: std.mem.Allocator, options: types.Options) Decoder {
        var self = Decoder{ .allocator = allocator, .options = options };
        if (!options.bom_sniffing) self.activateSelected();
        return self;
    }

    /// Release reusable storage and reset the decoder to its initial state.
    pub fn deinit(self: *Decoder) void {
        self.output.deinit(self.allocator);
        self.* = initWithOptions(self.allocator, self.options);
    }

    /// Return newly decoded bytes, which either borrow input or use the
    /// decoder's reusable buffer. Consume them before the next feed/deinit;
    /// borrowed input must remain alive for that duration. An incomplete BOM,
    /// UTF-16 unit, or surrogate pair can produce an empty result.
    ///
    /// Automatic unmarked/UTF-8 BOM input passes through without validation.
    /// Explicit encodings transcode with replacement, including explicit UTF-8.
    /// eof flushes pending bytes and may accompany empty input. After a
    /// successful eof, every further feed returns error.StreamFinished.
    /// Allocation failure preserves parsing state so the same input can be retried.
    pub fn feed(self: *Decoder, input: []const u8, eof: bool) ![]const u8 {
        if (self.state.finished) return error.StreamFinished;
        const previous = self.state;
        self.output.clearRetainingCapacity();
        self.last_result = "";
        self.last_owned = false;
        errdefer {
            self.state = previous;
            self.output.clearRetainingCapacity();
        }

        var remaining = input;
        if (self.state.mode == .detect) {
            const previous_prefix_len = self.state.prefix_len;
            var cursor: usize = 0;
            var bom_length: u2 = 0;
            while (self.state.mode == .detect and cursor < input.len) : (cursor += 1) {
                self.state.prefix[self.state.prefix_len] = input[cursor];
                self.state.prefix_len += 1;
                bom_length = self.detectPrefix();
            }
            if (self.state.mode == .detect) {
                if (!eof) return "";
                // BomPeeker strips a two-byte UTF-16 mark independently of
                // PossibleBom's three-byte requirement for encoding selection.
                if (self.options.bom_sniffing and self.state.prefix_len == 2 and
                    ((self.state.prefix[0] == 0xff and self.state.prefix[1] == 0xfe) or
                        (self.state.prefix[0] == 0xfe and self.state.prefix[1] == 0xff)))
                {
                    self.state.prefix_len = 0;
                }
                self.activateSelected();
            }
            remaining = input[cursor..];
            // PossibleBom requires three source bytes even for UTF-16. Its
            // third byte is payload and belongs to the current input chunk.
            if (bom_length == 2) remaining = input[cursor - 1 ..];
            if (self.state.prefix_len != 0) {
                if (previous_prefix_len == 0) {
                    // Every inspected byte belongs to this input, so it can
                    // pass through directly after a BOM mismatch.
                    remaining = input;
                } else if (self.state.mode == .raw) {
                    try self.output.appendSlice(self.allocator, self.state.prefix[0..self.state.prefix_len]);
                } else if (self.state.mode == .named) {
                    try self.state.transcoder.?.feed(self.allocator, self.state.prefix[0..self.state.prefix_len], false, &self.output);
                } else {
                    try self.feedUtf16(self.state.prefix[0..self.state.prefix_len], false);
                }
                self.state.prefix_len = 0;
            }
        }

        if (self.state.mode == .raw) {
            if (self.output.items.len == 0) {
                return self.result(remaining, false, eof);
            }
            try self.output.appendSlice(self.allocator, remaining);
        } else if (self.state.mode == .named) {
            try self.state.transcoder.?.feed(self.allocator, remaining, eof, &self.output);
        } else {
            try self.feedUtf16(remaining, eof);
        }
        return self.result(self.output.items, true, eof);
    }

    /// Whether the resolved mode converts input to UTF-8. While the initial
    /// BOM prefix remains incomplete, no mode has been resolved yet.
    pub fn isTranscoding(self: *const Decoder) bool {
        return switch (self.state.mode) {
            .named, .utf16_le, .utf16_be => true,
            .raw, .detect => false,
        };
    }

    /// Transfer the last feed's result after successful EOF. Borrowed raw input
    /// stays borrowed; owned output survives decoder deinit without a copy.
    /// Results from earlier feeds must already have been consumed by the caller.
    pub fn takeResult(self: *Decoder) !types.Decoded {
        if (!self.state.finished) return error.StreamNotFinished;
        if (self.result_taken) return error.ResultTaken;
        if (self.last_owned) {
            const bytes = self.output.items;
            const owned = if (self.output.capacity != 0) self.output.allocatedSlice() else null;
            self.output = .empty;
            self.last_result = bytes;
            self.last_owned = false;
            self.result_taken = true;
            return .{ .bytes = bytes, .owned = owned };
        }
        self.result_taken = true;
        return .{ .bytes = self.last_result };
    }

    fn result(self: *Decoder, bytes: []const u8, owned: bool, eof: bool) []const u8 {
        self.state.finished = eof;
        self.last_result = bytes;
        self.last_owned = owned;
        return bytes;
    }

    fn activateSelected(self: *Decoder) void {
        if (self.options.encoding) |encoding| {
            self.activate(encoding.kind);
        } else self.state.mode = .raw;
    }

    fn activate(self: *Decoder, kind: @import("icuz").charset.Encoding) void {
        switch (kind) {
            .utf16_le => self.state.mode = .utf16_le,
            .utf16_be => self.state.mode = .utf16_be,
            else => {
                self.state.mode = .named;
                self.state.transcoder = Transcoder.init(kind);
            },
        }
    }

    fn detectPrefix(self: *Decoder) u2 {
        const prefix = self.state.prefix;
        switch (self.state.prefix_len) {
            1 => {
                if (prefix[0] != 0xef and prefix[0] != 0xff and prefix[0] != 0xfe) {
                    self.activateSelected();
                }
            },
            2 => {
                if (!((prefix[0] == 0xff and prefix[1] == 0xfe) or
                    (prefix[0] == 0xfe and prefix[1] == 0xff) or
                    (prefix[0] == 0xef and prefix[1] == 0xbb)))
                {
                    self.activateSelected();
                }
            },
            3 => {
                if (prefix[0] == 0xff and prefix[1] == 0xfe) {
                    self.state.mode = .utf16_le;
                    self.state.prefix_len = 0;
                    return 2;
                }
                if (prefix[0] == 0xfe and prefix[1] == 0xff) {
                    self.state.mode = .utf16_be;
                    self.state.prefix_len = 0;
                    return 2;
                }
                self.activateSelected();
                if (std.mem.eql(u8, &prefix, "\xef\xbb\xbf")) {
                    self.state.prefix_len = 0;
                    return 3;
                }
            },
            else => unreachable,
        }
        return 0;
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
        var scalar_units: usize = 0;
        while (input.len - cursor >= 2) {
            if (scalar_units == 0 and self.state.high == null and input.len - cursor >= 64) {
                // Serialized UTF-16 can begin at any byte alignment, including
                // after completing a carried odd byte. Load bytes, then use
                // std's shuffle to separate the two bytes of each code unit.
                const block = @as(*align(1) const @Vector(64, u8), @ptrCast(input.ptr + cursor)).*;
                const lanes = std.simd.deinterlace(2, block);
                const low = if (endian == .little) lanes[0] else lanes[1];
                const high = if (endian == .little) lanes[1] else lanes[0];
                if (@reduce(.Or, high) == 0 and @reduce(.Or, low) < 0x80) {
                    const ascii: [32]u8 = low;
                    try self.output.appendSlice(self.allocator, &ascii);
                    self.state.payload_start = false;
                    cursor += 64;
                    continue;
                }
                const non_ascii = (high != @as(@Vector(32, u8), @splat(0))) |
                    (low >= @as(@Vector(32, u8), @splat(0x80)));
                if (std.simd.countTrues(non_ascii) <= 4) {
                    // Sparse windows still contain long ASCII runs. Copy the
                    // known prefix, then let the existing decoder handle the
                    // first non-ASCII unit, including BOMs and surrogates.
                    const prefix: usize = std.simd.firstTrue(non_ascii).?;
                    if (prefix != 0) {
                        const ascii: [32]u8 = low;
                        try self.output.appendSlice(self.allocator, ascii[0..prefix]);
                        self.state.payload_start = false;
                        cursor += prefix * 2;
                    }
                    scalar_units = 1;
                } else {
                    // Dense windows retain bounded scalar work before another
                    // probe, avoiding repeated overlapping vector loads.
                    scalar_units = 32;
                }
            }
            try self.acceptUnit(std.mem.readInt(u16, input[cursor..][0..2], endian));
            cursor += 2;
            if (scalar_units != 0) scalar_units -= 1;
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
    try retryAfterFailure("\xff\xfe", "A\x00" ** 96, "A" ** 96);
}

fn checkUtf16VectorSplit(input: []const u8, expected: []const u8, cut: usize) !void {
    var decoder = Decoder.init(std.testing.allocator);
    defer decoder.deinit();
    var actual: std.ArrayList(u8) = .empty;
    defer actual.deinit(std.testing.allocator);
    try actual.appendSlice(std.testing.allocator, try decoder.feed(input[0..cut], false));
    try actual.appendSlice(std.testing.allocator, try decoder.feed(input[cut..], true));
    try std.testing.expectEqualStrings(expected, actual.items);
}

test "stream decoder UTF16 ASCII blocks preserve boundaries surrogates BOM and controls" {
    const pair_boundary = ([_]u16{'A'} ** 31) ++ [_]u16{ 0xd83d, 0xde00 } ++ ([_]u16{'B'} ** 64);
    const low_boundary = ([_]u16{'A'} ** 31) ++ [_]u16{0xdc00} ++ ([_]u16{'B'} ** 64);
    const high_then_ascii = [_]u16{0xd800} ++ ([_]u16{'A'} ** 96);
    const latin_boundary = ([_]u16{'A'} ** 31) ++ [_]u16{0x00e9} ++ ([_]u16{'B'} ** 64);
    const cjk_boundary = ([_]u16{'A'} ** 64) ++ [_]u16{0x4e2d} ++ ([_]u16{'B'} ** 64);
    const initial_bom = [_]u16{0xfeff} ++ ([_]u16{'A'} ** 96);
    const content_bom = ([_]u16{'A'} ** 32) ++ [_]u16{0xfeff} ++ ([_]u16{'B'} ** 64);
    const controls = ([_]u16{'A'} ** 16) ++ [_]u16{ 0, '\n' } ++ ([_]u16{'B'} ** 78);
    const high_tail = ([_]u16{'A'} ** 32) ++ [_]u16{0xd800};
    const low_tail = ([_]u16{'A'} ** 32) ++ [_]u16{0xdc00};
    const ascii = [_]u16{'A'} ** 96;
    const samples = [_]struct { units: []const u16, expected: []const u8, odd: ?u8 = null }{
        .{ .units = &pair_boundary, .expected = ("A" ** 31) ++ "😀" ++ ("B" ** 64) },
        .{ .units = &low_boundary, .expected = ("A" ** 31) ++ "�" ++ ("B" ** 64) },
        .{ .units = &high_then_ascii, .expected = "�" ++ ("A" ** 96) },
        .{ .units = &latin_boundary, .expected = ("A" ** 31) ++ "é" ++ ("B" ** 64) },
        .{ .units = &cjk_boundary, .expected = ("A" ** 64) ++ "中" ++ ("B" ** 64) },
        .{ .units = &initial_bom, .expected = "A" ** 96 },
        .{ .units = &content_bom, .expected = ("A" ** 32) ++ "\u{feff}" ++ ("B" ** 64) },
        .{ .units = &controls, .expected = ("A" ** 16) ++ "\x00\n" ++ ("B" ** 78) },
        .{ .units = &ascii, .expected = ("A" ** 96) ++ "�", .odd = 0x41 },
        .{ .units = &high_tail, .expected = ("A" ** 32) ++ "�", .odd = 0x41 },
        .{ .units = &low_tail, .expected = ("A" ** 32) ++ "��", .odd = 0x41 },
    };
    for ([_]std.builtin.Endian{ .little, .big }) |endian| {
        for (samples) |sample| {
            const byte_count = 2 + sample.units.len * 2 + @as(usize, if (sample.odd != null) 1 else 0);
            const storage = try std.testing.allocator.alloc(u8, byte_count + 1);
            defer std.testing.allocator.free(storage);
            // Deliberately offset the source: the SIMD path must never require
            // u16 alignment, even when byte carries resume within a chunk.
            const input = storage[1..];
            std.mem.writeInt(u16, input[0..2], 0xfeff, endian);
            for (sample.units, 0..) |unit, index| std.mem.writeInt(u16, input[2 + index * 2 ..][0..2], unit, endian);
            if (sample.odd) |byte| input[byte_count - 1] = byte;
            for (0..input.len + 1) |cut| try checkUtf16VectorSplit(input, sample.expected, cut);
        }
    }
}

const sparse_utf16_row = ([_]u16{'f'} ** 10) ++ [_]u16{0x732b} ++
    ([_]u16{'a'} ** 12) ++ [_]u16{0x732b} ++ ([_]u16{'p'} ** 103) ++ [_]u16{'\n'};
const sparse_utf16_text = ("f" ** 10) ++ "猫" ++ ("a" ** 12) ++ "猫" ++ ("p" ** 103) ++ "\n";
const dense_utf16_pairs = [_]u16{'A'} ++ ([_]u16{ 0xd83d, 0xde00 } ** 16) ++ ([_]u16{'B'} ** 64);
const dense_utf16_text = "A" ++ ("😀" ** 16) ++ ("B" ** 64);

fn utf16TestStorage(units: []const u16, endian: std.builtin.Endian) ![]u8 {
    const storage = try std.testing.allocator.alloc(u8, 1 + 2 + units.len * 2);
    const bytes = storage[1..];
    std.mem.writeInt(u16, bytes[0..2], 0xfeff, endian);
    for (units, 0..) |unit, index| std.mem.writeInt(u16, bytes[2 + index * 2 ..][0..2], unit, endian);
    return storage;
}

test "stream decoder sparse UTF16 prefixes preserve mixed dense and surrogate regions" {
    const rows_then_dense = (sparse_utf16_row ** 3) ++ ([_]u16{0x4e2d} ** 32) ++ sparse_utf16_row ++ ([_]u16{'z'} ** 64);
    const mixed_text = (sparse_utf16_text ** 3) ++ ("中" ** 32) ++ sparse_utf16_text ++ ("z" ** 64);
    const dense_bom = ([_]u16{0xfeff} ** 8) ++ ([_]u16{'A'} ** 64);
    const sparse_scalars = ([_]u16{'A'} ** 20) ++ [_]u16{ 0x732b, 0x00e9, 0xd83d, 0xde00, 0, '\n' } ++ ([_]u16{'B'} ** 64);
    const samples = [_]struct { units: []const u16, text: []const u8 }{
        .{ .units = &sparse_utf16_row, .text = sparse_utf16_text },
        .{ .units = &rows_then_dense, .text = mixed_text },
        .{ .units = &dense_utf16_pairs, .text = dense_utf16_text },
        .{ .units = &dense_bom, .text = ("\u{feff}" ** 7) ++ ("A" ** 64) },
        .{ .units = &sparse_scalars, .text = ("A" ** 20) ++ "猫é😀\x00\n" ++ ("B" ** 64) },
    };
    for ([_]std.builtin.Endian{ .little, .big }) |endian| {
        for (samples) |sample| {
            const storage = try utf16TestStorage(sample.units, endian);
            defer std.testing.allocator.free(storage);
            const input = storage[1..];
            for (0..input.len + 1) |cut| try checkUtf16VectorSplit(input, sample.text, cut);
            for ([_]usize{ 1, 2, 3, 7, 31, 32, 63, 64, 65, 127, 128, 129, 257 }) |size| {
                var decoder = Decoder.init(std.testing.allocator);
                defer decoder.deinit();
                var actual: std.ArrayList(u8) = .empty;
                defer actual.deinit(std.testing.allocator);
                var offset: usize = 0;
                while (offset < input.len) {
                    const end = @min(input.len, offset + size);
                    try actual.appendSlice(std.testing.allocator, try decoder.feed(input[offset..end], false));
                    offset = end;
                }
                try actual.appendSlice(std.testing.allocator, try decoder.feed("", true));
                try std.testing.expectEqualStrings(sample.text, actual.items);
            }
        }
    }
}

fn sparseUtf16AllocationTest(allocator: std.mem.Allocator, endian: std.builtin.Endian) !void {
    const units = (sparse_utf16_row ** 8) ++ dense_utf16_pairs;
    const expected = (sparse_utf16_text ** 8) ++ dense_utf16_text;
    const storage = try utf16TestStorage(&units, endian);
    defer std.testing.allocator.free(storage);
    var decoder = Decoder.init(allocator);
    defer decoder.deinit();
    try std.testing.expectEqualStrings(expected, try decoder.feed(storage[1..], true));
}

test "stream decoder sparse UTF16 allocation failures clean up both mixed paths" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, sparseUtf16AllocationTest, .{std.builtin.Endian.little});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, sparseUtf16AllocationTest, .{std.builtin.Endian.big});
}

test "stream decoder sparse-prefix OOM restores initial BOM and pending units" {
    const units = [_]u16{0xfeff} ++ sparse_utf16_row;
    for ([_]std.builtin.Endian{ .little, .big }) |endian| {
        const storage = try utf16TestStorage(&units, endian);
        defer std.testing.allocator.free(storage);
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
        const allocator = failing.allocator();
        var decoder = Decoder.init(allocator);
        defer decoder.deinit();
        // Let the ASCII prefix fit, then fail the growth required by the cat.
        // A retry must strip the initial payload BOM again and emit no duplicate.
        try decoder.output.ensureTotalCapacityPrecise(allocator, 10);
        failing.fail_index = failing.alloc_index;
        try std.testing.expectError(error.OutOfMemory, decoder.feed(storage[1..], true));
        failing.fail_index = std.math.maxInt(usize);
        failing.resize_fail_index = std.math.maxInt(usize);
        try std.testing.expectEqualStrings(sparse_utf16_text, try decoder.feed(storage[1..], true));
    }
}

const NamedCase = struct { options: types.Options, input: []const u8, expected: []const u8 };

fn checkNamedPartition(sample: NamedCase, cuts: usize, eof_on_last: bool) !void {
    var decoder = Decoder.initWithOptions(std.testing.allocator, sample.options);
    defer decoder.deinit();
    var actual: std.ArrayList(u8) = .empty;
    defer actual.deinit(std.testing.allocator);
    var start: usize = 0;
    for (1..sample.input.len + 1) |end| {
        const last = end == sample.input.len;
        if (!last and cuts & (@as(usize, 1) << @intCast(end - 1)) == 0) continue;
        try actual.appendSlice(std.testing.allocator, try decoder.feed(sample.input[start..end], last and eof_on_last));
        start = end;
    }
    if (!eof_on_last) try actual.appendSlice(std.testing.allocator, try decoder.feed("", true));
    try std.testing.expectEqualStrings(sample.expected, actual.items);
    try std.testing.expectError(error.StreamFinished, decoder.feed("", true));
}

test "stream decoder named encodings and BOM precedence match every partition" {
    const samples = [_]NamedCase{
        .{ .options = .{ .encoding = .{ .kind = .utf8 } }, .input = "X\xff", .expected = "X�" },
        .{ .options = .{ .encoding = .{ .kind = .windows_1252 } }, .input = "\xef\xbb\xbfX\xff", .expected = "Xÿ" },
        .{ .options = .{ .encoding = .{ .kind = .windows_1252 } }, .input = "\xef\xbb\xbf\xef\xbb\xbfX", .expected = "ï»¿X" },
        .{ .options = .{ .encoding = .{ .kind = .utf8 } }, .input = "\xef\xbb\xbf\xef\xbb\xbf\xff", .expected = "�" },
        .{ .options = .{ .encoding = .{ .kind = .utf16_be } }, .input = "\xff\xfeA\x00", .expected = "A" },
        .{ .options = .{ .encoding = .{ .kind = .utf8 } }, .input = "\xfe\xff\x00A", .expected = "A" },
        .{ .options = .{ .encoding = .{ .kind = .windows_1252 } }, .input = "\xff\xfe\xff\xfeA\x00", .expected = "A" },
        .{ .options = .{ .encoding = .{ .kind = .utf16_le }, .bom_sniffing = false }, .input = "\xff\xfe\xff\xfeA\x00", .expected = "\u{feff}A" },
        .{ .options = .{ .encoding = .{ .kind = .utf8 }, .bom_sniffing = false }, .input = "\xef\xbb\xbf\xef\xbb\xbfX\xff", .expected = "\u{feff}X�" },
        .{ .options = .{ .bom_sniffing = false }, .input = "\xff\xfeA\x00", .expected = "\xff\xfeA\x00" },
        .{ .options = .{ .encoding = .{ .kind = .gbk } }, .input = "\x81\x30\x81\x30", .expected = "\u{80}" },
        .{ .options = .{ .encoding = .{ .kind = .big5 } }, .input = "\x88\x62\x88\xa3", .expected = "Ê\u{304}ê\u{304}" },
        .{ .options = .{ .encoding = .{ .kind = .iso_2022_jp } }, .input = "\x1b$B$3\x1b(BA", .expected = "こA" },
    };
    for (samples) |sample| {
        const partitions = @as(usize, 1) << @intCast(sample.input.len - 1);
        for (0..partitions) |cuts| {
            inline for (.{ false, true }) |eof_on_last| try checkNamedPartition(sample, cuts, eof_on_last);
        }
    }
}

test "stream decoder short BOM stripping is independent of encoding override" {
    const samples = [_]struct { sample: NamedCase, transcoding: bool }{
        .{ .sample = .{ .options = .{}, .input = "\xff\xfe", .expected = "" }, .transcoding = false },
        .{ .sample = .{ .options = .{}, .input = "\xfe\xff", .expected = "" }, .transcoding = false },
        .{ .sample = .{ .options = .{ .encoding = .{ .kind = .utf16_le } }, .input = "\xff\xfe", .expected = "" }, .transcoding = true },
        .{ .sample = .{ .options = .{ .encoding = .{ .kind = .utf16_be } }, .input = "\xfe\xff", .expected = "" }, .transcoding = true },
        .{ .sample = .{ .options = .{ .encoding = .{ .kind = .utf16_be } }, .input = "\xff\xfe", .expected = "" }, .transcoding = true },
        .{ .sample = .{ .options = .{ .encoding = .{ .kind = .windows_1252 } }, .input = "\xff\xfe", .expected = "" }, .transcoding = true },
        .{ .sample = .{ .options = .{ .encoding = .{ .kind = .windows_1252 } }, .input = "\xfe\xff", .expected = "" }, .transcoding = true },
        .{ .sample = .{ .options = .{ .encoding = .{ .kind = .utf8 } }, .input = "\xff\xfe", .expected = "" }, .transcoding = true },
        .{ .sample = .{ .options = .{ .bom_sniffing = false }, .input = "\xff\xfe", .expected = "\xff\xfe" }, .transcoding = false },
        .{ .sample = .{ .options = .{ .encoding = .{ .kind = .utf16_le }, .bom_sniffing = false }, .input = "\xff\xfe", .expected = "" }, .transcoding = true },
        .{ .sample = .{ .options = .{ .encoding = .{ .kind = .utf16_be }, .bom_sniffing = false }, .input = "\xff\xfe", .expected = "\u{fffe}" }, .transcoding = true },
        .{ .sample = .{ .options = .{ .encoding = .{ .kind = .windows_1252 }, .bom_sniffing = false }, .input = "\xff\xfe", .expected = "ÿþ" }, .transcoding = true },
        .{ .sample = .{ .options = .{ .encoding = .{ .kind = .windows_1252 }, .bom_sniffing = false }, .input = "\xfe\xff", .expected = "þÿ" }, .transcoding = true },
        .{ .sample = .{ .options = .{ .encoding = .{ .kind = .utf8 }, .bom_sniffing = false }, .input = "\xff\xfe", .expected = "��" }, .transcoding = true },
        .{ .sample = .{ .options = .{}, .input = "\xef\xbb\xbf", .expected = "" }, .transcoding = false },
        .{ .sample = .{ .options = .{ .encoding = .{ .kind = .utf8 } }, .input = "\xef\xbb\xbf", .expected = "" }, .transcoding = true },
    };
    for (samples) |item| {
        var decoder = Decoder.initWithOptions(std.testing.allocator, item.sample.options);
        defer decoder.deinit();
        try std.testing.expectEqualStrings(item.sample.expected, try decoder.feed(item.sample.input, true));
        try std.testing.expectEqual(item.transcoding, decoder.isTranscoding());
        const partitions = @as(usize, 1) << @intCast(item.sample.input.len - 1);
        for (0..partitions) |cuts| {
            inline for (.{ false, true }) |eof_on_last| try checkNamedPartition(item.sample, cuts, eof_on_last);
        }
    }
}

test "stream decoder waits for the third UTF-16 BOM byte and preserves that payload" {
    var decoder = Decoder.init(std.testing.allocator);
    defer decoder.deinit();
    try std.testing.expectEqualStrings("", try decoder.feed("\xff", false));
    try std.testing.expect(!decoder.isTranscoding());
    try std.testing.expectEqualStrings("", try decoder.feed("\xfe", false));
    try std.testing.expect(!decoder.isTranscoding());
    try std.testing.expectEqualStrings("A", try decoder.feed("A\x00", true));
    try std.testing.expect(decoder.isTranscoding());
}

test "stream decoder takeResult transfers allocation and preserves borrowed input" {
    var raw = Decoder.init(std.testing.allocator);
    defer raw.deinit();
    try std.testing.expectError(error.StreamNotFinished, raw.takeResult());
    const input = "\xef\xbb\xbfraw\xff";
    _ = try raw.feed(input, true);
    var borrowed = try raw.takeResult();
    defer borrowed.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("raw\xff", borrowed.bytes);
    try std.testing.expectEqual(input.ptr + 3, borrowed.bytes.ptr);
    try std.testing.expect(borrowed.owned == null);
    try std.testing.expectError(error.ResultTaken, raw.takeResult());

    var named = Decoder.initWithOptions(std.testing.allocator, .{ .encoding = .{ .kind = .utf8 } });
    defer named.deinit();
    const output = try named.feed("X\xff", true);
    var owned = try named.takeResult();
    defer owned.deinit(std.testing.allocator);
    try std.testing.expectEqual(output.ptr, owned.bytes.ptr);
    try std.testing.expect(owned.owned != null);
    try std.testing.expect(owned.owned.?.len >= owned.bytes.len);
    named.deinit();
    try std.testing.expectEqualStrings("X�", owned.bytes);
}

fn namedAllocationTest(allocator: std.mem.Allocator) !void {
    var decoder = Decoder.initWithOptions(allocator, .{ .encoding = .{ .kind = .windows_1252 } });
    defer decoder.deinit();
    _ = try decoder.feed("\xe9" ** 512, true);
    var result = try decoder.takeResult();
    defer result.deinit(allocator);
    decoder.deinit();
    try std.testing.expectEqualStrings("é" ** 512, result.bytes);
}

test "stream decoder named output transfer cleans up every allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, namedAllocationTest, .{});
}
