//! Borrow stdout metadata once; ordinary pipes leave traversal unchanged.
const std = @import("std");
const builtin = @import("builtin");
const identity = @import("zgrep").file_identity;

const windows = struct {
    extern "kernel32" fn GetFileType(std.os.windows.HANDLE) callconv(.winapi) u32;
};

/// Metadata acquisition is best effort, as in rg's stdout handle builder.
/// The file handle is borrowed and never read, sought, or closed.
pub fn get(file: std.Io.File, io: std.Io) !?identity.Identity {
    try io.checkCancel();
    if (builtin.os.tag == .windows and windows.GetFileType(file.handle) != 1) return null;
    const stat = file.stat(io) catch |err| {
        if (err == error.Canceled) return error.Canceled;
        return null;
    };
    if (stat.kind != .file) return null;
    return identity.fromFile(file, io) catch |err| {
        if (err == error.Canceled) return error.Canceled;
        return null;
    };
}

test "stdout identity borrows regular files without changing their position" {
    const allocator = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "out", .data = "needle\n" });
    const file = try temporary.dir.openFile(std.testing.io, "out", .{});
    defer file.close(std.testing.io);
    const value = try get(file, std.testing.io);
    try std.testing.expect(value != null);
    try std.testing.expect(value.?.eql(try identity.fromPath(temporary.dir, std.testing.io, "out")));
    var buffer: [64]u8 = undefined;
    var reader = file.readerStreaming(std.testing.io, &buffer);
    const bytes = try reader.interface.allocRemaining(allocator, .unlimited);
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings("needle\n", bytes);
}

test "stdout identity disables ordinary metadata failures and preserves cancellation" {
    const Fake = struct {
        fn denied(_: ?*anyopaque, _: std.Io.File) std.Io.File.StatError!std.Io.File.Stat {
            return error.AccessDenied;
        }
        fn canceled(_: ?*anyopaque, _: std.Io.File) std.Io.File.StatError!std.Io.File.Stat {
            return error.Canceled;
        }
        fn pipe(_: ?*anyopaque, file: std.Io.File) std.Io.File.StatError!std.Io.File.Stat {
            var value = try std.testing.io.vtable.fileStat(std.testing.io.userdata, file);
            value.kind = .named_pipe;
            return value;
        }
    };
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const file = try temporary.dir.createFile(std.testing.io, "out", .{});
    defer file.close(std.testing.io);
    var vtable = std.testing.io.vtable.*;
    var io = std.Io{ .userdata = std.testing.io.userdata, .vtable = &vtable };
    vtable.fileStat = Fake.denied;
    try std.testing.expect((try get(file, io)) == null);
    vtable.fileStat = Fake.canceled;
    try std.testing.expectError(error.Canceled, get(file, io));
    vtable.fileStat = Fake.pipe;
    try std.testing.expect((try get(file, io)) == null);
    io = std.testing.io;
    try std.testing.expect((try get(file, io)) != null);
}
