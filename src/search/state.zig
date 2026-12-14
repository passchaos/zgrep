//! One line search state shared by borrowed slices and streaming readers.
const std = @import("std");
const Matcher = @import("../matcher.zig").Matcher;
const Span = @import("../matcher.zig").Span;
const types = @import("types.zig");

const Line = struct {
    bytes: []const u8 = "",
    number: u64 = 0,
    offset: u64 = 0,
    span: ?Span = null,
    storage: std.ArrayList(u8) = .empty,
};

pub const State = struct {
    allocator: std.mem.Allocator,
    options: types.Options,
    sink: ?types.Sink,
    history: []Line,
    copy_history: bool,
    history_count: usize = 0,
    history_next: usize = 0,
    after: usize = 0,
    last_emitted: u64 = 0,
    number: u64 = 1,
    offset: u64 = 0,
    stats: types.Stats = .{},
    last_match_end: u64 = 0,
    done: bool = false,

    pub fn init(allocator: std.mem.Allocator, options: types.Options, sink: ?types.Sink, copy_history: bool) !State {
        const history = try allocator.alloc(Line, options.before_context);
        @memset(history, .{});
        const was_canceled = if (options.cancellation) |token| token.isCanceled() else false;
        return .{ .allocator = allocator, .options = options, .sink = sink, .history = history, .copy_history = copy_history, .done = options.max_count == 0 or was_canceled, .stats = .{ .stopped = was_canceled } };
    }

    pub fn deinit(self: *State) void {
        for (self.history) |*line| line.storage.deinit(self.allocator);
        self.allocator.free(self.history);
        self.* = undefined;
    }

    pub fn bufferedContextBytes(self: *const State) usize {
        var bytes: usize = 0;
        for (self.history[0..self.history_count]) |line| bytes +|= line.bytes.len;
        return bytes;
    }

    pub fn finish(self: *const State) types.Stats {
        var result = self.stats;
        if (self.options.max_count) |limit| {
            if (self.done and self.after == 0 and result.match_groups >= limit and self.last_match_end != 0) result.bytes_searched = self.last_match_end;
        }
        return result;
    }

    /// Process a complete line or the final unterminated line. Borrowed bytes
    /// remain valid through callbacks; reader histories are copied into slots.
    pub fn push(self: *State, matcher: *Matcher, bytes: []const u8, terminated: bool) !void {
        if (self.done) return;
        if (self.canceled()) {
            _ = self.stop();
            return;
        }
        var content_end = bytes.len - @as(usize, @intFromBool(terminated));
        if (self.options.crlf and content_end > 0 and bytes[content_end - 1] == '\r') content_end -= 1;
        const content = bytes[0..content_end];
        const found = try matcher.find(content, 0);
        const line: Line = .{ .bytes = bytes, .number = self.number, .offset = self.offset, .span = found };
        self.stats.bytes_searched = self.offset + bytes.len;
        const limit_reached = if (self.options.max_count) |limit| self.stats.match_groups >= limit else false;
        const is_match = (found != null) != self.options.invert;
        if (!limit_reached and is_match) {
            self.stats.matched_lines += 1;
            self.stats.match_groups += 1;
            self.stats.matches += if (self.options.invert) 1 else try occurrences(matcher, content, found.?, terminated, self.options.count_matches, self.options.cancellation);
            if (self.history_count != 0) {
                const oldest = if (self.history_count == self.history.len) self.history_next else 0;
                for (0..self.history_count) |i| {
                    const previous = self.history[(oldest + i) % self.history.len];
                    if (previous.number > self.last_emitted and !try self.emit(previous, .context, previous.span)) return;
                }
            }
            if (!try self.emit(line, .match, if (self.options.invert) null else found)) return;
            self.after = self.options.after_context;
        } else if (self.after > 0) {
            const kind: @FieldType(types.Event, "kind") = if (limit_reached and is_match) .match else .context;
            if (!try self.emit(line, kind, found)) return;
            self.after -= 1;
        }
        if (self.history.len > 0) {
            const slot = &self.history[self.history_next];
            var stored = bytes;
            if (self.copy_history) {
                slot.storage.clearRetainingCapacity();
                try slot.storage.appendSlice(self.allocator, bytes);
                stored = slot.storage.items;
            }
            slot.bytes = stored;
            slot.number = line.number;
            slot.offset = line.offset;
            slot.span = found;
            self.history_next = (self.history_next + 1) % self.history.len;
            self.history_count = @min(self.history_count + 1, self.history.len);
        }
        self.offset += bytes.len;
        self.number += 1;
        if (self.options.max_count) |limit| {
            if (self.stats.match_groups >= limit and self.after == 0) self.done = true;
        }
    }

    /// Binary events occur before any line in the fill containing the byte.
    pub fn binary(self: *State, offset: u64) !void {
        if (self.stats.binary_offset != null) return;
        self.stats.binary_offset = offset;
        if (self.sink) |sink| {
            if (!try sink.emit(sink.context, .{ .kind = .binary, .byte_offset = offset })) {
                self.done = true;
                self.stats.stopped = true;
            }
        }
    }

    fn emit(self: *State, line: Line, kind: @FieldType(types.Event, "kind"), span: ?Span) !bool {
        if (self.canceled()) return self.stop();
        if (kind == .match) self.last_match_end = line.offset + line.bytes.len;
        if (self.sink) |sink| {
            if (self.last_emitted != 0 and line.number > self.last_emitted + 1) {
                if (!try sink.emit(sink.context, .{ .kind = .context_break })) return self.stop();
            }
            if (!try sink.emit(sink.context, .{ .kind = kind, .bytes = line.bytes, .line_number = line.number, .byte_offset = line.offset, .span = span })) return self.stop();
        }
        self.last_emitted = line.number;
        return true;
    }

    fn stop(self: *State) bool {
        self.done = true;
        self.stats.stopped = true;
        return false;
    }

    fn canceled(self: *const State) bool {
        return if (self.options.cancellation) |token| token.isCanceled() else false;
    }
};

fn occurrences(matcher: *Matcher, input: []const u8, first: Span, terminated: bool, count_all: bool, cancellation: ?*const types.CancellationToken) !u64 {
    if (!count_all) return 1;
    var count: u64 = 1;
    var previous = first;
    var from = if (first.end > first.start) first.end else first.end + 1;
    while (from < input.len or (terminated and from == input.len)) {
        if (cancellation) |token| {
            if (token.isCanceled()) break;
        }
        const span = try matcher.find(input, from) orelse break;
        if (!(span.start == span.end and previous.end == span.start and previous.start != previous.end)) count += 1;
        previous = span;
        from = if (span.end > span.start) span.end else span.end + 1;
    }
    return count;
}
