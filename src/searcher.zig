//! Line-oriented searching and context reporting, independent of file I/O.
const std = @import("std");
const matcher_mod = @import("matcher.zig");
const Matcher = matcher_mod.Matcher;
const Span = matcher_mod.Span;

pub const Options = struct {
    before_context: usize = 0,
    after_context: usize = 0,
    invert: bool = false,
    crlf: bool = false,
    terminator: u8 = '\n',
    binary: enum { quit, text } = .quit,
    max_count: ?u64 = null,
    count_matches: bool = false,
    line_number: bool = true,
    multiline: bool = false,
};

pub const Event = struct {
    kind: enum { match, context, context_break },
    bytes: []const u8 = "",
    line_number: u64 = 0,
    byte_offset: u64 = 0,
    /// First match relative to bytes; absent for inverted and context lines.
    span: ?Span = null,
};

pub const Sink = struct {
    context: ?*anyopaque,
    emit: *const fn (?*anyopaque, Event) anyerror!bool,
};

pub const Stats = struct {
    matched_lines: u64 = 0,
    /// Matches on the same line, including overlapping multi-line ranges,
    /// form one group. This is ripgrep's -c and -m counting unit.
    match_groups: u64 = 0,
    matches: u64 = 0,
    bytes_searched: u64 = 0,
    binary_offset: ?u64 = null,
    stopped: bool = false,
};

const Line = struct {
    start: usize,
    end: usize,
    content_end: usize,
    number: u64,
    span: ?Span = null,
};

