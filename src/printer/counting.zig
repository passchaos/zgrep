//! Count bytes accepted by an underlying writer without changing its buffering.
const std = @import("std");
pub const Counting = struct {
    writer: std.Io.Writer = .{ .buffer = &.{}, .end = 0, .vtable = &.{ .drain = drain } },
    underlying: *std.Io.Writer,
    count: u64 = 0,
    pub fn init(writer: *std.Io.Writer) Counting {
        return .{ .underlying = writer };
    }

    fn drain(writer: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *Counting = @fieldParentPtr("writer", writer);
        if (data.len == 0) return 0;
        var written: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            try self.underlying.writeAll(bytes);
            written += bytes.len;
            self.count += bytes.len;
        }
        for (0..splat) |_| {
            const bytes = data[data.len - 1];
            try self.underlying.writeAll(bytes);
            written += bytes.len;
            self.count += bytes.len;
        }
        return written;
    }
};

test "counting forwards buffered writes and repeated byte data without an extra buffer" {
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var counting = Counting.init(&output.writer);
    try counting.writer.print("{s}:{d}", .{ "a", 3 });
    try counting.writer.splatByteAll('-', 4);
    try counting.writer.writeAll("\n");
    try std.testing.expectEqualStrings("a:3----\n", output.written());
    try std.testing.expectEqual(@as(u64, output.written().len), counting.count);
    try std.testing.expectEqual(@as(usize, 0), counting.writer.buffer.len);
}
