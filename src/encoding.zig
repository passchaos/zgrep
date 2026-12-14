//! Automatic BOM decoding for search input. Unmarked bytes stay borrowed;
//! UTF-16 input is converted to owned UTF-8 with replacement for malformed data.
const std = @import("std");
const utf16 = @import("icuz").utf16;
pub const Encoding = @import("encoding/labels.zig").Encoding;
pub const Options = @import("encoding/types.zig").Options;
pub const Decoded = @import("encoding/types.zig").Decoded;

/// Explicit encoding uses the same incremental engine as readers. Disabled
/// sniffing with no encoding leaves the original bytes and BOM untouched.
pub fn decodeWithOptions(allocator: std.mem.Allocator, input: []const u8, options: Options) !Decoded {
    if (options.encoding == null) {
        if (options.bom_sniffing) return decode(allocator, input);
        return .{ .bytes = input };
    }
    var decoder = @import("stream_decoder.zig").Decoder.initWithOptions(allocator, options);
    defer decoder.deinit();
    _ = try decoder.feed(input, true);
    return decoder.takeResult();
}

/// Strip a UTF-8 BOM or decode a UTF-16 LE/BE BOM. Other input is returned
/// unchanged, including invalid UTF-8. Borrowed results live as long as input.
/// UTF-16 also consumes one matching initial BOM from the remaining payload,
/// as ripgrep's BOM-stripping reader and encoding_rs decoder do in sequence.
pub fn decode(allocator: std.mem.Allocator, input: []const u8) !Decoded {
    if (std.mem.startsWith(u8, input, "\xef\xbb\xbf")) {
        return .{ .bytes = input[3..] };
    }
    if (std.mem.startsWith(u8, input, "\xff\xfe")) {
        return decodeUtf16(allocator, input[2..], .little);
    }
    if (std.mem.startsWith(u8, input, "\xfe\xff")) {
        return decodeUtf16(allocator, input[2..], .big);
    }
    return .{ .bytes = input };
}

fn decodeUtf16(allocator: std.mem.Allocator, input: []const u8, endian: std.builtin.Endian) !Decoded {
    const units = try allocator.alloc(u16, input.len / 2);
    defer allocator.free(units);
    for (units, 0..) |*unit, index| {
        unit.* = std.mem.readInt(u16, input[index * 2 ..][0..2], endian);
    }

    // Use icuz's scalar decoder for valid and malformed input alike. Its
    // strict UTF-8 conversion kernel currently fails Zig 0.16 ReleaseFast
    // compilation with "Assigned value does not match type of forward declaration".
    const odd_tail = input.len % 2 != 0;
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);
    const unit_capacity = std.math.mul(usize, units.len, 3) catch return error.OutOfMemory;
    const capacity = std.math.add(usize, unit_capacity, if (odd_tail) 3 else 0) catch return error.OutOfMemory;
    try output.ensureTotalCapacity(allocator, capacity);

    // The reader strips the source BOM before encoding_rs's fixed-encoding
    // decoder removes one matching initial BOM. Later U+FEFF and U+FFFE are
    // content; neither repeats removal nor changes the selected byte order.
    var index: usize = if (units.len != 0 and units[0] == 0xfeff) 1 else 0;
    var replace_tail = odd_tail;
    while (index < units.len) {
        const decoded = utf16.decodePacked(units, index);
        const codepoint: u21 = if (decoded == utf16.packed_invalid) 0xfffd else utf16.packedCodepoint(decoded);
        var encoded: [4]u8 = undefined;
        const length = std.unicode.utf8Encode(codepoint, &encoded) catch unreachable;
        output.appendSliceAssumeCapacity(encoded[0..length]);
        if (decoded == utf16.packed_invalid) {
            // encoding_rs consumes a final high surrogate and a partial unit
            // together, producing one replacement for those three bytes.
            if (index + 1 == units.len and units[index] >= 0xd800 and units[index] <= 0xdbff) {
                replace_tail = false;
            }
            index += 1;
        } else {
            index += utf16.packedLength(decoded);
        }
    }
    if (replace_tail) output.appendSliceAssumeCapacity("\xef\xbf\xbd");

    const bytes = try output.toOwnedSlice(allocator);
    return .{ .bytes = bytes, .owned = bytes };
}

test "encoding unmarked bytes and UTF-8 BOM borrow input" {
    const testing = std.testing;
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    const allocator = failing.allocator();
    const samples = [_][]const u8{ "", "plain\x00\xff", "\xef", "\xef\xbb", "\xfe", "\xff" };
    for (samples) |input| {
        var result = try decode(allocator, input);
        try testing.expectEqualStrings(input, result.bytes);
        try testing.expectEqual(input.ptr, result.bytes.ptr);
        try testing.expect(result.owned == null);
        result.deinit(allocator);
        try testing.expectEqualStrings("", result.bytes);
    }
    const input = "\xef\xbb\xbfhello\xff";
    var result = try decode(allocator, input);
    defer result.deinit(allocator);
    try testing.expectEqualStrings("hello\xff", result.bytes);
    try testing.expectEqual(input.ptr + 3, result.bytes.ptr);
    try testing.expect(result.owned == null);
    try testing.expectEqual(@as(usize, 0), failing.alloc_index);
}

