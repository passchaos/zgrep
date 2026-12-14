//! Read adapter matching encoding_rs_io's three-byte peeker and raw decoder
//! batches. Decoded data is returned once per batch; it is not coalesced to a
//! full caller buffer. This ordering matters for binary notifications.
const std = @import("std");
const Decoder = @import("../stream_decoder.zig").Decoder;
const Options = @import("types.zig").Options;

pub const Reader = struct {
    interface: std.Io.Reader = .{ .buffer = &.{}, .seek = 0, .end = 0, .vtable = &.{ .stream = stream, .readVec = readVec } },
    allocator: std.mem.Allocator,
    raw: *std.Io.Reader,
    decoder: Decoder,
    limit: std.Io.Limit,
    raw_read: usize = 0,
    prefix: [3]u8 = undefined,
    prefetched: bool = false,
    raw_buffer: ?[]u8 = null,
    pending: []const u8 = "",
    pending_transcoded: bool = false,
    ended: bool = false,
    failure: ?anyerror = null,

    pub fn init(allocator: std.mem.Allocator, raw: *std.Io.Reader, options: Options, limit: std.Io.Limit) Reader {
        return .{ .allocator = allocator, .raw = raw, .decoder = Decoder.initWithOptions(allocator, options), .limit = limit };
    }

    pub fn deinit(self: *Reader) void {
        if (self.raw_buffer) |buffer| self.allocator.free(buffer);
        self.decoder.deinit();
        self.* = undefined;
    }

    fn readRaw(self: *Reader, buffer: []u8) !usize {
        var wanted = buffer.len;
        if (self.limit.toInt()) |limit| wanted = @min(wanted, (limit -| self.raw_read) +| 1);
        var vector = [_][]u8{buffer[0..wanted]};
        const count = try self.raw.readVec(&vector);
        self.raw_read = std.math.add(usize, self.raw_read, count) catch return error.StreamTooLong;
        if (self.limit.toInt()) |limit| {
            if (self.raw_read > limit) return error.StreamTooLong;
        }
        return count;
    }

    fn read(self: *Reader, destination: []u8) !usize {
        if (destination.len == 0) return 0;
        while (self.pending.len == 0) {
            if (self.ended) return error.EndOfStream;
            if (!self.prefetched) {
                var length: usize = 0;
                while (length < self.prefix.len) {
                    const count = self.readRaw(self.prefix[length..]) catch |err| switch (err) {
                        error.EndOfStream => {
                            self.ended = true;
                            break;
                        },
                        else => return err,
                    };
                    length += count;
                }
                self.prefetched = true;
                self.pending = try self.decoder.feed(self.prefix[0..length], self.ended);
                self.pending_transcoded = self.decoder.isTranscoding();
            } else if (self.decoder.isTranscoding()) {
                if (self.raw_buffer == null) self.raw_buffer = try self.allocator.alloc(u8, 8 * 1024);
                const count = self.readRaw(self.raw_buffer.?) catch |err| switch (err) {
                    error.EndOfStream => blk: {
                        self.ended = true;
                        break :blk @as(usize, 0);
                    },
                    else => return err,
                };
                if (count == 0 and !self.ended) continue;
                self.pending = try self.decoder.feed(self.raw_buffer.?[0..count], self.ended);
                self.pending_transcoded = true;
            } else {
                const count = self.readRaw(destination) catch |err| switch (err) {
                    error.EndOfStream => blk: {
                        self.ended = true;
                        break :blk @as(usize, 0);
                    },
                    else => return err,
                };
                if (count == 0 and !self.ended) continue;
                self.pending = try self.decoder.feed(destination[0..count], self.ended);
                self.pending_transcoded = false;
            }
        }
        var count = @min(destination.len, self.pending.len);
        if (self.pending_transcoded and destination.len >= 4 and count < self.pending.len) {
            // encoding_rs writes complete UTF-8 scalars for ordinary buffers;
            // its tiny-buffer adapter permits splits only below four bytes.
            while (count > 0 and self.pending[count] & 0xc0 == 0x80) count -= 1;
        }
        if (destination.ptr != self.pending.ptr) @memcpy(destination[0..count], self.pending[0..count]);
        self.pending = self.pending[count..];
        return count;
    }

    fn readVec(interface: *std.Io.Reader, data: [][]u8) std.Io.Reader.Error!usize {
        const self: *Reader = @fieldParentPtr("interface", interface);
        return self.read(data[0]) catch |err| {
            if (err == error.EndOfStream) return error.EndOfStream;
            self.failure = err;
            return error.ReadFailed;
        };
    }

    fn stream(interface: *std.Io.Reader, writer: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        var buffer: [8192]u8 = undefined;
        const wanted = @min(buffer.len, limit.toInt() orelse buffer.len);
        var vector = [_][]u8{buffer[0..wanted]};
        const count = try readVec(interface, &vector);
        try writer.writeAll(buffer[0..count]);
        return count;
    }
};

test "decode reader preserves peeker and raw decoder batches" {
    const allocator = std.testing.allocator;
    const input = try allocator.alloc(u8, 10000);
    defer allocator.free(input);
    @memset(input, 'x');
    var raw = std.Io.Reader.fixed(input);
    var reader = Reader.init(allocator, &raw, .{ .encoding = try @import("labels.zig").Encoding.forLabel("windows-1252") }, .unlimited);
    defer reader.deinit();
    var output: [32 * 1024]u8 = undefined;
    var vector = [_][]u8{&output};
    try std.testing.expectEqual(@as(usize, 3), try reader.interface.readVec(&vector));
    try std.testing.expectEqual(@as(usize, 8192), try reader.interface.readVec(&vector));
    try std.testing.expectEqual(@as(usize, 1805), try reader.interface.readVec(&vector));
    try std.testing.expectError(error.EndOfStream, reader.interface.readVec(&vector));
}

test "decode reader batches are not fixed decoded byte lengths" {
    const allocator = std.testing.allocator;
    const input = try allocator.alloc(u8, 10000);
    defer allocator.free(input);
    @memset(input, 0x80);
    var raw = std.Io.Reader.fixed(input);
    var reader = Reader.init(allocator, &raw, .{ .encoding = try @import("labels.zig").Encoding.forLabel("windows-1252") }, .unlimited);
    defer reader.deinit();
    var output: [32 * 1024]u8 = undefined;
    var vector = [_][]u8{&output};
    try std.testing.expectEqual(@as(usize, 9), try reader.interface.readVec(&vector));
    try std.testing.expectEqual(@as(usize, 3 * 8192), try reader.interface.readVec(&vector));
    try std.testing.expectEqual(@as(usize, 3 * 1805), try reader.interface.readVec(&vector));
}
