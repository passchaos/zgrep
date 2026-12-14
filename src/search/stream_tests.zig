const std = @import("std");
const Searcher = @import("../searcher.zig").Searcher;
const Workspace = @import("workspace.zig").Workspace;
const types = @import("types.zig");
const Matcher = @import("../matcher.zig").Matcher;

const Recorder = struct {
    output: std.Io.Writer.Allocating,
    fn emit(context: ?*anyopaque, event: types.Event) !bool {
        const self: *Recorder = @ptrCast(@alignCast(context.?));
        try self.output.writer.print("{s}:{d}:{d}:", .{ @tagName(event.kind), event.line_number, event.byte_offset });
        if (event.span) |span| try self.output.writer.print("{d}:{d}:", .{ span.start, span.end });
        try self.output.writer.writeAll(event.bytes);
        try self.output.writer.writeByte(0xff);
        return true;
    }
};

test "reader matches slice events across chunks with context Unicode and EOF" {
    const allocator = std.testing.allocator;
    const inputs = [_][]const u8{
        "a\nhit hit\nb\nhit\nc\nd\ne\nhit\nf",
        "a\r\nhit\r\nb\r\nhit\r\n",
        "a\x00hit hit\x00b\x00hit\x00last",
        "é猫\nhit é猫\nlast",
        "\xff\xfea\x00\n\x00h\x00i\x00t\x00\n\x00\x3d\xd8\x00\xde",
        "\xfe\xff\x00h\x00i\x00t\x00\n\xd8\x00\x00A\x00\n\xdc\x00B",
        "\xef\xbb\xbfhit\nlast",
        "\xef\xbbhit\n",
    };
    for (inputs) |input| {
        var decoded = try @import("../encoding.zig").decode(allocator, input);
        defer decoded.deinit(allocator);
        for ([_]types.Options{
            .{ .binary = .text, .before_context = 1, .after_context = 1, .count_matches = true },
            .{ .binary = .text, .invert = true, .max_count = 2, .before_context = 2, .after_context = 1 },
            .{ .binary = .text, .crlf = true, .before_context = 1, .after_context = 1 },
            .{ .binary = .text, .terminator = 0, .count_matches = true },
        }) |options| {
            var matcher = try Matcher.init(allocator, &.{"hit"}, .{ .terminator = options.terminator });
            defer matcher.deinit();
            const searcher = Searcher.init(allocator, options);
            var expected = Recorder{ .output = .init(allocator) };
            defer expected.output.deinit();
            const slice_stats = try searcher.searchDecodedSlice(&matcher, decoded.bytes, .{ .context = &expected, .emit = Recorder.emit });
            for ([_]usize{ 1, 2, 3, 7, 31, 65536 }) |size| {
                var actual = Recorder{ .output = .init(allocator) };
                defer actual.output.deinit();
                var reader = std.Io.Reader.fixed(input);
                const stats = try searcher.searchReader(&matcher, &reader, .{ .buffer_size = size }, .{ .context = &actual, .emit = Recorder.emit });
                try std.testing.expectEqualDeep(slice_stats, stats);
                try std.testing.expectEqualSlices(u8, expected.output.written(), actual.output.written());
            }
        }
    }
}

test "reader limits apply to records and raw input and zero max count reads nothing" {
    const allocator = std.testing.allocator;
    var matcher = try Matcher.init(allocator, &.{"hit"}, .{});
    defer matcher.deinit();
    const searcher = Searcher.init(allocator, .{ .binary = .text });
    var long = std.Io.Reader.fixed("long line\nhit\n");
    try std.testing.expectError(error.LineTooLong, searcher.searchReader(&matcher, &long, .{ .buffer_size = 2, .max_line_bytes = 4 }, null));
    var limited = std.Io.Reader.fixed("hit\nlast\n");
    try std.testing.expectError(error.StreamTooLong, searcher.searchReader(&matcher, &limited, .{ .buffer_size = 2, .max_bytes = .limited(4) }, null));
    var exact = std.Io.Reader.fixed("hit\n");
    try std.testing.expectEqual(@as(u64, 1), (try searcher.searchReader(&matcher, &exact, .{ .max_bytes = .limited(4) }, null)).matched_lines);
    var untouched = std.Io.Reader.fixed("hit\n");
    _ = try Searcher.init(allocator, .{ .max_count = 0 }).searchReader(&matcher, &untouched, .{ .buffer_size = 0 }, null);
    try std.testing.expectEqual(@as(usize, 0), untouched.seek);
}

