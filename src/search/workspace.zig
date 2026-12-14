//! Reusable per-worker input storage. Existing APIs remain allocation-scoped;
//! callers searching many files can retain the large line buffer explicitly.
const std = @import("std");

pub const Workspace = struct {
    allocator: std.mem.Allocator,
    buffer: []u8 = &.{},

    pub fn init(allocator: std.mem.Allocator) Workspace {
        return .{ .allocator = allocator };
    }
    pub fn deinit(self: *Workspace) void {
        self.allocator.free(self.buffer);
        self.* = init(self.allocator);
    }

    pub fn ensureBuffer(self: *Workspace, size: usize) ![]u8 {
        if (self.buffer.len < size) self.buffer = try self.allocator.realloc(self.buffer, size);
        return self.buffer[0..size];
    }
};
