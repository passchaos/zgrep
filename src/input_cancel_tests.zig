const std = @import("std");
const builtin = @import("builtin");
const input_mod = @import("input.zig");
const Input = input_mod.Input;
const CancellationToken = input_mod.CancellationToken;

const ScriptReader = struct {
    interface: std.Io.Reader = .{ .buffer = &.{}, .seek = 0, .end = 0, .vtable = &.{ .stream = stream, .readVec = readVec } },
    token: *CancellationToken,
    bytes: []const u8,
    position: usize = 0,
    reads: usize = 0,
    largest_request: usize = 0,
    cancel_at: ?usize = null,
    zero_at: ?usize = null,
    fail_at: ?usize = null,

    fn stream(_: *std.Io.Reader, _: *std.Io.Writer, _: std.Io.Limit) std.Io.Reader.StreamError!usize {
        return error.ReadFailed;
    }

    fn readVec(reader: *std.Io.Reader, data: [][]u8) std.Io.Reader.Error!usize {
        const self: *ScriptReader = @fieldParentPtr("interface", reader);
        self.reads += 1;
        self.largest_request = @max(self.largest_request, data[0].len);
        if (self.cancel_at == self.reads) self.token.cancel();
        if (self.fail_at == self.reads) return error.ReadFailed;
        if (self.zero_at == self.reads) return 0;
        if (self.position == self.bytes.len) return error.EndOfStream;
        const count = @min(data[0].len, self.bytes.len - self.position);
        @memcpy(data[0][0..count], self.bytes[self.position..][0..count]);
        self.position += count;
        return count;
    }
};

test "canceled input returns before opening files or reading bytes" {
    var token: CancellationToken = .init;
    token.cancel();
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.Canceled, Input.loadWithCancellation(failing.allocator(), std.testing.io, "this-path-must-not-be-opened", .{ .mmap = .always }, &token));
    try std.testing.expectError(error.Canceled, Input.loadWithCancellation(failing.allocator(), std.testing.io, "-", .{}, &token));
    var reader = std.Io.Reader.fixed("unread");
    try std.testing.expectError(error.Canceled, input_mod.readAllWithCancellation(failing.allocator(), &reader, .unlimited, &token));
    try std.testing.expectEqual(@as(usize, 0), reader.seek);
    try std.testing.expectEqual(@as(usize, 0), failing.alloc_index);
}

test "input cancellation frees prior fills and checks the final read" {
    const data = ("x" ** (64 * 1024)) ++ "tail";
    var token: CancellationToken = .init;
    var reader = ScriptReader{ .token = &token, .bytes = data, .cancel_at = 2 };
    var tracking = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    try std.testing.expectError(error.Canceled, input_mod.readAllWithCancellation(tracking.allocator(), &reader.interface, .unlimited, &token));
    try std.testing.expectEqual(@as(usize, 2), reader.reads);
    try std.testing.expectEqual(@as(usize, 64 * 1024), reader.largest_request);
    try std.testing.expectEqual(data.len, reader.position);
    try std.testing.expect(tracking.allocated_bytes > 0);
    try std.testing.expectEqual(tracking.allocated_bytes, tracking.freed_bytes);

    var eof_token: CancellationToken = .init;
    var eof = ScriptReader{ .token = &eof_token, .bytes = "", .cancel_at = 1 };
    try std.testing.expectError(error.Canceled, input_mod.readAllWithCancellation(std.testing.allocator, &eof.interface, .unlimited, &eof_token));
    try std.testing.expectEqual(@as(usize, 1), eof.reads);
}

