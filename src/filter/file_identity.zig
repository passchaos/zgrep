//! File identity exclusion after ordinary traversal filters.
const std = @import("std");
const builtin = @import("builtin");
const identity = @import("fsz_identity");

pub fn matches(target: identity.Identity, inode: std.Io.File.INode, dir: std.Io.Dir, io: std.Io, path: []const u8) !bool {
    const Unsigned = std.meta.Int(.unsigned, @bitSizeOf(std.Io.File.INode));
    const hint: u64 = @intCast(@as(Unsigned, @bitCast(inode)));
    return check(target, hint, Query{ .dir = dir, .io = io, .path = path });
}

const Query = struct {
    dir: std.Io.Dir,
    io: std.Io,
    path: []const u8,
    fn read(self: Query) !identity.Identity {
        return identity.fromPath(self.dir, self.io, self.path);
    }
};

fn check(target: identity.Identity, inode: u64, query: anytype) !bool {
    // Windows directory entries do not provide a usable inode hint. A zero
    // hint on other platforms is unknown rather than evidence of inequality.
    if (builtin.os.tag != .windows and inode != 0 and inode != target.inode) return false;
    return target.eql(try query.read());
}

test "identity exclusion avoids querying unequal inode hints and verifies device identity" {
    const Fake = struct {
        calls: *usize,
        value: identity.Identity,
        err: ?anyerror = null,
        fn read(self: @This()) !identity.Identity {
            self.calls.* += 1;
            if (self.err) |err| return err;
            return self.value;
        }
    };
    const target = identity.Identity{ .device = 10, .inode = 42 };
    var calls: usize = 0;
    if (builtin.os.tag != .windows) {
        try std.testing.expect(!try check(target, 43, Fake{ .calls = &calls, .value = target, .err = error.AccessDenied }));
        try std.testing.expectEqual(@as(usize, 0), calls);
    }
    try std.testing.expect(!try check(target, 42, Fake{ .calls = &calls, .value = .{ .device = 11, .inode = 42 } }));
    try std.testing.expectEqual(@as(usize, 1), calls);
    try std.testing.expect(try check(target, 0, Fake{ .calls = &calls, .value = target }));
    try std.testing.expectEqual(@as(usize, 2), calls);
    try std.testing.expectError(error.FileNotFound, check(target, 42, Fake{ .calls = &calls, .value = target, .err = error.FileNotFound }));
    try std.testing.expectError(error.Canceled, check(target, 42, Fake{ .calls = &calls, .value = target, .err = error.Canceled }));
}
