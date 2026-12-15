//! Line-oriented searching and context reporting, independent of file I/O.
const std = @import("std");
const matcher_mod = @import("matcher.zig");
const Matcher = matcher_mod.Matcher;
const Span = matcher_mod.Span;

const types = @import("search/types.zig");
pub const Options = types.Options;
pub const ReaderOptions = types.ReaderOptions;
pub const Event = types.Event;
pub const GroupRange = types.GroupRange;
pub const MatchContext = types.MatchContext;
pub const CancellationToken = types.CancellationToken;
pub const Sink = types.Sink;
pub const Stats = types.Stats;
const State = @import("search/state.zig").State;
pub const Workspace = @import("search/workspace.zig").Workspace;
test {
    _ = @import("search/stream_tests.zig");
    _ = @import("search/cancel_tests.zig");
    _ = @import("search/context_tests.zig");
}

test "candidate cursor counts line matches without consuming a future line" {
    var matcher = try Matcher.init(std.testing.allocator, &.{ "missing", "needle", "token" }, .{});
    defer matcher.deinit();
    const input = "needle token\nnone\nneedle\n";
    const all = try Searcher.init(std.testing.allocator, .{ .count_matches = true }).searchSlice(&matcher, input, null);
    try std.testing.expectEqual(@as(u64, 3), all.matches);
    try std.testing.expectEqual(@as(u64, 2), all.matched_lines);
    const limited = try Searcher.init(std.testing.allocator, .{ .count_matches = true, .max_count = 1 }).searchSlice(&matcher, input, null);
    try std.testing.expectEqual(@as(u64, 2), limited.matches);
    try std.testing.expectEqual(@as(u64, 13), limited.bytes_searched);
}

test "fused candidate statistics agree with line events across terminators and Unicode" {
    const Ignore = struct {
        fn emit(_: ?*anyopaque, _: Event) !bool {
            return true;
        }
    };
    const Case = struct {
        patterns: []const []const u8,
        input: []const u8,
        matches: u64,
        lines: u64,
        terminator: u8 = '\n',
        crlf: bool = false,
        insensitive: bool = false,
    };
    for ([_]Case{
        .{ .patterns = &.{"a"}, .input = "a aa\n\nnone\n aa a", .matches = 6, .lines = 2 },
        .{ .patterns = &.{ "missing", "needle", "token" }, .input = "needle token\nnone\nneedle\n", .matches = 3, .lines = 2 },
        .{ .patterns = &.{"猫|café"}, .input = "猫 café\nnothing\n猫", .matches = 3, .lines = 2 },
        .{ .patterns = &.{ "élan", "σ", "k" }, .input = "ÉLAN Σ ς σ K K k\nnone\nélan", .matches = 8, .lines = 2, .insensitive = true },
        .{ .patterns = &.{"a"}, .input = "aa\r\n\r\na\r\n", .matches = 3, .lines = 2, .crlf = true },
        .{ .patterns = &.{"a"}, .input = "aa\x00\x00a", .matches = 3, .lines = 2, .terminator = 0 },
        .{ .patterns = &.{"a"}, .input = "a\xffa|none|a", .matches = 3, .lines = 2, .terminator = '|' },
        .{ .patterns = &.{ "missing", "absent" }, .input = "aa\nnone\n", .matches = 0, .lines = 0 },
    }) |case| {
        var matcher = try Matcher.init(std.testing.allocator, case.patterns, .{ .crlf = case.crlf, .terminator = case.terminator, .case_insensitive = case.insensitive });
        defer matcher.deinit();
        const searcher = Searcher.init(std.testing.allocator, .{ .count_matches = true, .crlf = case.crlf, .terminator = case.terminator });
        const fused = try searcher.searchSlice(&matcher, case.input, null);
        const events = try searcher.searchSlice(&matcher, case.input, .{ .context = null, .emit = Ignore.emit });
        try std.testing.expectEqualDeep(events, fused);
        try std.testing.expectEqual(case.matches, fused.matches);
        try std.testing.expectEqual(case.lines, fused.matched_lines);
    }
}