test "input zero reads are retried and still observe cancellation" {
    var token: CancellationToken = .init;
    var reader = ScriptReader{ .token = &token, .bytes = "raw\x00\xff", .zero_at = 1 };
    const bytes = try input_mod.readAllWithCancellation(std.testing.allocator, &reader.interface, .unlimited, &token);
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings("raw\x00\xff", bytes);
    try std.testing.expectEqual(@as(usize, 3), reader.reads);

    var canceled_token: CancellationToken = .init;
    var canceled = ScriptReader{ .token = &canceled_token, .bytes = "unread", .zero_at = 1, .cancel_at = 1 };
    try std.testing.expectError(error.Canceled, input_mod.readAllWithCancellation(std.testing.allocator, &canceled.interface, .unlimited, &canceled_token));
    try std.testing.expectEqual(@as(usize, 1), canceled.reads);
    try std.testing.expectEqual(@as(usize, 0), canceled.position);
}

test "input finite limits probe one extra byte and accept exact EOF" {
    const data = "a" ** (64 * 1024 + 1);
    const sizes = [_]usize{ 0, 1, 64 * 1024 - 1, 64 * 1024, 64 * 1024 + 1 };
    for (sizes) |size| {
        var token: CancellationToken = .init;
        var exact = std.Io.Reader.fixed(data[0..size]);
        const bytes = try input_mod.readAllWithCancellation(std.testing.allocator, &exact, .limited(size), &token);
        defer std.testing.allocator.free(bytes);
        try std.testing.expectEqualStrings(data[0..size], bytes);
        if (size < data.len) {
            var overflow = std.Io.Reader.fixed(data[0 .. size + 1]);
            try std.testing.expectError(error.StreamTooLong, input_mod.readAllWithCancellation(std.testing.allocator, &overflow, .limited(size), &token));
            try std.testing.expectEqual(size + 1, overflow.seek);
        }
    }
    var token: CancellationToken = .init;
    var reader = ScriptReader{ .token = &token, .bytes = "four", .cancel_at = 2 };
    try std.testing.expectError(error.Canceled, input_mod.readAllWithCancellation(std.testing.allocator, &reader.interface, .limited(3), &token));
}

test "input preserves ordinary reader failures and null-token reading" {
    var token: CancellationToken = .init;
    var reader = ScriptReader{ .token = &token, .bytes = "first", .fail_at = 2 };
    try std.testing.expectError(error.ReadFailed, input_mod.readAllWithCancellation(std.testing.allocator, &reader.interface, .unlimited, &token));
    var canceled_token: CancellationToken = .init;
    var canceled = ScriptReader{ .token = &canceled_token, .bytes = "first", .fail_at = 1, .cancel_at = 1 };
    try std.testing.expectError(error.Canceled, input_mod.readAllWithCancellation(std.testing.allocator, &canceled.interface, .unlimited, &canceled_token));
    var raw = std.Io.Reader.fixed("original\x00\xff");
    const bytes = try input_mod.readAllWithCancellation(std.testing.allocator, &raw, .unlimited, null);
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings("original\x00\xff", bytes);
    var exact = std.Io.Reader.fixed("abc");
    const limited = try input_mod.readAllWithCancellation(std.testing.allocator, &exact, .limited(3), null);
    defer std.testing.allocator.free(limited);
    try std.testing.expectEqualStrings("abc", limited);
}

const CancelIo = struct {
    threadlocal var stat_token: ?*CancellationToken = null;

    fn stat(userdata: ?*anyopaque, file: std.Io.File) std.Io.File.StatError!std.Io.File.Stat {
        const result = try std.testing.io.vtable.fileStat(userdata, file);
        stat_token.?.cancel();
        return result;
    }

    fn operate(userdata: ?*anyopaque, operation: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
        if (operation == .file_read_streaming) return error.Canceled;
        return std.testing.io.vtable.operate(userdata, operation);
    }
};

fn mappedPathCount(path: []const u8) !usize {
    const file = try std.Io.Dir.cwd().openFile(std.testing.io, "/proc/self/maps", .{});
    defer file.close(std.testing.io);
    var buffer: [4096]u8 = undefined;
    var reader = file.readerStreaming(std.testing.io, &buffer);
    const bytes = try reader.interface.allocRemaining(std.testing.allocator, .limited(4 * 1024 * 1024));
    defer std.testing.allocator.free(bytes);
    return std.mem.count(u8, bytes, path);
}