test "reader binary event comes before lines in its fill and conversion preserves offsets" {
    const allocator = std.testing.allocator;
    var matcher = try Matcher.init(allocator, &.{"hit"}, .{});
    defer matcher.deinit();
    var events = Recorder{ .output = .init(std.testing.allocator) };
    defer events.output.deinit();
    var reader = std.Io.Reader.fixed("hit\x00hit\n");
    const converted = try Searcher.init(allocator, .{ .binary = .convert }).searchReader(&matcher, &reader, .{ .buffer_size = 8 }, .{ .context = &events, .emit = Recorder.emit });
    try std.testing.expectEqual(@as(?u64, 3), converted.binary_offset);
    try std.testing.expectEqual(@as(u64, 2), converted.matched_lines);
    try std.testing.expect(std.mem.startsWith(u8, events.output.written(), "binary:0:3:"));
    try std.testing.expect(std.mem.indexOf(u8, events.output.written(), "match:2:4:") != null);
    var quit_reader = std.Io.Reader.fixed("hit\n\x00hit\n");
    const quit = try Searcher.init(allocator, .{ .binary = .quit }).searchReader(&matcher, &quit_reader, .{ .buffer_size = 16 }, null);
    try std.testing.expectEqual(@as(u64, 0), quit.matched_lines);
    try std.testing.expectEqual(@as(?u64, 4), quit.binary_offset);
    var late_reader = std.Io.Reader.fixed("hit\n\x00hit\n");
    const late = try Searcher.init(allocator, .{ .binary = .quit }).searchReader(&matcher, &late_reader, .{ .buffer_size = 4 }, null);
    try std.testing.expectEqual(@as(u64, 1), late.matched_lines);
    try std.testing.expectEqual(@as(?u64, 4), late.binary_offset);
}

test "custom binary byte equal to the line terminator still detects data" {
    const allocator = std.testing.allocator;
    var matcher = try Matcher.init(allocator, &.{"hit"}, .{});
    defer matcher.deinit();
    var reader = std.Io.Reader.fixed("hit\nhit\n");
    const quit_searcher = Searcher.init(allocator, .{ .binary = .quit, .binary_byte = '\n' });
    const quit = try quit_searcher.searchReader(&matcher, &reader, .{}, null);
    try std.testing.expectEqual(@as(?u64, 3), quit.binary_offset);
    try std.testing.expectEqual(@as(u64, 0), quit.matched_lines);
    const slice = try quit_searcher.searchSlice(&matcher, "hit\nhit\n", null);
    try std.testing.expectEqual(@as(?u64, 3), slice.binary_offset);
    try std.testing.expectEqual(@as(u64, 0), slice.matched_lines);
    var converted_reader = std.Io.Reader.fixed("hit\nhit\n");
    const converted = try Searcher.init(allocator, .{ .binary = .convert, .binary_byte = '\n' }).searchReader(&matcher, &converted_reader, .{}, null);
    try std.testing.expectEqual(@as(?u64, 3), converted.binary_offset);
    try std.testing.expectEqual(@as(u64, 2), converted.matched_lines);
}

