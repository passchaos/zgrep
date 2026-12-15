//! Fixed-size input fills, a reusable partial line, and bounded context slots.
const std = @import("std");
const Matcher = @import("../matcher.zig").Matcher;
const DecodeReader = @import("../encoding/reader.zig").Reader;
const State = @import("state.zig").State;
const types = @import("types.zig");
const Workspace = @import("workspace.zig").Workspace;

pub fn run(allocator: std.mem.Allocator, options: types.Options, matcher: *Matcher, reader: *std.Io.Reader, reader_options: types.ReaderOptions, sink: ?types.Sink) !types.Stats {
    return runWithWorkspace(allocator, options, matcher, reader, reader_options, null, sink);
}

pub fn runWithWorkspace(allocator: std.mem.Allocator, options: types.Options, matcher: *Matcher, reader: *std.Io.Reader, reader_options: types.ReaderOptions, workspace: ?*Workspace, sink: ?types.Sink) !types.Stats {
    if (reader_options.buffer_size == 0) return error.InvalidBufferSize;
    var state = try State.init(allocator, options, sink, true);
    defer state.deinit();
    if (state.done) return state.stats;
    var buffer = if (workspace) |storage| try storage.ensureBuffer(reader_options.buffer_size) else try allocator.alloc(u8, reader_options.buffer_size);
    defer if (workspace == null) allocator.free(buffer);
    var decoded = DecodeReader.init(allocator, reader, .{ .encoding = options.encoding, .bom_sniffing = options.bom_sniffing }, reader_options.max_bytes);
    defer decoded.deinit();
    var partial: std.ArrayList(u8) = .empty;
    defer partial.deinit(allocator);
    var converted: std.ArrayList(u8) = .empty;
    defer converted.deinit(allocator);
    var decoded_read: u64 = 0;
    var eof = false;
    while (!eof and !state.done) {
        if (options.cancellation) |token| {
            if (token.isCanceled()) {
                state.stats.stopped = true;
                state.done = true;
                break;
            }
        }
        const retained = std.math.add(usize, partial.items.len, state.bufferedContextBytes()) catch return error.OutOfMemory;
        while (retained >= buffer.len) {
            const capacity = std.math.mul(usize, buffer.len, 2) catch return error.OutOfMemory;
            buffer = if (workspace) |storage| try storage.ensureBuffer(capacity) else try allocator.realloc(buffer, capacity);
        }
        const wanted = buffer.len - retained;
        var vector = [_][]u8{buffer[0..wanted]};
        const count = decoded.interface.readVec(&vector) catch |err| switch (err) {
            error.EndOfStream => blk: {
                eof = true;
                break :blk @as(usize, 0);
            },
            else => return decoded.failure orelse err,
        };
        if (!eof and count == 0) continue;
        var bytes: []const u8 = buffer[0..count];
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
        if (reader_options.max_line_bytes == null and
            !options.invert and options.before_context == 0 and options.after_context == 0 and matcher.canSearchWhole(options.terminator))
        {
            if (std.mem.lastIndexOfScalar(u8, bytes, options.terminator)) |last| {
                const end = last + 1;
                const combined = partial.items.len != 0;
                var batch = bytes[0..end];
                if (combined) {
                    // The BOM peeker commonly leaves three partial bytes.
                    // Reuse the candidate scanner across the complete batch
                    // instead of falling back to one matcher call per line.
                    try partial.appendSlice(allocator, batch);
                    batch = partial.items;
                }
                var batch_options = options;
                batch_options.binary = .text;
                if (options.max_count) |limit| batch_options.max_count = limit - state.stats.match_groups;
                var batch_sink = BatchSink{ .state = &state };
                const local_sink: ?types.Sink = if (sink != null) .{ .context = &batch_sink, .emit = BatchSink.emit } else null;
                const stats = try @import("../searcher.zig").Searcher.init(allocator, batch_options).searchDecodedSlice(matcher, batch, local_sink);
                state.stats.matched_lines += stats.matched_lines;
                state.stats.match_groups += stats.match_groups;
                state.stats.matches += stats.matches;
                if (stats.match_groups > 0) state.last_match_end = state.offset + stats.bytes_searched;
                state.offset += stats.bytes_searched;
                state.stats.bytes_searched = state.offset;
                const consumed: usize = @intCast(stats.bytes_searched);
                from = end;
                if (options.line_number) {
                    for (batch[0..consumed]) |byte| {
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
                if (combined) partial.clearRetainingCapacity();
            }
        }
        while (!state.done) {
            const term = std.mem.indexOfScalarPos(u8, bytes, from, options.terminator) orelse break;
            const end = term + 1;
            const segment = bytes[from..end];
            try checkLineSize(reader_options, partial.items.len, segment.len);
            if (partial.items.len == 0) {
                try state.pushInBuffer(matcher, bytes, from, end, true);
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
    return state.finish();
}

const BatchSink = struct {
    state: *State,
    fn emit(context: ?*anyopaque, event: types.Event) !bool {
        const self: *BatchSink = @ptrCast(@alignCast(context.?));
        if (event.kind == .context_break) return true;
        var absolute = event;
        absolute.byte_offset += self.state.offset;
        if (absolute.line_number > 0) absolute.line_number += self.state.number - 1;
        const sink = self.state.sink.?;
        if (self.state.last_emitted != 0 and absolute.line_number > self.state.last_emitted + 1) {
            if (!try sink.emit(sink.context, .{ .kind = .context_break })) return false;
        }
        const keep_going = try sink.emit(sink.context, absolute);
        if (keep_going) self.state.last_emitted = absolute.line_number;
        return keep_going;
    }
};

fn checkLineSize(options: types.ReaderOptions, previous: usize, additional: usize) !void {
    const total = std.math.add(usize, previous, additional) catch return error.StreamTooLong;
    if (options.max_line_bytes) |limit| {
        if (total > limit) return error.LineTooLong;
    }
}