test "encoding UTF-16 BOM decodes either byte order and supplementary scalars" {
    const testing = std.testing;
    const samples = [_][]const u8{
        "\xff\xfeA\x00\xe9\x00\x16\x4e\x3d\xd8\x00\xde\n\x00",
        "\xfe\xff\x00A\x00\xe9\x4e\x16\xd8\x3d\xde\x00\x00\n",
    };
    for (samples) |input| {
        var result = try decode(testing.allocator, input);
        defer result.deinit(testing.allocator);
        try testing.expectEqualStrings("Aé世\u{1f600}\n", result.bytes);
        try testing.expect(result.owned != null);
        try testing.expectEqual(result.owned.?.ptr, result.bytes.ptr);
    }
}

test "encoding UTF-16 strips one initial payload BOM and preserves later BOM" {
    const testing = std.testing;
    const samples = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "\xff\xfe", .expected = "" },
        .{ .input = "\xfe\xff", .expected = "" },
        .{ .input = "\xff\xfe\xff\xfe", .expected = "" },
        .{ .input = "\xfe\xff\xfe\xff", .expected = "" },
        .{ .input = "\xff\xfe\xff\xfeA\x00", .expected = "A" },
        .{ .input = "\xfe\xff\xfe\xff\x00A", .expected = "A" },
        .{ .input = "\xff\xfe\xff\xfe\xff\xfeA\x00", .expected = "\u{feff}A" },
        .{ .input = "\xfe\xff\xfe\xff\xfe\xff\x00A", .expected = "\u{feff}A" },
        .{ .input = "\xff\xfeA\x00\xff\xfeB\x00", .expected = "A\u{feff}B" },
        .{ .input = "\xfe\xff\x00A\xfe\xff\x00B", .expected = "A\u{feff}B" },
        .{ .input = "\xff\xfe\n\x00\xff\xfeA\x00", .expected = "\n\u{feff}A" },
        .{ .input = "\xfe\xff\x00\n\xfe\xff\x00A", .expected = "\n\u{feff}A" },
        .{ .input = "\xff\xfe\xfe\xffA\x00", .expected = "\u{fffe}A" },
        .{ .input = "\xfe\xff\xff\xfe\x00A", .expected = "\u{fffe}A" },
    };
    for (samples) |sample| {
        var result = try decode(testing.allocator, sample.input);
        try testing.expectEqualStrings(sample.expected, result.bytes);
        result.deinit(testing.allocator);
        result.deinit(testing.allocator);
        try testing.expect(result.owned == null);
    }
}

test "encoding UTF-16 malformed units use ripgrep replacement semantics" {
    const testing = std.testing;
    const samples = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "\xff\xfe\x00\xd8", .expected = "�" },
        .{ .input = "\xfe\xff\xdc\x00", .expected = "�" },
        .{ .input = "\xff\xfe\x00\xd8A\x00", .expected = "�A" },
        .{ .input = "\xfe\xff\xd8\x00\x00A", .expected = "�A" },
        .{ .input = "\xff\xfe\x00\xd8\x00\xd8\x00\xdc", .expected = "�\u{10000}" },
        .{ .input = "\xff\xfe\x00\xdc\x00\xdc", .expected = "��" },
        .{ .input = "\xff\xfeA", .expected = "�" },
        .{ .input = "\xfe\xffA", .expected = "�" },
        .{ .input = "\xff\xfeA\x00B", .expected = "A�" },
        .{ .input = "\xfe\xff\x00AB", .expected = "A�" },
        .{ .input = "\xff\xfe\x00\xd8A", .expected = "�" },
        .{ .input = "\xfe\xff\xd8\x00A", .expected = "�" },
        .{ .input = "\xff\xfe\x00\xdcA", .expected = "��" },
        .{ .input = "\xfe\xff\xdc\x00A", .expected = "��" },
        .{ .input = "\xff\xfe\x3d\xd8\x00\xdeA", .expected = "\u{1f600}�" },
    };
    for (samples) |sample| {
        var result = try decode(testing.allocator, sample.input);
        defer result.deinit(testing.allocator);
        try testing.expectEqualStrings(sample.expected, result.bytes);
    }
}

fn allocationTest(allocator: std.mem.Allocator, input: []const u8, expected: []const u8) !void {
    var result = try decode(allocator, input);
    defer result.deinit(allocator);
    try std.testing.expectEqualStrings(expected, result.bytes);
}

test "encoding allocations are released on every failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationTest, .{
        "\xff\xfeA\x00\x3d\xd8\x00\xde", "A\u{1f600}",
    });
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationTest, .{
        "\xfe\xff\xd8\x00\x00A",
        "�A",
    });
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationTest, .{
        "\xff\xfeA\x00B",
        "A�",
    });
}
