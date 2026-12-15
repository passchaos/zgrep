//! Accepted, nonoverlapping capture matches for output printers. Capture views
//! borrow Matcher storage and must be consumed before the next `next` call.
const std = @import("std");
const matcher_mod = @import("../matcher.zig");
const Matcher = matcher_mod.Matcher;
const CaptureMatch = matcher_mod.CaptureMatch;
const Span = matcher_mod.Span;
const Event = @import("../search/types.zig").Event;

pub const Iterator = struct {
    matcher: *Matcher,
    input: []const u8,
    cursor: usize,
    end: usize,
    allow_empty_end: bool,
    /// Start of the source region when captures refer to a preceding prefix.
    source_start: usize = 0,
    previous: ?Span = null,
    done: bool = false,

    /// Single-line input may include its original terminator. Strip it only
    /// for matching; callers retain the original bytes for output. The CR in
    /// an original CRLF is stripped with its LF. Unterminated bytes, including
    /// a bare CR, stay in the haystack; physical EOF empty matches are excluded.
    pub fn init(matcher: *Matcher, input: []const u8, terminator: u8, crlf: bool, terminated: bool) Iterator {
        const end = contentEnd(input, terminator, crlf, terminated);
        return initRange(matcher, input[0..end], 0, end, end < input.len);
    }

    /// Rediscover ordinary line matches with the same preceding bytes as the
    /// searcher. Keep only the prefix through the line's content end, so its
    /// terminator and following lines cannot affect assertions. Capture spans
    /// remain relative to this prefix; localSpan converts them for line output.
    /// Events without a matching context retain independent-line semantics.
    pub fn initEvent(matcher: *Matcher, event: Event, terminator: u8, crlf: bool) Iterator {
        const terminated = event.bytes.len > 0 and event.bytes[event.bytes.len - 1] == terminator;
        const end = contentEnd(event.bytes, terminator, crlf, terminated);
        if (event.matching) |context| {
            std.debug.assert(context.start <= context.buffer.len and event.bytes.len <= context.buffer.len - context.start);
            const content_end = context.start + end;
            return initRange(matcher, context.buffer[0..content_end], context.start, content_end, end < event.bytes.len);
        }
        return init(matcher, event.bytes, terminator, crlf, terminated);
    }

    pub fn localSpan(self: *const Iterator, span: Span) Span {
        std.debug.assert(span.start >= self.source_start and span.end >= self.source_start);
        return .{ .start = span.start - self.source_start, .end = span.end - self.source_start };
    }

    /// Preserve the complete haystack for assertions and capture offsets.
    /// Match starts must be in [start,end); allow_empty_end additionally admits
    /// a zero-length match exactly at end. A consuming match can extend past
    /// end: callers rendering bounded regions must check that separately.
    pub fn initRange(matcher: *Matcher, input: []const u8, start: usize, end: usize, allow_empty_end: bool) Iterator {
        std.debug.assert(start <= end and end <= input.len);
        return .{ .matcher = matcher, .input = input, .cursor = start, .end = end, .allow_empty_end = allow_empty_end, .source_start = start };
    }

    pub fn next(self: *Iterator) !?CaptureMatch {
        while (!self.done) {
            if (self.cursor > self.end or (self.cursor == self.end and !self.allow_empty_end)) {
                self.done = true;
                return null;
            }
            const match = try self.matcher.findCaptures(self.input, self.cursor) orelse {
                self.done = true;
                return null;
            };
            const span = match.span;
            if (span.start > self.end or (span.start == self.end and (!self.allow_empty_end or span.end != span.start))) {
                self.done = true;
                return null;
            }
            if (span.end < span.start or span.end > self.input.len or span.start < self.cursor) return error.InvalidMatchRange;
            if (span.end > span.start) {
                self.cursor = span.end;
            } else if (span.end == self.input.len) {
                self.done = true;
            } else {
                // Empty matches intentionally advance one byte, including
                // within UTF-8 scalars, matching the existing searcher.
                self.cursor = span.end + 1;
            }
            const suppress = if (self.previous) |previous|
                span.start == span.end and previous.start != previous.end and previous.end == span.start
            else
                false;
            self.previous = span;
            if (!suppress) return match;
        }
        return null;
    }

    pub fn nextCaptures(self: *Iterator) !?CaptureMatch {
        return self.next();
    }
};

