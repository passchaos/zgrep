//! File storage used by searchers. Large regular files can be mapped; other
//! inputs use the standard I/O reader. Storage is released by deinit.
const std = @import("std");
const builtin = @import("builtin");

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
        if (self.mapped) |bytes| std.posix.munmap(bytes);
        self.* = undefined;
    }

    pub fn load(allocator: std.mem.Allocator, io: std.Io, path: []const u8, options: Options) !Input {
        const stdin = std.mem.eql(u8, path, "-");
        const file = if (stdin) std.Io.File.stdin() else try std.Io.Dir.cwd().openFile(io, path, .{});
        defer if (!stdin) file.close(io);
        if (!stdin) {
            if (try mapFile(io, file, options)) |mapped| return mapped;
        }
        var buffer: [64 * 1024]u8 = undefined;
        var reader = file.readerStreaming(io, &buffer);
        const bytes = try reader.interface.allocRemaining(allocator, options.max_bytes);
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