pub const Searcher = struct {
    allocator: std.mem.Allocator,
    options: Options,

    pub fn init(allocator: std.mem.Allocator, options: Options) Searcher {
        return .{ .allocator = allocator, .options = options };
    }

    /// Open and decode a file (or '-' for stdin), then report borrowed events.
    pub fn searchPath(self: Searcher, io: std.Io, matcher: *Matcher, path: []const u8, input_options: @import("input.zig").Options, sink: ?Sink) !Stats {
        var input = try @import("input.zig").Input.load(self.allocator, io, path, input_options);
        defer input.deinit(self.allocator);
        var decoded = try @import("encoding.zig").decode(self.allocator, input.bytes);
        defer decoded.deinit(self.allocator);
        return self.searchSlice(matcher, decoded.bytes, sink);
    }

    /// Search borrowed bytes. No per-match allocation; only before-context
    /// needs a ring of line descriptors. A false sink result stops immediately.
    pub fn searchSlice(self: Searcher, matcher: *Matcher, input: []const u8, sink: ?Sink) !Stats {
        var stats: Stats = .{};
        if (self.options.binary == .quit and self.options.terminator != 0) {
            if (std.mem.indexOfScalar(u8, input, 0)) |offset| {
                stats.binary_offset = offset;
                stats.bytes_searched = offset;
                return stats;
            }
        }
        if (self.options.max_count == 0 or input.len == 0) return stats;
        if (!self.options.multiline and !self.options.invert and
            self.options.before_context == 0 and self.options.after_context == 0 and
            matcher.canSearchWhole(self.options.terminator))
        {
            return self.searchCandidates(matcher, input, sink);
        }
        const history = try self.allocator.alloc(Line, self.options.before_context);
        defer self.allocator.free(history);
        var history_count: usize = 0;
        var history_next: usize = 0;
        var after: usize = 0;
        var last_emitted: u64 = 0;
        var offset: usize = 0;
        var number: u64 = 1;
        var multi = MultiCursor{ .matcher = matcher, .input = input, .terminator = self.options.terminator };
        var group: ?Group = if (self.options.multiline) try multi.next() else null;
        var accepted_end: usize = 0;
        while (offset < input.len) : (number += 1) {
            var line = self.lineAt(input, offset, number);
            const content = input[line.start..line.content_end];
            const limit_reached = if (self.options.max_count) |limit| stats.match_groups >= limit else false;
            var found: ?Span = null;
            var occurrences: u64 = 0;
            {
                if (self.options.multiline) {
                    while (group) |g| {
                        if (g.end > line.start) break;
                        group = try multi.next();
                    }
                    if (group) |g| {
                        if (g.start < line.end) {
                            found = .{ .start = @min(g.first.start -| line.start, content.len), .end = @min(g.first.end, line.content_end) -| line.start };
                            if (g.start == line.start) occurrences = g.matches;
                        }
                    }
                } else {
                    found = try matcher.find(content, 0);
                    if (found) |first| {
                        occurrences = 1;
                        if (self.options.count_matches) {
                            var previous = first;
                            var from = nextOffset(content, first);
                            const terminated = line.end > line.content_end and input[line.end - 1] == self.options.terminator;
                            while (from < content.len or (terminated and from == content.len)) {
                                const span = try matcher.find(content, from) orelse break;
                                // Rust iterators suppress an empty match immediately
                                // following a nonempty match at the same offset.
                                if (!(span.start == span.end and previous.end == span.start and previous.start != previous.end)) occurrences += 1;
                                previous = span;
                                from = nextOffset(content, span);
                            }
                        }
                    }
                }
            }
            line.span = found;
            const continuing = self.options.multiline and !self.options.invert and line.start < accepted_end;
            const selected = continuing or (!limit_reached and ((found != null) != self.options.invert));
            if (selected) {
                stats.matched_lines += 1;
                if (!continuing) {
                    stats.match_groups += 1;
                    if (self.options.multiline and !self.options.invert) accepted_end = group.?.end;
                }
                stats.matches += if (self.options.invert) 1 else occurrences;
                if (history_count != 0) {
                    const oldest = if (history_count == history.len) history_next else 0;
                    for (0..history_count) |i| {
                        const previous = history[(oldest + i) % history.len];
                        if (previous.number > last_emitted) {
                            if (!try emitLine(sink, input, previous, .context, previous.span, &last_emitted)) {
                                stats.stopped = true;
                                stats.bytes_searched = line.end;
                                return stats;
                            }
                        }
                    }
                }
                if (!try emitLine(sink, input, line, .match, if (self.options.invert) null else found, &last_emitted)) {
                    stats.stopped = true;
                    stats.bytes_searched = line.end;
                    return stats;
                }
                after = self.options.after_context;
            } else if (after > 0) {
                const kind: @FieldType(Event, "kind") = if (limit_reached and ((found != null) != self.options.invert)) .match else .context;
                if (!try emitLine(sink, input, line, kind, found, &last_emitted)) {
                    stats.stopped = true;
                    stats.bytes_searched = line.end;
                    return stats;
                }
                after -= 1;
            }
            if (history.len != 0) {
                history[history_next] = line;
                history_next = (history_next + 1) % history.len;
                history_count = @min(history_count + 1, history.len);
            }
            offset = line.end;
            stats.bytes_searched = offset;
            if (self.options.max_count) |limit| {
                if (stats.match_groups >= limit and after == 0 and offset >= accepted_end) return stats;
            }
        }
        return stats;
    }

    fn lineAt(self: Searcher, input: []const u8, start: usize, number: u64) Line {
        const term = std.mem.indexOfScalarPos(u8, input, start, self.options.terminator);
        const end = if (term) |i| i + 1 else input.len;
        var content_end = term orelse input.len;
        if (self.options.crlf and content_end > start and input[content_end - 1] == '\r') content_end -= 1;
        return .{ .start = start, .end = end, .content_end = content_end, .number = number };
    }

    fn searchCandidates(self: Searcher, matcher: *Matcher, input: []const u8, sink: ?Sink) !Stats {
        var stats: Stats = .{};
        var from: usize = 0;
        var number: u64 = 1;
        var last_emitted: u64 = 0;
        while (from < input.len) {
            const span = try matcher.find(input, from) orelse break;
            // Empty matches at EOF after a terminator do not create a line.
            if (span.start == input.len) break;
            const start = if (std.mem.lastIndexOfScalar(u8, input[from..span.start], self.options.terminator)) |i| from + i + 1 else from;
            if (self.options.line_number) number += countByte(input[from..start], self.options.terminator);
            const line = self.lineAt(input, start, number);
            stats.matched_lines += 1;
            stats.match_groups += 1;
            stats.matches += 1;
            if (self.options.count_matches) {
                var cursor = span.end;
                while (cursor <= line.content_end) {
                    const next = try matcher.find(input[0..line.content_end], cursor) orelse break;
                    stats.matches += 1;
                    cursor = nextOffset(input, next);
                }
            }
            if (!try emitLine(sink, input, line, .match, .{ .start = span.start - start, .end = span.end - start }, &last_emitted)) {
                stats.stopped = true;
                stats.bytes_searched = line.end;
                return stats;
            }
            from = line.end;
            if (self.options.line_number) number += 1;
            if (self.options.max_count) |limit| {
                if (stats.matched_lines >= limit) {
                    stats.bytes_searched = from;
                    return stats;
                }
            }
        }
        stats.bytes_searched = input.len;
        return stats;
    }
};