pub fn contentEnd(input: []const u8, terminator: u8, crlf: bool, terminated: bool) usize {
    var end = input.len;
    if (terminated and end > 0 and input[end - 1] == terminator) {
        end -= 1;
        if (crlf and end > 0 and input[end - 1] == '\r') end -= 1;
    }
    return end;
}

fn expectSpans(iterator: *Iterator, expected: []const Span) !void {
    for (expected) |span| {
        const match = (try iterator.next()) orelse return error.TestExpectedEqual;
        try std.testing.expectEqual(span, match.span);
    }
    try std.testing.expect((try iterator.next()) == null);
}

test "printer iterator advances empty matches by bytes and excludes physical EOF" {
    var matcher = try Matcher.init(std.testing.allocator, &.{""}, .{});
    defer matcher.deinit();
    var terminated = Iterator.init(&matcher, "\xc3\xa9\n", '\n', false, true);
    try expectSpans(&terminated, &.{ .{ .start = 0, .end = 0 }, .{ .start = 1, .end = 1 }, .{ .start = 2, .end = 2 } });
    var raw = Iterator.init(&matcher, "\xc3\xa9", '\n', false, false);
    try expectSpans(&raw, &.{ .{ .start = 0, .end = 0 }, .{ .start = 1, .end = 1 } });
    var empty = Iterator.init(&matcher, "", '\n', false, false);
    try expectSpans(&empty, &.{});
    var blank = Iterator.init(&matcher, "\n", '\n', false, true);
    try expectSpans(&blank, &.{.{ .start = 0, .end = 0 }});
    var crlf = Iterator.init(&matcher, "ab\r\n", '\n', true, true);
    try expectSpans(&crlf, &.{ .{ .start = 0, .end = 0 }, .{ .start = 1, .end = 1 }, .{ .start = 2, .end = 2 } });
    var nul = Iterator.init(&matcher, "ab\x00", 0, false, true);
    try expectSpans(&nul, &.{ .{ .start = 0, .end = 0 }, .{ .start = 1, .end = 1 }, .{ .start = 2, .end = 2 } });
}

test "printer iterator suppresses empty immediately after a consuming match" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"a*"}, .{});
    defer matcher.deinit();
    var iterator = Iterator.init(&matcher, "ab\n", '\n', false, true);
    try expectSpans(&iterator, &.{ .{ .start = 0, .end = 1 }, .{ .start = 2, .end = 2 } });
}

test "printer event iterator preserves preceding anchors and excludes original EOF" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"\\A|\\z"}, .{});
    defer matcher.deinit();
    const input = "foo\nbar\nbaz";
    var first = Iterator.initEvent(&matcher, .{ .kind = .match, .bytes = input[0..4], .matching = .{ .buffer = input, .start = 0 } }, '\n', false);
    try expectSpans(&first, &.{ .{ .start = 0, .end = 0 }, .{ .start = 3, .end = 3 } });
    var second = Iterator.initEvent(&matcher, .{ .kind = .match, .bytes = input[4..8], .matching = .{ .buffer = input, .start = 4 } }, '\n', false);
    const match = (try second.next()).?;
    try std.testing.expectEqual(Span{ .start = 7, .end = 7 }, match.span);
    try std.testing.expectEqual(Span{ .start = 3, .end = 3 }, second.localSpan(match.span));
    try std.testing.expectEqualStrings(input[0..7], match.input);
    try std.testing.expect((try second.next()) == null);
    var last = Iterator.initEvent(&matcher, .{ .kind = .match, .bytes = input[8..], .matching = .{ .buffer = input, .start = 8 } }, '\n', false);
    try expectSpans(&last, &.{});
    var independent = Iterator.initEvent(&matcher, .{ .kind = .match, .bytes = input[4..8] }, '\n', false);
    try expectSpans(&independent, &.{ .{ .start = 0, .end = 0 }, .{ .start = 3, .end = 3 } });
}