test "reader early match and sink stops do not consume the next fill" {
    const allocator = std.testing.allocator;
    var matcher = try Matcher.init(allocator, &.{"hit"}, .{});
    defer matcher.deinit();
    var reader = std.Io.Reader.fixed("hit\nmore\n");
    const stats = try Searcher.init(allocator, .{ .binary = .text, .max_count = 1 }).searchReader(&matcher, &reader, .{ .buffer_size = 4 }, null);
    try std.testing.expectEqual(@as(usize, 4), reader.seek);
    try std.testing.expectEqual(@as(u64, 1), stats.matched_lines);
    const Stop = struct {
        fn emit(_: ?*anyopaque, _: types.Event) !bool {
            return false;
        }
    };
    var stopped_reader = std.Io.Reader.fixed("hit\nmore\n");
    const stopped = try Searcher.init(allocator, .{ .binary = .text }).searchReader(&matcher, &stopped_reader, .{ .buffer_size = 4 }, .{ .context = null, .emit = Stop.emit });
    try std.testing.expectEqual(@as(usize, 4), stopped_reader.seek);
    try std.testing.expect(stopped.stopped);
}

fn allocationRun(allocator: std.mem.Allocator) !void {
    var matcher = try Matcher.init(allocator, &.{"hit"}, .{});
    defer matcher.deinit();
    var reader = std.Io.Reader.fixed("\xff\xfea\x00\n\x00h\x00i\x00t\x00\n\x00l\x00o\x00n\x00g\x00");
    var events = Recorder{ .output = .init(std.testing.allocator) };
    defer events.output.deinit();
    _ = try Searcher.init(allocator, .{ .binary = .text, .before_context = 1, .after_context = 1 }).searchReader(&matcher, &reader, .{ .buffer_size = 3 }, .{ .context = &events, .emit = Recorder.emit });
}

test "reader releases partial line decoder and copied context on allocation failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationRun, .{});
}

const GeneratedReader = struct {
    interface: std.Io.Reader = .{ .buffer = &.{}, .seek = 0, .end = 0, .vtable = &.{ .stream = stream, .readVec = readVec } },
    remaining: usize,
    total: usize = 0,
    fail_after: ?usize = null,
    reads: usize = 0,
    pattern: []const u8 = "hit\n",

    fn stream(_: *std.Io.Reader, _: *std.Io.Writer, _: std.Io.Limit) std.Io.Reader.StreamError!usize {
        return error.ReadFailed;
    }
    fn readVec(reader: *std.Io.Reader, data: [][]u8) std.Io.Reader.Error!usize {
        const self: *GeneratedReader = @fieldParentPtr("interface", reader);
        if (self.fail_after) |limit| {
            if (self.reads >= limit) return error.ReadFailed;
        }
        self.reads += 1;
        if (self.remaining == 0) return error.EndOfStream;
        const count = @min(data[0].len, self.remaining);
        for (data[0][0..count], 0..) |*byte, i| byte.* = self.pattern[(self.total + i) % self.pattern.len];
        self.total += count;
        self.remaining -= count;
        return count;
    }
};

test "reader stops before a later read error and propagates required reads" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"hit"}, .{});
    defer matcher.deinit();
    var early = GeneratedReader{ .remaining = 1024, .fail_after = 2 };
    const stats = try Searcher.init(std.testing.allocator, .{ .binary = .text, .max_count = 1 }).searchReader(&matcher, &early.interface, .{ .buffer_size = 4 }, null);
    try std.testing.expectEqual(@as(u64, 1), stats.matched_lines);
    try std.testing.expectEqual(@as(usize, 2), early.reads);
    var needed = GeneratedReader{ .remaining = 1024, .fail_after = 2 };
    try std.testing.expectError(error.ReadFailed, Searcher.init(std.testing.allocator, .{ .binary = .text }).searchReader(&matcher, &needed.interface, .{ .buffer_size = 4 }, null));
}