fn countByte(input: []const u8, byte: u8) u64 {
    var count: u64 = 0;
    var offset: usize = 0;
    while (std.mem.indexOfScalarPos(u8, input, offset, byte)) |i| {
        count += 1;
        offset = i + 1;
    }
    return count;
}

const Group = struct { start: usize, end: usize, first: Span, matches: u64 };

/// Merge matches whose surrounding line ranges overlap. Keep just the next
/// unmatched span, so even dense multi-line searches use constant storage.
const MultiCursor = struct {
    matcher: *Matcher,
    input: []const u8,
    terminator: u8,
    from: usize = 0,
    pending: ?Span = null,
    previous: ?Span = null,

    fn take(self: *MultiCursor) !?Span {
        if (self.pending) |span| {
            self.pending = null;
            return span;
        }
        while (self.from <= self.input.len) {
            if (self.previous != null and self.from == self.input.len and self.input.len > 0 and self.input[self.input.len - 1] != self.terminator) return null;
            const span = try self.matcher.find(self.input, self.from) orelse return null;
            self.from = nextOffset(self.input, span);
            const suppress = if (self.previous) |p| span.start == span.end and p.end == span.start and p.start != p.end else false;
            self.previous = span;
            if (!suppress) return span;
        }
        return null;
    }

    fn next(self: *MultiCursor) !?Group {
        const first = try self.take() orelse return null;
        if (first.start == self.input.len and (self.input.len == 0 or self.input[self.input.len - 1] == self.terminator)) return null;
        const start = if (std.mem.lastIndexOfScalar(u8, self.input[0..first.start], self.terminator)) |i| i + 1 else 0;
        var group = Group{ .start = start, .end = self.lineEnd(first), .first = first, .matches = 1 };
        while (try self.take()) |span| {
            if (span.start >= group.end) {
                self.pending = span;
                break;
            }
            group.end = @max(group.end, self.lineEnd(span));
            group.matches += 1;
        }
        return group;
    }

    fn lineEnd(self: MultiCursor, span: Span) usize {
        const last = if (span.end > span.start) span.end - 1 else span.end;
        return if (std.mem.indexOfScalarPos(u8, self.input, last, self.terminator)) |i| i + 1 else self.input.len;
    }
};

fn nextOffset(input: []const u8, span: Span) usize {
    if (span.end > span.start) return span.end;
    if (span.end == input.len) return input.len + 1;
    return span.end + 1;
}

fn emitLine(sink: ?Sink, input: []const u8, line: Line, kind: @FieldType(Event, "kind"), span: ?Span, last: *u64) !bool {
    if (sink) |s| {
        if (last.* != 0 and line.number > last.* + 1) {
            if (!try s.emit(s.context, .{ .kind = .context_break })) return false;
        }
        if (!try s.emit(s.context, .{ .kind = kind, .bytes = input[line.start..line.end], .line_number = line.number, .byte_offset = line.start, .span = span })) return false;
    }
    last.* = line.number;
    return true;
}

const Collector = struct {
    events: std.ArrayList(Event) = .empty,
    fn emit(ctx: ?*anyopaque, event: Event) !bool {
        const self: *Collector = @ptrCast(@alignCast(ctx.?));
        try self.events.append(std.testing.allocator, event);
        return true;
    }
};