test "printer event iterator keeps capture offsets and preserves final bare CR" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"(bar)$"}, .{});
    defer matcher.deinit();
    const input = "foo\nbar\nfollowing\n";
    var iterator = Iterator.initEvent(&matcher, .{ .kind = .match, .bytes = input[4..8], .matching = .{ .buffer = input, .start = 4 } }, '\n', false);
    const match = (try iterator.next()).?;
    try std.testing.expectEqual(Span{ .start = 4, .end = 7 }, match.span);
    try std.testing.expectEqual(Span{ .start = 0, .end = 3 }, iterator.localSpan(match.span));
    try std.testing.expectEqualStrings("bar", match.group(1).?);
    try std.testing.expectEqualStrings(input[0..7], match.input);
    try std.testing.expect((try iterator.next()) == null);
    var empty = try Matcher.init(std.testing.allocator, &.{""}, .{});
    defer empty.deinit();
    var raw = Iterator.init(&empty, "ab\r", '\n', true, false);
    try expectSpans(&raw, &.{ .{ .start = 0, .end = 0 }, .{ .start = 1, .end = 1 }, .{ .start = 2, .end = 2 } });
    const crlf_input = "head\nab\r";
    var event = Iterator.initEvent(&empty, .{ .kind = .match, .bytes = crlf_input[5..], .matching = .{ .buffer = crlf_input, .start = 5 } }, '\n', true);
    try expectSpans(&event, &.{ .{ .start = 5, .end = 5 }, .{ .start = 6, .end = 6 }, .{ .start = 7, .end = 7 } });
    try std.testing.expectEqualStrings(crlf_input, event.input);
}

test "printer range iterator preserves full context and absolute capture offsets" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"\\b(alpha)\\b"}, .{});
    defer matcher.deinit();
    const input = "prefix alpha suffix";
    var iterator = Iterator.initRange(&matcher, input, 7, 12, false);
    const match = (try iterator.next()).?;
    try std.testing.expectEqual(Span{ .start = 7, .end = 12 }, match.span);
    try std.testing.expectEqualStrings(input, match.input);
    try std.testing.expectEqualStrings("alpha", match.group(1).?);
    try std.testing.expect((try iterator.next()) == null);
    var anchored = try Matcher.init(std.testing.allocator, &.{"\\Aalpha"}, .{});
    defer anchored.deinit();
    var prefix = Iterator.initRange(&anchored, input, 7, 12, false);
    try std.testing.expect((try prefix.next()) == null);
    var independent = Iterator.init(&anchored, "alpha\n", '\n', false, true);
    try expectSpans(&independent, &.{.{ .start = 0, .end = 5 }});
    var empty_matcher = try Matcher.init(std.testing.allocator, &.{""}, .{});
    defer empty_matcher.deinit();
    var bounded = Iterator.initRange(&empty_matcher, input, 7, 8, false);
    try expectSpans(&bounded, &.{.{ .start = 7, .end = 7 }});
    var inclusive = Iterator.initRange(&empty_matcher, input, 7, 8, true);
    try expectSpans(&inclusive, &.{ .{ .start = 7, .end = 7 }, .{ .start = 8, .end = 8 } });
}

test "printer range iterator retains a consuming match crossing its end" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"alpha suffix"}, .{});
    defer matcher.deinit();
    var iterator = Iterator.initRange(&matcher, "prefix alpha suffix", 7, 12, false);
    try expectSpans(&iterator, &.{.{ .start = 7, .end = 19 }});
}
