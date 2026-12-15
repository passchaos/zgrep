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
    matching: ?types.MatchContext = null,
    storage: std.ArrayList(u8) = .empty,
};

pub const State = struct {
    const CountPlan = union(enum) { none, empty, fixed, set: Matcher.SingleSetRepeat };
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
    scan_buffer: []const u8 = "",
    scan_base: u64 = 0,
    scan_ready: bool = false,
    scan_done: bool = false,
    scan_pending: ?Span = null,
    count_matcher: ?*const Matcher = null,
    count_plan: CountPlan = .none,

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
    pub fn push(self: *State, matcher: *Matcher, bytes: []const u8, terminated: bool) anyerror!void {
        if (self.done) return;
        if (self.canceled()) {
            _ = self.stop();
            return;
        }
        if (self.offset == 0) return self.pushInBuffer(matcher, bytes, 0, bytes.len, terminated);
        // Partial streaming lines have no preceding fill available. A prior
        // terminator preserves BOF and word context without retaining the file.
        var prefixed: std.ArrayList(u8) = .empty;
        defer prefixed.deinit(self.allocator);
        try prefixed.append(self.allocator, self.options.terminator);
        try prefixed.appendSlice(self.allocator, bytes);
        const copied = self.copy_history;
        self.copy_history = true;
        defer self.copy_history = copied;
        try self.pushInBuffer(matcher, prefixed.items, 1, prefixed.items.len, terminated);
    }

    pub fn pushInBuffer(self: *State, matcher: *Matcher, buffer: []const u8, start: usize, end: usize, terminated: bool) !void {
        if (self.done) return;
        if (self.canceled()) {
            _ = self.stop();
            return;
        }
        if (start == 0 and self.offset != 0) return self.push(matcher, buffer[0..end], terminated);
        const bytes = buffer[start..end];
        const raw_end = end - @as(usize, @intFromBool(terminated));
        var content_end = raw_end;
        if (terminated and self.options.crlf and content_end > start and buffer[content_end - 1] == '\r') content_end -= 1;
        const content = buffer[0..content_end];
        // Selection retains CR; printers remove CRLF before enumerating spans.
        // In particular an empty word match may exist between CR and LF even
        // when no submatch survives the printer's capped haystack.
        const mode = if (matcher.options.multiline and !self.options.multiline and matcher.canMatchTerminator(self.options.terminator))
            .slow
        else
            matcher.lineMatchMode(self.options.terminator, self.options.crlf);
        const selection_end = if (!terminated) end else if (!self.options.crlf) raw_end else if (raw_end > start and buffer[raw_end - 1] == '\r') content_end else end;
        var counted: ?u64 = null;
        if (self.sink == null and self.options.count_matches and !self.options.invert) {
            if (self.count_matcher != matcher) {
                self.count_matcher = matcher;
                self.count_plan = if (matcher.matchesEmptyEverywhere()) .empty else if (matcher.singleSetRepeat()) |repeat| .{ .set = repeat } else if (matcher.hasFixedCount()) .fixed else .none;
            }
            switch (self.count_plan) {
                .none => {},
                .empty => counted = @max(@as(u64, 1), @as(u64, @intCast(content.len - start)) + @intFromBool(terminated)),
                .set => |repeat| {
                    // Nullable greedy runs always select the line. Nonnullable
                    // runs require the same capped haystack as selection.
                    if (repeat.kind == .greedy_star or selection_end == content_end)
                        counted = countSetOccurrences(repeat, content, start, terminated, self.options.cancellation);
                },
                .fixed => if (selection_end == content_end) {
                    counted = try matcher.countFixedOccurrences(content, start, terminated, self.options.cancellation);
                },
            }
        }
        const found: ?Span = if (counted) |count|
            (if (count != 0) .{ .start = 0, .end = 0 } else null)
        else if (mode == .confirmed)
            try self.findConfirmed(matcher, buffer, start, end, terminated)
        else blk: {
            // Slow/candidate confirmation strips only the complete configured
            // terminator. In CRLF mode an isolated LF stays in the haystack.
            break :blk try matcher.find(buffer[start..selection_end], 0);
        };
        const line: Line = .{ .bytes = bytes, .number = self.number, .offset = self.offset, .span = found, .matching = .{ .buffer = buffer, .start = start } };
        self.stats.bytes_searched = self.offset + bytes.len;
        const limit_reached = if (self.options.max_count) |limit| self.stats.match_groups >= limit else false;
        const is_match = (found != null) != self.options.invert;
        if (!limit_reached and is_match) {
            self.stats.matched_lines += 1;
            self.stats.match_groups += 1;
            const first: ?Span = if (found != null and matcher.canReuseLineMatch()) .{ .start = start + found.?.start, .end = start + found.?.end } else null;
            self.stats.matches += if (self.options.invert) 1 else if (counted) |count| @max(@as(u64, 1), count) else try occurrences(matcher, content, start, first, terminated, self.options.count_matches, self.options.cancellation, self.sink == null and self.count_plan != .none);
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
                if (line.offset != 0) try slot.storage.append(self.allocator, self.options.terminator);
                try slot.storage.appendSlice(self.allocator, bytes);
                stored = slot.storage.items[@intFromBool(line.offset != 0)..];
            }
            slot.bytes = stored;
            slot.number = line.number;
            slot.offset = line.offset;
            slot.span = found;
            slot.matching = if (self.copy_history) .{ .buffer = slot.storage.items, .start = @intFromBool(line.offset != 0) } else line.matching;
            self.history_next = (self.history_next + 1) % self.history.len;
            self.history_count = @min(self.history_count + 1, self.history.len);
        }
        self.offset += bytes.len;
        self.number += 1;
        if (self.options.max_count) |limit| {
            if (self.stats.match_groups >= limit and self.after == 0) self.done = true;
        }
    }

    /// Confirmed candidates search the untrimmed suffix. Cache a future line's
    /// span so visiting intervening lines for context never rescans the suffix.
    fn findConfirmed(self: *State, matcher: *Matcher, buffer: []const u8, start: usize, end: usize, terminated: bool) !?Span {
        const base = self.offset -| @as(u64, @intCast(start));
        if (!self.scan_ready or self.scan_buffer.ptr != buffer.ptr or self.scan_buffer.len != buffer.len or self.scan_base != base) {
            self.scan_buffer = buffer;
            self.scan_base = base;
            self.scan_ready = true;
            self.scan_done = false;
            self.scan_pending = null;
        }
        if (self.scan_pending) |previous| {
            if (previous.start < start) self.scan_pending = null;
        }
        if (self.scan_pending == null and !self.scan_done) {
            const relative = try matcher.find(buffer[start..], 0);
            if (relative) |span| {
                self.scan_pending = .{ .start = start + span.start, .end = start + span.end };
            } else self.scan_done = true;
        }
        const span = self.scan_pending orelse return null;
        if (span.start < end or (!terminated and span.start == end and span.start == span.end)) {
            if (span.end > end) return null;
            return .{ .start = span.start - start, .end = span.end - start };
        }
        return null;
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
            if (!try sink.emit(sink.context, .{ .kind = kind, .bytes = line.bytes, .line_number = line.number, .byte_offset = line.offset, .span = span, .matching = line.matching })) return self.stop();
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

fn occurrences(matcher: *Matcher, input: []const u8, start: usize, cached_first: ?Span, terminated: bool, count_all: bool, cancellation: ?*const types.CancellationToken, count_only: bool) !u64 {
    if (!count_all) return 1;
    // Unconstrained empty searches visit every byte position, including the
    // content end of terminated lines. The physical EOF is suppressed for
    // an unterminated line. Preserve the selected-line minimum of one.
    if (count_only and matcher.matchesEmptyEverywhere())
        return @max(@as(u64, 1), @as(u64, @intCast(input.len - start)) + @intFromBool(terminated));
    if (count_only) {
        if (try matcher.countFixedOccurrences(input, start, terminated, cancellation)) |count|
            return @max(@as(u64, 1), count);
        if (matcher.singleSetRepeat()) |repeat|
            return @max(@as(u64, 1), countSetOccurrences(repeat, input, start, terminated, cancellation));
    }
    // Summary counting gives every selected line at least one occurrence,
    // even when prefix-aware rediscovery finds no printable submatch.
    const first = cached_first orelse (try matcher.find(input, start) orelse return 1);
    var count: u64 = 1;
    var previous = first;
    var from = if (first.end > first.start) first.end else first.end + 1;
    while (from < input.len or (terminated and from == input.len)) {
        if (cancellation) |token| {
            if (token.isCanceled()) break;
        }
        const span = try matcher.find(input, from) orelse break;
        if (!terminated and span.start == input.len and span.start == span.end) break;
        if (!(span.start == span.end and previous.end == span.start and previous.start != previous.end)) count += 1;
        previous = span;
        from = if (span.end > span.start) span.end else span.end + 1;
    }
    return count;
}

fn countSetOccurrences(repeat: anytype, input: []const u8, start: usize, terminated: bool, cancellation: ?*const types.CancellationToken) u64 {
    var count: u64 = 0;
    var at = start;
    var final_run = false;
    var next_cancel_check = if (cancellation != null) start else std.math.maxInt(usize);
    while (at < input.len) {
        if (at >= next_cancel_check) {
            if (cancellation.?.isCanceled()) break;
            next_cancel_check = at +| 4096;
        }
        const next: ?usize = if (repeat.byte_mode or repeat.set.ascii_only)
            (if (repeat.set.matches(input[at])) at + 1 else null)
        else
            repeat.set.matchAdvance(input, at);
        final_run = next != null;
        if (repeat.kind == .lazy_plus) {
            if (final_run) count += 1;
        } else {
            // A greedy nullable set run contributes one consuming span;
            // its following empty span is suppressed. Those contributions
            // cancel except when the consuming run reaches content EOF.
            if (!final_run) count += 1;
        }
        at = next orelse at + 1;
    }
    if (repeat.kind == .greedy_star and (final_run or (terminated and at == input.len))) count += 1;
    return count;
}

test "empty count shortcut preserves RG byte positions CRLF NUL and physical EOF" {
    const Searcher = @import("../searcher.zig").Searcher;
    const Noop = struct {
        fn emit(_: ?*anyopaque, _: types.Event) !bool {
            return true;
        }
    };
    for ([_][]const u8{ "", "()", "(?:(?:[xyz]+)*)*?", "a{0}" }) |pattern| {
        for ([_]struct { input: []const u8, options: types.Options, matches: u64, lines: u64 }{
            .{ .input = "aé猫\nlast", .options = .{}, .matches = 11, .lines = 2 },
            .{ .input = "\xff\xc3\xa9\x80", .options = .{}, .matches = 4, .lines = 1 },
            .{ .input = "a\r\n\r\nend\r", .options = .{ .crlf = true }, .matches = 7, .lines = 3 },
            .{ .input = "a\x00é\x00", .options = .{ .terminator = 0 }, .matches = 5, .lines = 2 },
            .{ .input = "\n", .options = .{}, .matches = 1, .lines = 1 },
            .{ .input = "", .options = .{}, .matches = 0, .lines = 0 },
        }) |case| {
            var matcher = try Matcher.init(std.testing.allocator, &.{pattern}, .{ .terminator = case.options.terminator });
            defer matcher.deinit();
            try std.testing.expect(matcher.matchesEmptyEverywhere());
            var options = case.options;
            options.count_matches = true;
            options.bom_sniffing = false;
            const searcher = Searcher.init(std.testing.allocator, options);
            const counted = try searcher.searchDecodedSlice(&matcher, case.input, null);
            const enumerated = try searcher.searchDecodedSlice(&matcher, case.input, .{ .context = null, .emit = Noop.emit });
            try std.testing.expectEqualDeep(enumerated, counted);
            try std.testing.expectEqual(case.matches, counted.matches);
            try std.testing.expectEqual(case.lines, counted.matched_lines);
        }
    }
}

test "empty count shortcut agrees across reader chunks and limits without changing callback stop" {
    const Searcher = @import("../searcher.zig").Searcher;
    const input = "aé猫\n\nlast\xff";
    var matcher = try Matcher.init(std.testing.allocator, &.{"(?:(?:[xyz]+)*)*?"}, .{});
    defer matcher.deinit();
    for ([_]types.Options{
        .{ .count_matches = true, .bom_sniffing = false },
        .{ .count_matches = true, .bom_sniffing = false, .max_count = 2, .after_context = 1 },
        .{ .count_matches = true, .bom_sniffing = false, .invert = true },
    }) |options| {
        const searcher = Searcher.init(std.testing.allocator, options);
        const expected = try searcher.searchDecodedSlice(&matcher, input, null);
        for ([_]usize{ 1, 2, 3, 17 }) |chunk| {
            var reader = std.Io.Reader.fixed(input);
            const actual = try searcher.searchReader(&matcher, &reader, .{ .buffer_size = chunk }, null);
            try std.testing.expectEqualDeep(expected, actual);
        }
    }
    const Stop = struct {
        fn emit(_: ?*anyopaque, _: types.Event) !bool {
            return false;
        }
    };
    const stopped = try Searcher.init(std.testing.allocator, .{ .count_matches = true }).searchDecodedSlice(&matcher, input, .{ .context = null, .emit = Stop.emit });
    try std.testing.expect(stopped.stopped);
    try std.testing.expectEqual(@as(u64, 1), stopped.matched_lines);
    try std.testing.expectEqual(@as(u64, 7), stopped.matches);
}

test "empty count shortcut retains constrained matching and already canceled behavior" {
    const Searcher = @import("../searcher.zig").Searcher;
    const Noop = struct {
        fn emit(_: ?*anyopaque, _: types.Event) !bool {
            return true;
        }
    };
    for ([_]struct { patterns: []const []const u8, options: @import("../matcher.zig").Options }{
        .{ .patterns = &.{"^"}, .options = .{} },
        .{ .patterns = &.{""}, .options = .{ .word = true } },
        .{ .patterns = &.{""}, .options = .{ .whole_line = true } },
        .{ .patterns = &.{ "a", "" }, .options = .{} },
    }) |case| {
        var matcher = try Matcher.init(std.testing.allocator, case.patterns, case.options);
        defer matcher.deinit();
        try std.testing.expect(!matcher.matchesEmptyEverywhere());
        const searcher = Searcher.init(std.testing.allocator, .{ .count_matches = true });
        try std.testing.expectEqualDeep(
            try searcher.searchDecodedSlice(&matcher, "aa \n", .{ .context = null, .emit = Noop.emit }),
            try searcher.searchDecodedSlice(&matcher, "aa \n", null),
        );
    }
    var matcher = try Matcher.init(std.testing.allocator, &.{""}, .{});
    defer matcher.deinit();
    var cancellation: types.CancellationToken = .init;
    cancellation.cancel();
    const canceled = try Searcher.init(std.testing.allocator, .{ .count_matches = true, .cancellation = &cancellation }).searchDecodedSlice(&matcher, "aaa", null);
    try std.testing.expect(canceled.stopped);
    try std.testing.expectEqual(@as(u64, 0), canceled.matches);
}

test "single-set counts preserve greedy suppression lazy scalars and RG invalid byte positions" {
    const Searcher = @import("../searcher.zig").Searcher;
    const Noop = struct {
        fn emit(_: ?*anyopaque, _: types.Event) !bool {
            return true;
        }
    };
    for ([_]struct { pattern: []const u8, input: []const u8, matches: u64 }{
        .{ .pattern = "[xyz]*", .input = "x ", .matches = 1 },
        .{ .pattern = "[xyz]*", .input = " x", .matches = 2 },
        .{ .pattern = "[xyz]*", .input = "xx xx\n", .matches = 2 },
        .{ .pattern = "[xyz]*", .input = "xxxx", .matches = 1 },
        .{ .pattern = "[xyz]*", .input = "\n", .matches = 1 },
        .{ .pattern = "[xyz]*", .input = "é 猫2é\n", .matches = 10 },
        .{ .pattern = "[xyz]*", .input = "\xffx\x80y", .matches = 3 },
        .{ .pattern = "[xyz]*", .input = "xx\r\n", .matches = 2 },
        .{ .pattern = "[xyz]+?", .input = "xx xx\n", .matches = 4 },
        .{ .pattern = "[xyz]+?", .input = "é 猫2é\n", .matches = 0 },
        .{ .pattern = "[xyz]+?", .input = "\xffx\x80y", .matches = 2 },
        .{ .pattern = "\\p{L}*", .input = "é 猫2é\n", .matches = 3 },
        .{ .pattern = "\\p{L}*", .input = "\xffx\x80y", .matches = 3 },
        .{ .pattern = "\\p{L}+?", .input = "é 猫2é\n", .matches = 3 },
        .{ .pattern = "\\p{L}+?", .input = "\xffx\x80y", .matches = 2 },
    }) |case| {
        var matcher = try Matcher.init(std.testing.allocator, &.{case.pattern}, .{});
        defer matcher.deinit();
        try std.testing.expect(matcher.singleSetRepeat() != null);
        const searcher = Searcher.init(std.testing.allocator, .{ .count_matches = true, .bom_sniffing = false });
        const counted = try searcher.searchDecodedSlice(&matcher, case.input, null);
        const enumerated = try searcher.searchDecodedSlice(&matcher, case.input, .{ .context = null, .emit = Noop.emit });
        try std.testing.expectEqualDeep(enumerated, counted);
        try std.testing.expectEqual(case.matches, counted.matches);
        for ([_]usize{ 1, 3, 11 }) |chunk| {
            var reader = std.Io.Reader.fixed(case.input);
            try std.testing.expectEqualDeep(counted, try searcher.searchReader(&matcher, &reader, .{ .buffer_size = chunk }, null));
        }
    }
}

test "single-set counts retain CRLF NUL limits source constraints and selected-line semantics" {
    const Searcher = @import("../searcher.zig").Searcher;
    const Noop = struct {
        fn emit(_: ?*anyopaque, _: types.Event) !bool {
            return true;
        }
    };
    for ([_][]const u8{ "[xyz]*", "[xyz]+?", "(?-u:[xyz]*)" }) |pattern| {
        for ([_]types.Options{
            .{ .count_matches = true, .crlf = true },
            .{ .count_matches = true, .terminator = 0 },
            .{ .count_matches = true, .max_count = 1, .after_context = 1 },
            .{ .count_matches = true, .invert = true },
        }) |options| {
            var matcher = try Matcher.init(std.testing.allocator, &.{pattern}, .{ .crlf = options.crlf, .terminator = options.terminator });
            defer matcher.deinit();
            const searcher = Searcher.init(std.testing.allocator, options);
            const input = "xx\r\n \n\xffxy\x00z";
            try std.testing.expectEqualDeep(
                try searcher.searchDecodedSlice(&matcher, input, .{ .context = null, .emit = Noop.emit }),
                try searcher.searchDecodedSlice(&matcher, input, null),
            );
        }
    }
    for ([_][]const u8{ "[xyz]*$", "([xyz]*)", "[xyz]{2,}", "[xyz]+" }) |pattern| {
        var matcher = try Matcher.init(std.testing.allocator, &.{pattern}, .{});
        defer matcher.deinit();
        try std.testing.expect(matcher.singleSetRepeat() == null);
    }
}

test "single-set counts preserve complete four MiB run work in slice and reader paths" {
    const Searcher = @import("../searcher.zig").Searcher;
    const allocator = std.testing.allocator;
    const size = 4 * 1024 * 1024;
    const input = try allocator.alloc(u8, size);
    defer allocator.free(input);
    for ([_]bool{ false, true }) |continuous| {
        for (input, 0..) |*byte, index| byte.* = if (continuous or index % 128 < 64) 'x' else ' ';
        for ([_]struct { pattern: []const u8, expected: u64 }{
            .{ .pattern = "(?:(?:[xyz]+)*)*", .expected = if (continuous) 1 else size / 2 },
            .{ .pattern = "(?:(?:[xyz]+?)+?)+?", .expected = if (continuous) size else size / 2 },
        }) |case| {
            var matcher = try Matcher.init(allocator, &.{case.pattern}, .{});
            defer matcher.deinit();
            try std.testing.expect(matcher.singleSetRepeat() != null);
            const searcher = Searcher.init(allocator, .{ .count_matches = true, .bom_sniffing = false });
            const slice = try searcher.searchDecodedSlice(&matcher, input, null);
            try std.testing.expectEqual(case.expected, slice.matches);
            try std.testing.expectEqual(@as(u64, 1), slice.matched_lines);
            var reader = std.Io.Reader.fixed(input);
            try std.testing.expectEqualDeep(slice, try searcher.searchReader(&matcher, &reader, .{ .buffer_size = 4096 }, null));
        }
    }
}

test "count-only selection reuses fixed and repeated-set counts without entering regex execution" {
    const Searcher = @import("../searcher.zig").Searcher;
    for ([_]struct { pattern: []const u8, input: []const u8, expected: u64 }{
        .{ .pattern = "(?:needle7)", .input = "x needle7 needle7\n", .expected = 2 },
        .{ .pattern = "[xyz]*", .input = "xxxxxxxx", .expected = 1 },
        .{ .pattern = "[xyz]+?", .input = "x y z\n", .expected = 3 },
        .{ .pattern = "[xyz]+?", .input = "abcdef\n", .expected = 0 },
        .{ .pattern = "(?:(?:[xyz]+)*)*?", .input = "xxxx\n", .expected = 5 },
    }) |case| {
        var matcher = try Matcher.init(std.testing.allocator, &.{case.pattern}, .{});
        defer matcher.deinit();
        const stats = try Searcher.init(std.testing.allocator, .{ .count_matches = true }).searchDecodedSlice(&matcher, case.input, null);
        try std.testing.expectEqual(case.expected, stats.matches);
        try std.testing.expect(matcher.entries[0].regular.regex.replace_workspace == null);
    }
}

test "count-only selection keeps the bare LF CRLF confirmation haystack" {
    const Searcher = @import("../searcher.zig").Searcher;
    const Noop = struct {
        fn emit(_: ?*anyopaque, _: types.Event) !bool {
            return true;
        }
    };
    for ([_][]const u8{ "(?-R:\\n)+?", "(?-R:\\n)*", "(?-R:\\n)" }) |pattern| {
        var matcher = try Matcher.init(std.testing.allocator, &.{pattern}, .{ .multiline = true, .crlf = true });
        defer matcher.deinit();
        const searcher = Searcher.init(std.testing.allocator, .{ .count_matches = true, .crlf = true });
        const input = "abc\n\r\n\n";
        try std.testing.expectEqualDeep(
            try searcher.searchDecodedSlice(&matcher, input, .{ .context = null, .emit = Noop.emit }),
            try searcher.searchDecodedSlice(&matcher, input, null),
        );
    }
}
