//! File storage used by searchers. Large regular files can be mapped; other
//! inputs use the standard I/O reader. Storage is released by deinit.
const std = @import("std");
const builtin = @import("builtin");
pub const CancellationToken = @import("search/types.zig").CancellationToken;

pub const Options = struct {
    mmap: enum { auto, never, always } = .never,
    max_bytes: std.Io.Limit = .unlimited,
    buffer_size: usize = 64 * 1024,
    max_line_bytes: ?usize = null,
};

pub const Input = struct {
    bytes: []const u8,
    allocated: ?[]u8 = null,
    mapped: ?[]align(std.heap.page_size_min) const u8 = null,

    pub fn deinit(self: *Input, allocator: std.mem.Allocator) void {
        if (self.allocated) |bytes| allocator.free(bytes);
        if (self.mapped) |bytes| {
            if (builtin.os.tag == .linux) std.posix.munmap(bytes) else unreachable;
        }
        self.* = undefined;
    }

    pub fn load(allocator: std.mem.Allocator, io: std.Io, path: []const u8, options: Options) !Input {
        return Input.loadWithCancellation(allocator, io, path, options, null);
    }

    /// Load complete file/stdin storage, observing cooperative cancellation
    /// before/after mapping and between raw input fills. A canceled load owns
    /// no remaining storage. Unlimited null-token loading retains the fast path.
    pub fn loadWithCancellation(allocator: std.mem.Allocator, io: std.Io, path: []const u8, options: Options, token: ?*const CancellationToken) !Input {
        try checkCancellation(token);
        const stdin = std.mem.eql(u8, path, "-");
        const file = if (stdin) std.Io.File.stdin() else std.Io.Dir.cwd().openFile(io, path, .{}) catch |err| {
            try checkCancellation(token);
            return err;
        };
        defer if (!stdin) file.close(io);
        try checkCancellation(token);
        if (!stdin) {
            if (mapFile(io, file, options) catch |err| {
                try checkCancellation(token);
                return err;
            }) |mapped| {
                var result = mapped;
                errdefer result.deinit(allocator);
                try checkCancellation(token);
                return result;
            }
            try checkCancellation(token);
        }
        var buffer: [64 * 1024]u8 = undefined;
        var reader = file.readerStreaming(io, &buffer);
        const bytes = readAllWithCancellation(allocator, &reader.interface, options.max_bytes, token) catch |err| {
            // std.Io.Reader's facade exposes ReadFailed. The concrete file
            // reader preserves the original external I/O cancellation error.
            if (err == error.ReadFailed) {
                if (reader.err) |cause| if (cause == error.Canceled) return error.Canceled;
            }
            return err;
        };
        errdefer allocator.free(bytes);
        try checkCancellation(token);
        return .{ .bytes = bytes, .allocated = bytes };
    }

    /// Try mapping an already-open file without consuming its read position.
    /// A null result means the caller should use the standard reader instead.
    pub fn mapFile(io: std.Io, file: std.Io.File, options: Options) !?Input {
        if (builtin.os.tag != .linux or options.mmap == .never) return null;
        const stat = try file.stat(io);
        if (stat.kind != .file or stat.size == 0 or (options.mmap == .auto and stat.size < 1024 * 1024)) return null;
        const size = std.math.cast(usize, stat.size) orelse return error.StreamTooLong;
        if (options.max_bytes.toInt()) |limit| {
            if (size > limit) return error.StreamTooLong;
        }
        if (std.posix.mmap(null, size, .{ .READ = true }, .{ .TYPE = .PRIVATE }, file.handle, 0)) |mapped| {
            return .{ .bytes = mapped, .mapped = mapped };
        } else |_| {
            return null;
        }
    }
};

pub const loadWithCancellation = Input.loadWithCancellation;

/// Read the complete raw input. With a token, inspect cancellation before and
/// after every readVec fill, including zero-length reads and EOF. At a finite
/// limit, probe one additional byte to distinguish exact EOF from overflow.
/// Reader owners should restore any underlying I/O error hidden by ReadFailed;
/// this generic interface cannot inspect a concrete reader's saved error.
pub fn readAllWithCancellation(allocator: std.mem.Allocator, reader: *std.Io.Reader, limit: std.Io.Limit, token: ?*const CancellationToken) ![]u8 {
    if (token == null and limit == .unlimited) return reader.allocRemaining(allocator, limit);
    return readAllCancelable(allocator, reader, limit, token);
}

// Keep the 64 KiB scratch frame out of the null-token allocRemaining path.
noinline fn readAllCancelable(allocator: std.mem.Allocator, reader: *std.Io.Reader, limit: std.Io.Limit, token: ?*const CancellationToken) ![]u8 {
    try checkCancellation(token);
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(allocator);
    var buffer: [64 * 1024]u8 = undefined;
    var remaining = limit;
    while (true) {
        try checkCancellation(token);
        const probing = remaining == .nothing;
        const wanted = if (probing) 1 else remaining.minInt(buffer.len);
        var vector = [_][]u8{buffer[0..wanted]};
        const count = reader.readVec(&vector) catch |err| {
            try checkCancellation(token);
            switch (err) {
                error.EndOfStream => break,
                else => return err,
            }
        };
        try checkCancellation(token);
        if (count == 0) continue;
        if (probing) return error.StreamTooLong;
        bytes.appendSlice(allocator, buffer[0..count]) catch |err| {
            try checkCancellation(token);
            return err;
        };
        remaining = remaining.subtract(count).?;
    }
    const owned = bytes.toOwnedSlice(allocator) catch |err| {
        try checkCancellation(token);
        return err;
    };
    errdefer allocator.free(owned);
    try checkCancellation(token);
    return owned;
}

inline fn checkCancellation(token: ?*const CancellationToken) error{Canceled}!void {
    if (token) |value| if (value.isCanceled()) return error.Canceled;
}

test {
    _ = @import("input_cancel_tests.zig");
}

test "file input mapped and buffered storage agree and respect limits" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const data = try allocator.alloc(u8, 1024 * 1024 + 7);
    defer allocator.free(data);
    @memset(data, 'x');
    data[1024 * 1024] = '\n';
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "input", .data = data });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "input", allocator);
    defer allocator.free(path);
    var buffered = try Input.load(allocator, std.testing.io, path, .{ .mmap = .never });
    defer buffered.deinit(allocator);
    try std.testing.expectEqualSlices(u8, data, buffered.bytes);
    try std.testing.expect(buffered.allocated != null);
    if (builtin.os.tag == .linux) {
        var mapped = try Input.load(allocator, std.testing.io, path, .{ .mmap = .always });
        defer mapped.deinit(allocator);
        try std.testing.expectEqualSlices(u8, data, mapped.bytes);
        try std.testing.expect(mapped.mapped != null);
        try std.testing.expectError(error.StreamTooLong, Input.load(allocator, std.testing.io, path, .{ .mmap = .always, .max_bytes = .limited(data.len - 1) }));
    }
    try std.testing.expectError(error.StreamTooLong, Input.load(allocator, std.testing.io, path, .{ .mmap = .never, .max_bytes = .limited(data.len - 1) }));
}