const Line = struct {
    start: usize,
    end: usize,
    content_end: usize,
    number: u64,
    span: ?Span = null,
    group: ?types.GroupRange = null,
};

pub const Searcher = struct {
    allocator: std.mem.Allocator,
    options: Options,

    pub fn init(allocator: std.mem.Allocator, options: Options) Searcher {
        return .{ .allocator = allocator, .options = options };
    }

    /// Open and decode a file (or '-' for stdin), then report borrowed events.
    pub fn searchPath(self: Searcher, io: std.Io, matcher: *Matcher, path: []const u8, input_options: @import("input.zig").Options, sink: ?Sink) !Stats {
        return self.searchPathWithStorage(io, matcher, path, input_options, null, sink);
    }

    pub fn searchPathWithWorkspace(self: Searcher, io: std.Io, matcher: *Matcher, path: []const u8, input_options: @import("input.zig").Options, workspace: *Workspace, sink: ?Sink) !Stats {
        return self.searchPathWithStorage(io, matcher, path, input_options, workspace, sink);
    }

    fn searchPathWithStorage(self: Searcher, io: std.Io, matcher: *Matcher, path: []const u8, input_options: @import("input.zig").Options, workspace: ?*Workspace, sink: ?Sink) !Stats {
        if (self.canceled()) return .{ .stopped = true };
        const stdin = std.mem.eql(u8, path, "-");
        const file = if (stdin) std.Io.File.stdin() else try std.Io.Dir.cwd().openFile(io, path, .{});
        defer if (!stdin) file.close(io);
        if (!stdin and input_options.max_line_bytes == null) {
            if (try @import("input.zig").Input.mapFile(io, file, input_options)) |mapped| {
                var input = mapped;
                defer input.deinit(self.allocator);
                // Encoded mapped input is logically a reader, including UTF-8
                // BOM passthrough. This preserves per-fill binary observation.
                const bom = std.mem.startsWith(u8, input.bytes, "\xff\xfe") or std.mem.startsWith(u8, input.bytes, "\xfe\xff") or std.mem.startsWith(u8, input.bytes, "\xef\xbb\xbf");
                if (self.options.encoding == null and !(self.options.bom_sniffing and bom)) {
                    return self.searchSlice(matcher, input.bytes, sink);
                }
                var reader = std.Io.Reader.fixed(input.bytes);
                return self.searchReaderWithStorage(matcher, &reader, .{ .buffer_size = input_options.buffer_size, .max_bytes = input_options.max_bytes, .max_line_bytes = input_options.max_line_bytes }, workspace, sink);
            }
        }
        var buffer: [64 * 1024]u8 = undefined;
        var reader = file.readerStreaming(io, &buffer);
        return self.searchReaderWithStorage(matcher, &reader.interface, .{ .buffer_size = input_options.buffer_size, .max_bytes = input_options.max_bytes, .max_line_bytes = input_options.max_line_bytes }, workspace, sink) catch |err| {
            if (err == error.ReadFailed) {
                if (reader.err) |cause| if (cause == error.Canceled) return error.Canceled;
            }
            return err;
        };
    }

    /// Incremental decoding and line search. Memory grows with one long line
    /// and before-context, rather than with total input length. Multiline
    /// matching needs the complete input, subject to max_bytes.
    pub fn searchReader(self: Searcher, matcher: *Matcher, reader: *std.Io.Reader, reader_options: ReaderOptions, sink: ?Sink) !Stats {
        return self.searchReaderWithStorage(matcher, reader, reader_options, null, sink);
    }

    pub fn searchReaderWithWorkspace(self: Searcher, matcher: *Matcher, reader: *std.Io.Reader, reader_options: ReaderOptions, workspace: *Workspace, sink: ?Sink) !Stats {
        return self.searchReaderWithStorage(matcher, reader, reader_options, workspace, sink);
    }

    fn searchReaderWithStorage(self: Searcher, matcher: *Matcher, reader: *std.Io.Reader, reader_options: ReaderOptions, workspace: ?*Workspace, sink: ?Sink) !Stats {
        if (self.canceled()) return .{ .stopped = true };
        if (self.options.max_count == 0) return .{};
        if (self.options.multiline and matcher.canMatchTerminator(self.options.terminator)) {
            const bytes = @import("input.zig").readAllWithCancellation(self.allocator, reader, reader_options.max_bytes, self.options.cancellation) catch |err| {
                if (err == error.Canceled and self.canceled()) return .{ .stopped = true };
                return err;
            };
            defer self.allocator.free(bytes);
            var decoded = try @import("encoding.zig").decodeWithOptions(self.allocator, bytes, .{ .encoding = self.options.encoding, .bom_sniffing = self.options.bom_sniffing });
            defer decoded.deinit(self.allocator);
            return self.searchDecodedSlice(matcher, decoded.bytes, sink);
        }
        return @import("search/stream.zig").runWithWorkspace(self.allocator, self.options, matcher, reader, reader_options, workspace, sink);
    }

    /// Search borrowed bytes. Binary detection checks the first 64 KiB and
    /// subsequent matched/context lines on raw slices. Configured decoding or
    /// detected BOMs use the reader path before matching.
    pub fn searchSlice(self: Searcher, matcher: *Matcher, input: []const u8, sink: ?Sink) !Stats {
        const bom = std.mem.startsWith(u8, input, "\xff\xfe") or std.mem.startsWith(u8, input, "\xfe\xff") or std.mem.startsWith(u8, input, "\xef\xbb\xbf");
        if (self.options.encoding != null or (self.options.bom_sniffing and bom)) {
            var reader = std.Io.Reader.fixed(input);
            return self.searchReader(matcher, &reader, .{}, sink);
        }
        return self.searchDecodedSlice(matcher, input, sink);
    }

    /// Search bytes already decoded by the caller. This does not apply
    /// encoding/BOM configuration again. Event offsets are UTF-8 byte offsets.
    pub fn searchDecodedSlice(self: Searcher, matcher: *Matcher, input: []const u8, sink: ?Sink) !Stats {
        if (self.canceled()) return .{ .stopped = true };
        if (self.options.max_count == 0 or input.len == 0) return .{};
        if (self.options.binary == .text) return self.searchSliceCore(matcher, input, sink);
        var detector = BinarySink{ .options = self.options, .sink = sink };
        if (std.mem.indexOfScalar(u8, input[0..@min(input.len, 64 * 1024)], self.options.binary_byte)) |offset| {
            if (!try detector.notify(offset)) return .{ .binary_offset = offset, .stopped = detector.user_stopped };
        }
        var stats = try self.searchSliceCore(matcher, input, .{ .context = &detector, .emit = BinarySink.emit });
        stats.binary_offset = detector.offset;
        if (detector.quit) stats.stopped = detector.user_stopped;
        if (detector.offset) |offset| stats.bytes_searched = @min(stats.bytes_searched, offset);
        return stats;
    }

    fn searchSliceCore(self: Searcher, matcher: *Matcher, input: []const u8, sink: ?Sink) !Stats {
        if (!self.options.multiline or !matcher.canMatchTerminator(self.options.terminator)) {
            if (!self.options.invert and self.options.before_context == 0 and self.options.after_context == 0 and matcher.canSearchWhole(self.options.terminator)) return self.searchCandidates(matcher, input, sink);
            var state = try State.init(self.allocator, self.options, sink, false);
            defer state.deinit();
            var offset: usize = 0;
            while (offset < input.len and !state.done) {
                const line = self.lineAt(input, offset, state.number);
                try state.pushInBuffer(matcher, input, line.start, line.end, line.end > line.content_end and input[line.end - 1] == self.options.terminator);
                offset = line.end;
            }
            return state.finish();
        }
        return self.searchMulti(matcher, input, sink);
    }

    fn searchMulti(self: Searcher, matcher: *Matcher, input: []const u8, sink: ?Sink) !Stats {
        var stats: Stats = .{};
        const history = try self.allocator.alloc(Line, self.options.before_context);
        defer self.allocator.free(history);
        var history_count: usize = 0;
        var history_next: usize = 0;
        var after: usize = 0;
        var last_emitted: u64 = 0;
        var offset: usize = 0;
        var number: u64 = 1;
        var multi = MultiCursor{ .matcher = matcher, .input = input, .terminator = self.options.terminator, .max_count = if (self.options.invert) null else self.options.max_count, .cancellation = self.options.cancellation };
        var group = try multi.next();
        var accepted_end: usize = 0;
        while (offset < input.len) : (number += 1) {
            if (self.canceled()) {
                stats.stopped = true;
                return stats;
            }
            var line = self.lineAt(input, offset, number);
            const content = input[line.start..line.content_end];
            const limit_reached = if (self.options.max_count) |limit| (if (self.options.invert) stats.match_groups else stats.matches) >= limit else false;
            var found: ?Span = null;
            var occurrences: u64 = 0;
            while (group) |g| {
                if (g.end > line.start) break;
                group = try multi.next();
            }
            if (limit_reached and found == null and after > 0) found = try matcher.find(content, 0);
            if (group) |g| {
                if (g.start < line.end) {
                    found = .{ .start = @min(g.first.start -| line.start, content.len), .end = @min(g.first.end, line.content_end) -| line.start };
                    if (g.start == line.start) occurrences = g.matches;
                }
            }
            line.span = found;
            if (found != null and !self.options.invert) {
                if (group) |range| {
                    if (range.start < line.end and range.end > line.start) line.group = .{ .start = range.start, .end = range.end };
                }
            }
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
        }
        // Multiline's full-buffer find reports exhaustion after reaching the
        // raw-match limit, so finish still accounts for the complete input.
        stats.bytes_searched = input.len;
        return stats;
    }

    fn canceled(self: *const Searcher) bool {
        return if (self.options.cancellation) |token| token.isCanceled() else false;
    }

    fn lineAt(self: Searcher, input: []const u8, start: usize, number: u64) Line {
        const term = std.mem.indexOfScalarPos(u8, input, start, self.options.terminator);
        const end = if (term) |i| i + 1 else input.len;
        var content_end = term orelse input.len;
        if (term != null and self.options.crlf and content_end > start and input[content_end - 1] == '\r') content_end -= 1;
        return .{ .start = start, .end = end, .content_end = content_end, .number = number };
    }

    fn searchCandidates(self: Searcher, matcher: *Matcher, input: []const u8, sink: ?Sink) !Stats {
        if (sink == null and self.options.count_matches and self.options.max_count == null)
            return self.countCandidates(matcher, input);
        var stats: Stats = .{};
        var from: usize = 0;
        var number: u64 = 1;
        var last_emitted: u64 = 0;
        var literal_cursor = matcher.literalCursor(input);
        while (from < input.len) {
            if (self.canceled()) return .{ .matched_lines = stats.matched_lines, .match_groups = stats.match_groups, .matches = stats.matches, .bytes_searched = from, .stopped = true };
            const span = (if (literal_cursor) |*cursor| try cursor.next(from) else try matcher.find(input, from)) orelse break;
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
                    if (self.canceled()) return .{ .matched_lines = stats.matched_lines, .match_groups = stats.match_groups, .matches = stats.matches, .bytes_searched = cursor, .stopped = true };
                    const next = (if (literal_cursor) |*cached| try cached.next(cursor) else try matcher.find(input[0..line.content_end], cursor)) orelse break;
                    if (next.end > line.content_end) break;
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

    /// Whole-input candidates are nonempty and cannot consume a terminator.
    /// A statistics-only scan needs one boundary check between occurrences,
    /// rather than locating the complete line and searching its tail again.
    fn countCandidates(self: Searcher, matcher: *Matcher, input: []const u8) !Stats {
        var stats: Stats = .{};
        var from: usize = 0;
        var literal_cursor = matcher.literalCursor(input);
        while (from < input.len) {
            if (self.canceled()) {
                stats.bytes_searched = from;
                stats.stopped = true;
                return stats;
            }
            const span = (if (literal_cursor) |*cursor| try cursor.next(from) else try matcher.find(input, from)) orelse break;
            if (stats.matches == 0 or std.mem.indexOfScalar(u8, input[from..span.start], self.options.terminator) != null) {
                stats.matched_lines += 1;
                stats.match_groups += 1;
            }
            stats.matches += 1;
            from = span.end;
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

const BinarySink = struct {
    options: Options,
    sink: ?Sink,
    offset: ?u64 = null,
    quit: bool = false,
    user_stopped: bool = false,

    fn notify(self: *BinarySink, offset: u64) !bool {
        self.offset = offset;
        if (self.sink) |sink| {
            if (!try sink.emit(sink.context, .{ .kind = .binary, .byte_offset = offset })) {
                self.user_stopped = true;
                return false;
            }
        }
        self.quit = self.options.binary == .quit;
        return !self.quit;
    }

    fn emit(context: ?*anyopaque, event: Event) !bool {
        const self: *BinarySink = @ptrCast(@alignCast(context.?));
        if (self.offset == null and (event.kind == .match or event.kind == .context)) {
            if (std.mem.indexOfScalar(u8, event.bytes, self.options.binary_byte)) |i| {
                if (!try self.notify(event.byte_offset + i)) return false;
            }
        }
        if (self.sink) |sink| {
            const keep_going = try sink.emit(sink.context, event);
            if (!keep_going) self.user_stopped = true;
            return keep_going;
        }
        return true;
    }
};

const Group = struct { start: usize, end: usize, first: Span, matches: u64 };

/// Merge matches whose surrounding line ranges overlap or are adjacent. Keep just the next
/// unmatched span, so even dense multi-line searches use constant storage.
const MultiCursor = struct {
    matcher: *Matcher,
    input: []const u8,
    terminator: u8,
    from: usize = 0,
    pending: ?Span = null,
    previous: ?Span = null,
    max_count: ?u64 = null,
    raw_matches: u64 = 0,
    cancellation: ?*const CancellationToken = null,

    fn take(self: *MultiCursor) !?Span {
        if (self.pending) |span| {
            self.pending = null;
            return span;
        }
        while (self.from < self.input.len) {
            if (self.cancellation) |token| {
                if (token.isCanceled()) return null;
            }
            if (self.max_count) |limit| {
                if (self.raw_matches >= limit) return null;
            }
            const relative = try self.matcher.find(self.input[self.from..], 0) orelse return null;
            const span = Span{ .start = self.from + relative.start, .end = self.from + relative.end };
            self.raw_matches += 1;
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
            const line_start = if (std.mem.lastIndexOfScalar(u8, self.input[0..span.start], self.terminator)) |i| i + 1 else 0;
            if (line_start > group.end) {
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
        if (!try s.emit(s.context, .{ .kind = kind, .bytes = input[line.start..line.end], .line_number = line.number, .byte_offset = line.start, .span = span, .group = if (kind == .match) line.group else null })) return false;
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
    const searcher = Searcher.init(std.testing.allocator, .{ .crlf = true, .binary = .quit });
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
    try std.testing.expectEqual(@as(u64, 1), all.match_groups);
    try std.testing.expectEqual(@as(u64, 2), all.matches);
    const limited = try Searcher.init(std.testing.allocator, .{ .multiline = true, .max_count = 1 }).searchSlice(&matcher, input, null);
    try std.testing.expectEqual(@as(u64, 2), limited.matched_lines);
    try std.testing.expectEqual(@as(u64, 8), limited.bytes_searched);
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
