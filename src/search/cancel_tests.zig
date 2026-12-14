const std = @import("std");
const Searcher = @import("../searcher.zig").Searcher;
const Matcher = @import("../matcher.zig").Matcher;
const types = @import("types.zig");

const Stop = struct {
    token: *types.CancellationToken,
    events: usize = 0,

    fn emit(context: ?*anyopaque, event: types.Event) !bool {
        const self: *Stop = @ptrCast(@alignCast(context.?));
        if (event.kind == .match) {
            self.events += 1;
            self.token.cancel();
        }
        return true;
    }
};

test "pre-cancelled searches avoid reader consumption and file opening" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"hit"}, .{});
    defer matcher.deinit();
    var token: types.CancellationToken = .init;
    token.cancel();
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const searcher = Searcher.init(failing.allocator(), .{ .cancellation = &token });
    var reader = std.Io.Reader.fixed("hit\n");
    try std.testing.expect((try searcher.searchReader(&matcher, &reader, .{}, null)).stopped);
    try std.testing.expectEqual(@as(usize, 0), reader.seek);
    try std.testing.expect((try searcher.searchSlice(&matcher, "hit\n", null)).stopped);
    try std.testing.expect((try searcher.searchPath(std.testing.io, &matcher, "this-path-must-not-be-opened", .{}, null)).stopped);
    try std.testing.expect(!failing.has_induced_failure);
}

test "slice cancellation stops candidate and context scans after a delivered match" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"hit"}, .{});
    defer matcher.deinit();
    for ([_]types.Options{ .{}, .{ .before_context = 2, .after_context = 2 }, .{ .count_matches = true } }) |configuration| {
        var token: types.CancellationToken = .init;
        var stop = Stop{ .token = &token };
        var options = configuration;
        options.cancellation = &token;
        const stats = try Searcher.init(std.testing.allocator, options).searchSlice(&matcher, "hit\nhit\nlater\n", .{ .context = &stop, .emit = Stop.emit });
        try std.testing.expect(stats.stopped);
        try std.testing.expectEqual(@as(usize, 1), stop.events);
        try std.testing.expectEqual(@as(u64, 1), stats.matched_lines);
        try std.testing.expectEqual(@as(u64, 4), stats.bytes_searched);
    }
}

const Reader = struct {
    interface: std.Io.Reader = .{ .buffer = &.{}, .seek = 0, .end = 0, .vtable = &.{ .stream = stream, .readVec = readVec } },
    token: *types.CancellationToken,
    input: []const u8,
    position: usize = 0,
    reads_after_cancel: usize = 0,

    fn read(self: *Reader, destination: []u8) std.Io.Reader.Error!usize {
        if (self.token.isCanceled()) {
            self.reads_after_cancel += 1;
            return error.ReadFailed;
        }
        if (self.position == self.input.len) return error.EndOfStream;
        const count = @min(@min(destination.len, self.input.len - self.position), 3);
        @memcpy(destination[0..count], self.input[self.position..][0..count]);
        self.position += count;
        return count;
    }

    fn readVec(reader: *std.Io.Reader, data: [][]u8) std.Io.Reader.Error!usize {
        const self: *Reader = @fieldParentPtr("interface", reader);
        return self.read(data[0]);
    }

    fn stream(reader: *std.Io.Reader, writer: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *Reader = @fieldParentPtr("interface", reader);
        var bytes: [3]u8 = undefined;
        const count = try self.read(bytes[0..limit.minInt(bytes.len)]);
        try writer.writeAll(bytes[0..count]);
        return count;
    }
};

test "reader cancellation prevents another raw fill after the selected line" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"hit"}, .{});
    defer matcher.deinit();
    var token: types.CancellationToken = .init;
    var stop = Stop{ .token = &token };
    var reader = Reader{ .token = &token, .input = "hit\nhit\nlater\n" };
    const stats = try Searcher.init(std.testing.allocator, .{ .cancellation = &token }).searchReader(&matcher, &reader.interface, .{ .buffer_size = 4 }, .{ .context = &stop, .emit = Stop.emit });
    try std.testing.expect(stats.stopped);
    try std.testing.expectEqual(@as(usize, 1), stop.events);
    try std.testing.expectEqual(@as(usize, 0), reader.reads_after_cancel);
    try std.testing.expectEqual(@as(u64, 4), stats.bytes_searched);
}

test "multiline cancellation stops further physical line delivery" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"hit\\nhit"}, .{ .multiline = true });
    defer matcher.deinit();
    var token: types.CancellationToken = .init;
    var stop = Stop{ .token = &token };
    const stats = try Searcher.init(std.testing.allocator, .{ .multiline = true, .cancellation = &token }).searchSlice(&matcher, "hit\nhit\nlater\n", .{ .context = &stop, .emit = Stop.emit });
    try std.testing.expect(stats.stopped);
    try std.testing.expectEqual(@as(usize, 1), stop.events);
    try std.testing.expectEqual(@as(u64, 4), stats.bytes_searched);
}