test "search context merges ranges and separates gaps" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"hit"}, .{});
    defer matcher.deinit();
    var collector: Collector = .{};
    defer collector.events.deinit(std.testing.allocator);
    const stats = try Searcher.init(std.testing.allocator, .{ .before_context = 1, .after_context = 1 }).searchSlice(&matcher, "a\nhit\nb\nhit\nc\nd\ne\nhit\nf", .{ .context = &collector, .emit = Collector.emit });
    try std.testing.expectEqual(@as(u64, 3), stats.matched_lines);
    try std.testing.expectEqual(@as(usize, 9), collector.events.items.len);
    try std.testing.expectEqual(@as(u64, 1), collector.events.items[0].line_number);
    try std.testing.expectEqual(Event{ .kind = .context_break }, collector.events.items[5]);
}

test "search invert max count and occurrence counting" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"hit"}, .{});
    defer matcher.deinit();
    const input = "miss\nhit hit\nlast";
    const counts = try Searcher.init(std.testing.allocator, .{ .count_matches = true }).searchSlice(&matcher, input, null);
    try std.testing.expectEqual(@as(u64, 1), counts.matched_lines);
    try std.testing.expectEqual(@as(u64, 2), counts.matches);
    const inverted = try Searcher.init(std.testing.allocator, .{ .invert = true, .max_count = 1 }).searchSlice(&matcher, input, null);
    try std.testing.expectEqual(@as(u64, 1), inverted.matched_lines);
    try std.testing.expectEqual(@as(u64, 5), inverted.bytes_searched);
}

test "search CRLF null terminator binary and empty buffers" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"^hit$"}, .{});
    defer matcher.deinit();
    const searcher = Searcher.init(std.testing.allocator, .{ .crlf = true });
    try std.testing.expectEqual(@as(u64, 2), (try searcher.searchSlice(&matcher, "hit\r\nhit", null)).matched_lines);
    try std.testing.expectEqual(@as(u64, 0), (try searcher.searchSlice(&matcher, "", null)).matched_lines);
    try std.testing.expectEqual(@as(?u64, 3), (try searcher.searchSlice(&matcher, "hit\x00x", null)).binary_offset);
    try std.testing.expectEqual(@as(u64, 2), (try Searcher.init(std.testing.allocator, .{ .terminator = 0 }).searchSlice(&matcher, "hit\x00hit\x00", null)).matched_lines);
}

test "sink early stop is reflected in stats" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"hit"}, .{});
    defer matcher.deinit();
    const Stop = struct {
        fn emit(_: ?*anyopaque, _: Event) !bool {
            return false;
        }
    };
    const stats = try Searcher.init(std.testing.allocator, .{}).searchSlice(&matcher, "hit\nhit\n", .{ .context = null, .emit = Stop.emit });
    try std.testing.expect(stats.stopped);
    try std.testing.expectEqual(@as(u64, 1), stats.matched_lines);
}

test "multiline groups count once and max count preserves a complete group" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"a\\nb"}, .{ .multiline = true });
    defer matcher.deinit();
    const input = "a\nb\na\nb\n";
    const all = try Searcher.init(std.testing.allocator, .{ .multiline = true, .count_matches = true }).searchSlice(&matcher, input, null);
    try std.testing.expectEqual(@as(u64, 4), all.matched_lines);
    try std.testing.expectEqual(@as(u64, 2), all.match_groups);
    try std.testing.expectEqual(@as(u64, 2), all.matches);
    const limited = try Searcher.init(std.testing.allocator, .{ .multiline = true, .max_count = 1 }).searchSlice(&matcher, input, null);
    try std.testing.expectEqual(@as(u64, 2), limited.matched_lines);
    try std.testing.expectEqual(@as(u64, 4), limited.bytes_searched);
}

test "empty match iteration keeps terminator boundaries and suppresses repeated EOF" {
    var matcher = try Matcher.init(std.testing.allocator, &.{""}, .{});
    defer matcher.deinit();
    const searcher = Searcher.init(std.testing.allocator, .{ .count_matches = true });
    try std.testing.expectEqual(@as(u64, 6), (try searcher.searchSlice(&matcher, "aé猫", null)).matches);
    try std.testing.expectEqual(@as(u64, 7), (try searcher.searchSlice(&matcher, "aé猫\n", null)).matches);
    var anchored = try Matcher.init(std.testing.allocator, &.{"$"}, .{});
    defer anchored.deinit();
    try std.testing.expectEqual(@as(u64, 1), (try searcher.searchSlice(&anchored, "a", null)).matches);
}