test "reader searches eight MiB with a fixed half MiB allocator" {
    var storage: [512 * 1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    const allocator = fixed.allocator();
    var matcher = try Matcher.init(allocator, &.{"hit"}, .{});
    defer matcher.deinit();
    var reader = GeneratedReader{ .remaining = 8 * 1024 * 1024 };
    const stats = try Searcher.init(allocator, .{ .binary = .text, .count_matches = true }).searchReader(&matcher, &reader.interface, .{}, null);
    try std.testing.expectEqual(@as(u64, 2 * 1024 * 1024), stats.matches);
    try std.testing.expectEqual(@as(u64, 8 * 1024 * 1024), stats.bytes_searched);
    try std.testing.expect(fixed.end_index < storage.len);
}

test "reader retains context for large input under a fixed allocator budget" {
    var storage: [512 * 1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    const allocator = fixed.allocator();
    var matcher = try Matcher.init(allocator, &.{"hit"}, .{});
    defer matcher.deinit();
    const Counter = struct {
        matches: usize = 0,
        context: usize = 0,
        fn emit(context: ?*anyopaque, event: types.Event) !bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (event.kind == .match) self.matches += 1;
            if (event.kind == .context) self.context += 1;
            return true;
        }
    };
    var counter: Counter = .{};
    const pattern = "skip\nhit\nskip\n";
    var reader = GeneratedReader{ .remaining = pattern.len * 100000, .pattern = pattern };
    const stats = try Searcher.init(allocator, .{ .binary = .text, .before_context = 2, .after_context = 1 }).searchReader(&matcher, &reader.interface, .{}, .{ .context = &counter, .emit = Counter.emit });
    try std.testing.expectEqual(@as(u64, 100000), stats.matched_lines);
    try std.testing.expectEqual(@as(usize, 100000), counter.matches);
    try std.testing.expectEqual(@as(usize, 200000), counter.context);
    try std.testing.expect(fixed.end_index < storage.len);
}

test "reader reads required after context and stops before a further failing read" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"hit"}, .{});
    defer matcher.deinit();
    var reader = GeneratedReader{ .remaining = 16, .pattern = "hit\nno!\n", .fail_after = 3 };
    const stats = try Searcher.init(std.testing.allocator, .{ .binary = .text, .max_count = 1, .after_context = 1 }).searchReader(&matcher, &reader.interface, .{ .buffer_size = 4 }, null);
    try std.testing.expectEqual(@as(usize, 3), reader.reads);
    try std.testing.expectEqual(@as(u64, 1), stats.matched_lines);
    try std.testing.expectEqual(@as(u64, 4), stats.bytes_searched);
}

test "configured raw slice reader and already-decoded slice agree" {
    const allocator = std.testing.allocator;
    var matcher = try Matcher.init(allocator, &.{"€"}, .{});
    defer matcher.deinit();
    const encoding = try @import("../encoding/labels.zig").Encoding.forLabel("windows-1252");
    const searcher = Searcher.init(allocator, .{ .encoding = encoding });
    const raw = "\x80\n";
    var reader = std.Io.Reader.fixed(raw);
    const slice = try searcher.searchSlice(&matcher, raw, null);
    const streamed = try searcher.searchReader(&matcher, &reader, .{}, null);
    const decoded = try searcher.searchDecodedSlice(&matcher, "€\n", null);
    try std.testing.expectEqual(@as(u64, 1), slice.matched_lines);
    try std.testing.expectEqualDeep(slice, streamed);
    try std.testing.expectEqualDeep(slice, decoded);
}

test "disabled BOM sniffing preserves raw bytes in slice and reader" {
    const allocator = std.testing.allocator;
    var matcher = try Matcher.init(allocator, &.{"^alpha"}, .{});
    defer matcher.deinit();
    const input = "\xef\xbb\xbfalpha\n";
    const disabled = Searcher.init(allocator, .{ .bom_sniffing = false });
    var reader = std.Io.Reader.fixed(input);
    try std.testing.expectEqual(@as(u64, 0), (try disabled.searchSlice(&matcher, input, null)).matched_lines);
    try std.testing.expectEqual(@as(u64, 0), (try disabled.searchReader(&matcher, &reader, .{}, null)).matched_lines);
    try std.testing.expectEqual(@as(u64, 1), (try Searcher.init(allocator, .{}).searchSlice(&matcher, input, null)).matched_lines);
}

