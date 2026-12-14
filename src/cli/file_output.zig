//! File-atomic output with bounded worker buffering. Large outputs take the
//! shared writer lock and stream until that file completes.
const std = @import("std");

pub const Shared = struct {
    io: std.Io,
    writer: *std.Io.Writer,
    separator: ?[]const u8 = null,
    mutex: std.Io.Mutex = .init,
    printed: bool = false,
    failed: bool = false,
};

pub const Output = struct {
    writer: std.Io.Writer = .{ .buffer = &.{}, .end = 0, .vtable = &.{ .drain = drain } },
    shared: *Shared,
    allocator: std.mem.Allocator,
    storage: *std.ArrayList(u8),
    limit: usize,
    locked: bool = false,
    finished: bool = false,
    peak_buffered: usize = 0,
    failure: ?anyerror = null,

    pub fn init(shared: *Shared, allocator: std.mem.Allocator, storage: *std.ArrayList(u8), limit: usize) Output {
        storage.clearRetainingCapacity();
        return .{ .shared = shared, .allocator = allocator, .storage = storage, .limit = limit };
    }

    /// Flush even when the search failed after emitting partial records.
    /// All exits release any lock acquired by the streaming path.
    pub fn finish(self: *Output) std.Io.Writer.Error!void {
        if (self.finished) return;
        defer {
            if (self.locked) self.shared.mutex.unlock(self.shared.io);
            self.locked = false;
            self.finished = true;
            self.storage.clearRetainingCapacity();
        }
        if (self.storage.items.len != 0) try self.begin();
        if (self.locked and self.shared.failed) return error.WriteFailed;
    }

    fn begin(self: *Output) std.Io.Writer.Error!void {
        if (self.locked) return;
        self.shared.mutex.lockUncancelable(self.shared.io);
        self.locked = true;
        if (self.shared.failed) return error.WriteFailed;
        if (self.shared.printed) {
            if (self.shared.separator) |separator| self.shared.writer.writeAll(separator) catch {
                self.shared.failed = true;
                return error.WriteFailed;
            };
        }
        self.shared.printed = true;
        if (self.storage.items.len != 0) {
            self.shared.writer.writeAll(self.storage.items) catch {
                self.shared.failed = true;
                return error.WriteFailed;
            };
            self.storage.clearRetainingCapacity();
        }
    }

    fn write(self: *Output, bytes: []const u8) std.Io.Writer.Error!void {
        if (bytes.len == 0) return;
        if (self.finished) return error.WriteFailed;
        if (!self.locked and bytes.len <= self.limit - self.storage.items.len) {
            self.storage.appendSlice(self.allocator, bytes) catch {
                self.failure = error.OutOfMemory;
                return error.WriteFailed;
            };
            self.peak_buffered = @max(self.peak_buffered, self.storage.items.len);
            return;
        }
        try self.begin();
        self.shared.writer.writeAll(bytes) catch {
            self.shared.failed = true;
            return error.WriteFailed;
        };
    }

    fn drain(writer: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *Output = @fieldParentPtr("writer", writer);
        if (data.len == 0) return 0;
        var accepted: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            try self.write(bytes);
            accepted += bytes.len;
        }
        for (0..splat) |_| {
            const bytes = data[data.len - 1];
            try self.write(bytes);
            accepted += bytes.len;
        }
        return accepted;
    }
};

test "worker output skips empty files and separates complete file blocks" {
    var buffer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buffer.deinit();
    var shared = Shared{ .io = std.testing.io, .writer = &buffer.writer, .separator = "--\n" };
    var storage: std.ArrayList(u8) = .empty;
    defer storage.deinit(std.testing.allocator);
    var empty = Output.init(&shared, std.testing.allocator, &storage, 16);
    try empty.finish();
    try std.testing.expect(!shared.printed);
    var first = Output.init(&shared, std.testing.allocator, &storage, 16);
    try first.writer.writeAll("a:hit\n");
    try std.testing.expectEqualStrings("", buffer.written());
    try first.finish();
    var second = Output.init(&shared, std.testing.allocator, &storage, 16);
    try second.writer.writeAll("b:hit\n");
    try second.finish();
    try std.testing.expectEqualStrings("a:hit\n--\nb:hit\n", buffer.written());
    try std.testing.expect(!second.locked);
}

test "large worker output pivots to streaming without retaining its file" {
    var buffer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buffer.deinit();
    var shared = Shared{ .io = std.testing.io, .writer = &buffer.writer };
    var storage: std.ArrayList(u8) = .empty;
    defer storage.deinit(std.testing.allocator);
    var output = Output.init(&shared, std.testing.allocator, &storage, 8);
    try output.writer.writeAll("prefix");
    try output.writer.splatByteAll('x', 4096);
    try std.testing.expect(output.locked);
    try std.testing.expect(output.peak_buffered <= 8);
    try std.testing.expectEqual(@as(usize, 0), storage.items.len);
    try output.finish();
    try std.testing.expectEqual(@as(usize, 4102), buffer.written().len);
    try std.testing.expectEqualStrings("prefix", buffer.written()[0..6]);
    try std.testing.expect(shared.mutex.tryLock());
    shared.mutex.unlock(std.testing.io);
}

test "worker output releases its shared lock after an external write failure" {
    var failing: std.Io.Writer = .failing;
    var shared = Shared{ .io = std.testing.io, .writer = &failing };
    var storage: std.ArrayList(u8) = .empty;
    defer storage.deinit(std.testing.allocator);
    var output = Output.init(&shared, std.testing.allocator, &storage, 4);
    try std.testing.expectError(error.WriteFailed, output.writer.writeAll("too large"));
    try std.testing.expectError(error.WriteFailed, output.finish());
    try std.testing.expect(shared.failed);
    try std.testing.expect(!output.locked);
    try std.testing.expect(shared.mutex.tryLock());
    shared.mutex.unlock(std.testing.io);
}
