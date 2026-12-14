//! Encoding configuration shared by whole-buffer and incremental decoding.
const std = @import("std");
pub const Encoding = @import("labels.zig").Encoding;
pub const Options = struct {
    encoding: ?Encoding = null,
    bom_sniffing: bool = true,
};

pub const Decoded = struct {
    bytes: []const u8,
    owned: ?[]u8 = null,

    pub fn deinit(self: *Decoded, allocator: std.mem.Allocator) void {
        if (self.owned) |bytes| allocator.free(bytes);
        self.* = .{ .bytes = "" };
    }
};