test "search workspace reuses storage while resetting per-file state" {
    const allocator = std.testing.allocator;
    var workspace = Workspace.init(allocator);
    defer workspace.deinit();
    var matcher = try Matcher.init(allocator, &.{"hit"}, .{});
    defer matcher.deinit();
    const first_searcher = Searcher.init(allocator, .{ .max_count = 1, .before_context = 1, .after_context = 1 });
    var first = std.Io.Reader.fixed("a\nhit\nb\nhit\n");
    const stats = try first_searcher.searchReaderWithWorkspace(&matcher, &first, .{ .buffer_size = 64 }, &workspace, null);
    try std.testing.expectEqual(@as(u64, 1), stats.matched_lines);
    const storage = workspace.buffer.ptr;
    var second = std.Io.Reader.fixed("miss\n");
    const empty = try Searcher.init(allocator, .{}).searchReaderWithWorkspace(&matcher, &second, .{ .buffer_size = 8 }, &workspace, null);
    try std.testing.expectEqual(@as(u64, 0), empty.matched_lines);
    try std.testing.expectEqual(storage, workspace.buffer.ptr);
    var encoded = std.Io.Reader.fixed("h\x00i\x00t\x00\n\x00");
    const decoded = try Searcher.init(allocator, .{ .encoding = try @import("../encoding/labels.zig").Encoding.forLabel("utf-16le") }).searchReaderWithWorkspace(&matcher, &encoded, .{ .buffer_size = 8 }, &workspace, null);
    try std.testing.expectEqual(@as(u64, 1), decoded.matched_lines);
    try std.testing.expectEqual(storage, workspace.buffer.ptr);
}

test "search workspace frees the full grown allocation after a smaller active buffer" {
    const allocator = std.testing.allocator;
    var workspace = Workspace.init(allocator);
    defer workspace.deinit();
    var matcher = try Matcher.init(allocator, &.{"hit"}, .{});
    defer matcher.deinit();
    const input = try std.mem.concat(allocator, u8, &.{ "a" ** 100000, "hit\n" });
    defer allocator.free(input);
    var long = std.Io.Reader.fixed(input);
    const searcher = Searcher.init(allocator, .{});
    try std.testing.expectEqual(@as(u64, 1), (try searcher.searchReaderWithWorkspace(&matcher, &long, .{}, &workspace, null)).matched_lines);
    try std.testing.expect(workspace.buffer.len >= 128 * 1024);
    const storage = workspace.buffer.ptr;
    var short = std.Io.Reader.fixed("hit\n");
    try std.testing.expectEqual(@as(u64, 1), (try searcher.searchReaderWithWorkspace(&matcher, &short, .{ .buffer_size = 16 }, &workspace, null)).matched_lines);
    try std.testing.expectEqual(storage, workspace.buffer.ptr);
}

test "finish bytes distinguish satisfied after context from actual EOF" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"hit"}, .{});
    defer matcher.deinit();
    for ([_]struct { after: usize, input: []const u8, expected: u64 }{
        .{ .after = 1, .input = "hit\nmiss\n", .expected = 4 },
        .{ .after = 9, .input = "hit\nmiss\n", .expected = 9 },
        .{ .after = 2, .input = "hit\nhit\nmiss\n", .expected = 8 },
    }) |case| {
        const searcher = Searcher.init(std.testing.allocator, .{ .max_count = 1, .after_context = case.after });
        var reader = std.Io.Reader.fixed(case.input);
        try std.testing.expectEqual(case.expected, (try searcher.searchReader(&matcher, &reader, .{}, null)).bytes_searched);
        try std.testing.expectEqual(case.expected, (try searcher.searchDecodedSlice(&matcher, case.input, null)).bytes_searched);
    }
}

test "multiline-safe literal retains incremental reader stop and raw byte budget" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"hit"}, .{ .multiline = true });
    defer matcher.deinit();
    var reader = std.Io.Reader.fixed("hit\nextra\n");
    const stats = try Searcher.init(std.testing.allocator, .{ .multiline = true, .max_count = 1 }).searchReader(&matcher, &reader, .{ .buffer_size = 4, .max_bytes = .limited(4) }, null);
    try std.testing.expectEqual(@as(u64, 1), stats.matched_lines);
    try std.testing.expectEqual(@as(u64, 4), stats.bytes_searched);
}