test "input cancellation loads real buffered and mapped files and releases a canceled mapping" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const data = ("x" ** (64 * 1024)) ++ "\x00\xff\ntail";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "input", .data = data });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "input", std.testing.allocator);
    defer std.testing.allocator.free(path);
    var token: CancellationToken = .init;
    var buffered = try Input.loadWithCancellation(std.testing.allocator, std.testing.io, path, .{ .mmap = .never }, &token);
    defer buffered.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(data, buffered.bytes);
    try std.testing.expect(buffered.allocated != null);
    try std.testing.expectError(error.StreamTooLong, Input.loadWithCancellation(std.testing.allocator, std.testing.io, path, .{ .mmap = .never, .max_bytes = .limited(data.len - 1) }, &token));
    if (builtin.os.tag == .linux) {
        var mapped = try Input.loadWithCancellation(std.testing.allocator, std.testing.io, path, .{ .mmap = .always }, &token);
        try std.testing.expectEqualStrings(data, mapped.bytes);
        try std.testing.expect(mapped.mapped != null);
        mapped.deinit(std.testing.allocator);
        const before = try mappedPathCount(path);
        var canceled_token: CancellationToken = .init;
        CancelIo.stat_token = &canceled_token;
        defer CancelIo.stat_token = null;
        var vtable = std.testing.io.vtable.*;
        vtable.fileStat = CancelIo.stat;
        const io = std.Io{ .userdata = std.testing.io.userdata, .vtable = &vtable };
        try std.testing.expectError(error.Canceled, Input.loadWithCancellation(std.testing.allocator, io, path, .{ .mmap = .always }, &canceled_token));
        try std.testing.expect(canceled_token.isCanceled());
        try std.testing.expectEqual(before, try mappedPathCount(path));
    }
}

test "input file-reader owner preserves external I/O cancellation without setting the token" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "input", .data = "not consumed" });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "input", std.testing.allocator);
    defer std.testing.allocator.free(path);
    var token: CancellationToken = .init;
    var vtable = std.testing.io.vtable.*;
    vtable.operate = CancelIo.operate;
    const io = std.Io{ .userdata = std.testing.io.userdata, .vtable = &vtable };
    try std.testing.expectError(error.Canceled, Input.loadWithCancellation(std.testing.allocator, io, path, .{ .mmap = .never }, &token));
    try std.testing.expect(!token.isCanceled());
    try std.testing.expectError(error.Canceled, Input.loadWithCancellation(std.testing.allocator, io, path, .{ .mmap = .never }, null));
}

fn readAllocationTest(allocator: std.mem.Allocator) !void {
    const data = ("q" ** (3 * 64 * 1024)) ++ "\x00\nz";
    var token: CancellationToken = .init;
    var reader = ScriptReader{ .token = &token, .bytes = data, .zero_at = 1 };
    const bytes = try input_mod.readAllWithCancellation(allocator, &reader.interface, .limited(data.len), &token);
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings(data, bytes);
}

fn loadAllocationTest(allocator: std.mem.Allocator, path: []const u8) !void {
    var token: CancellationToken = .init;
    var input = try Input.loadWithCancellation(allocator, std.testing.io, path, .{ .mmap = .never }, &token);
    defer input.deinit(allocator);
    try std.testing.expectEqualStrings(("q" ** (3 * 64 * 1024)) ++ "tail", input.bytes);
}

test "input cancellation reading releases every allocation on failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, readAllocationTest, .{});
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "input", .data = ("q" ** (3 * 64 * 1024)) ++ "tail" });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "input", std.testing.allocator);
    defer std.testing.allocator.free(path);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, loadAllocationTest, .{path});
}
