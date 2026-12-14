//! Fixed-size input fills, a reusable partial line, and bounded context slots.
const std = @import("std");
const Matcher = @import("../matcher.zig").Matcher;
const Decoder = @import("../stream_decoder.zig").Decoder;
const State = @import("state.zig").State;
const types = @import("types.zig");

pub fn run(allocator: std.mem.Allocator, options: types.Options, matcher: *Matcher, reader: *std.Io.Reader, reader_options: types.ReaderOptions, sink: ?types.Sink) !types.Stats {
    if (reader_options.buffer_size == 0) return error.InvalidBufferSize;
    var state = try State.init(allocator, options, sink, true);
    defer state.deinit();
    if (state.done) return state.stats;
    const buffer = try allocator.alloc(u8, reader_options.buffer_size);
    defer allocator.free(buffer);
    var decoder = Decoder.init(allocator);
    defer decoder.deinit();
    var partial: std.ArrayList(u8) = .empty;
    defer partial.deinit(allocator);
    var converted: std.ArrayList(u8) = .empty;
    defer converted.deinit(allocator);
    var raw_read: usize = 0;
    var decoded_read: u64 = 0;
    var eof = false;
    while (!eof and !state.done) {
        var wanted = buffer.len;
        if (reader_options.max_bytes.toInt()) |limit| {
            // Probe one byte at the limit to distinguish EOF from excess input.
            wanted = @min(wanted, (limit -| raw_read) +| 1);
        }
        var vector = [_][]u8{buffer[0..wanted]};
        const count = reader.readVec(&vector) catch |err| switch (err) {
            error.EndOfStream => blk: {
                eof = true;
                break :blk @as(usize, 0);
            },
            else => return err,
        };
        raw_read = std.math.add(usize, raw_read, count) catch return error.StreamTooLong;
        if (reader_options.max_bytes.toInt()) |limit| {
            if (raw_read > limit) return error.StreamTooLong;
        }
        if (!eof and count == 0) continue;
        var bytes = try decoder.feed(buffer[0..count], eof);
        const fill_offset = decoded_read;
        decoded_read += bytes.len;
        if (options.binary != .text) {
            if (std.mem.indexOfScalar(u8, bytes, options.binary_byte)) |i| {
                try state.binary(fill_offset + i);
                if (state.done) break;
                if (options.binary == .quit) {
                    // Like grep-searcher, discard this entire fill after its
                    // binary notification, including buffered partial lines.
                    state.done = true;
                    break;
                }
                converted.clearRetainingCapacity();
                try converted.appendSlice(allocator, bytes);
                for (converted.items) |*byte| {
                    if (byte.* == options.binary_byte) byte.* = options.terminator;
                }
                bytes = converted.items;
            }
        }
        var from: usize = 0;
        // Reuse the slice candidate scanner for complete fills when context,
        // inversion and line limits do not require visiting every line.
        if (partial.items.len == 0 and reader_options.max_line_bytes == null and
            !options.invert and options.before_context == 0 and options.after_context == 0 and matcher.canSearchWhole(options.terminator))
        {
            if (std.mem.lastIndexOfScalar(u8, bytes, options.terminator)) |last| {
                const end = last + 1;
                var batch_options = options;
                batch_options.binary = .text;
                if (options.max_count) |limit| batch_options.max_count = limit - state.stats.match_groups;
                var batch_sink = BatchSink{ .state = &state };
                const local_sink: ?types.Sink = if (sink != null) .{ .context = &batch_sink, .emit = BatchSink.emit } else null;
                const stats = try @import("../searcher.zig").Searcher.init(allocator, batch_options).searchSlice(matcher, bytes[0..end], local_sink);
                state.stats.matched_lines += stats.matched_lines;
                state.stats.match_groups += stats.match_groups;
                state.stats.matches += stats.matches;
                state.offset += stats.bytes_searched;
                state.stats.bytes_searched = state.offset;
                from = @intCast(stats.bytes_searched);
                if (options.line_number) {
                    for (bytes[0..from]) |byte| {
                        if (byte == options.terminator) state.number += 1;
                    }
                }
                if (stats.stopped) {
                    state.stats.stopped = true;
                    state.done = true;
                }
                if (options.max_count) |limit| {
                    if (state.stats.match_groups >= limit) state.done = true;
                }
            }
        }
        while (!state.done) {
            const term = std.mem.indexOfScalarPos(u8, bytes, from, options.terminator) orelse break;
            const end = term + 1;
            const segment = bytes[from..end];
            try checkLineSize(reader_options, partial.items.len, segment.len);
            if (partial.items.len == 0) {
                try state.push(matcher, segment, true);
            } else {
                try partial.appendSlice(allocator, segment);
                try state.push(matcher, partial.items, true);
                partial.clearRetainingCapacity();
            }
            from = end;
        }
        if (!state.done and from < bytes.len) {
            try checkLineSize(reader_options, partial.items.len, bytes.len - from);
            try partial.appendSlice(allocator, bytes[from..]);
        }
    }
    if (!state.done and partial.items.len != 0) try state.push(matcher, partial.items, false);
    return state.stats;
}

const BatchSink = struct {
    state: *State,
    fn emit(context: ?*anyopaque, event: types.Event) !bool {
        const self: *BatchSink = @ptrCast(@alignCast(context.?));
        var absolute = event;
        absolute.byte_offset += self.state.offset;
        if (absolute.line_number > 0) absolute.line_number += self.state.number - 1;
        return self.state.sink.?.emit(self.state.sink.?.context, absolute);
    }
};

fn checkLineSize(options: types.ReaderOptions, previous: usize, additional: usize) !void {
    const total = std.math.add(usize, previous, additional) catch return error.StreamTooLong;
    if (options.max_line_bytes) |limit| {
        if (total > limit) return error.LineTooLong;
    }
}
