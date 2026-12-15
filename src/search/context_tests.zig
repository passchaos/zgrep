//! Selection uses individual lines; enumeration preserves the source prefix.
const std = @import("std");
const Matcher = @import("../matcher.zig").Matcher;
const search = @import("../searcher.zig");

test "line matching context preserves prefix while selecting absolute anchor per line" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"\\A[a-z]"}, .{});
    defer matcher.deinit();
    const Check = struct {
        matcher: *Matcher,
        selected: usize = 0,
        enumerated: usize = 0,
        fn emit(context: ?*anyopaque, event: search.Event) !bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (event.kind != .match) return true;
            self.selected += 1;
            const matching = event.matching.?;
            try std.testing.expectEqualStrings(event.bytes, matching.buffer[matching.start..][0..event.bytes.len]);
            const end = matching.start + event.bytes.len - 1;
            if (try self.matcher.find(matching.buffer[0..end], matching.start) != null) self.enumerated += 1;
            return true;
        }
    };
    const searcher = search.Searcher.init(std.testing.allocator, .{ .count_matches = true });
    var check = Check{ .matcher = &matcher };
    const stats = try searcher.searchSlice(&matcher, "a\nb\n", .{ .context = &check, .emit = Check.emit });
    try std.testing.expectEqual(@as(usize, 2), check.selected);
    try std.testing.expectEqual(@as(usize, 1), check.enumerated);
    try std.testing.expectEqual(@as(u64, 2), stats.matched_lines);
    try std.testing.expectEqual(@as(u64, 2), stats.matches);
    // Force both independent fills and partial-line assembly.
    for ([_]usize{ 1, 2, 3, 4, 8 }) |buffer_size| {
        var reader: std.Io.Reader = .fixed("a\nb\n");
        check = .{ .matcher = &matcher };
        const streamed = try searcher.searchReader(&matcher, &reader, .{ .buffer_size = buffer_size }, .{ .context = &check, .emit = Check.emit });
        try std.testing.expectEqualDeep(stats, streamed);
        try std.testing.expectEqual(@as(usize, 2), check.selected);
        try std.testing.expectEqual(@as(usize, 1), check.enumerated);
    }
}

test "line matching context excludes subsequent physical EOF empty and retains bare CR" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"foo|$"}, .{});
    defer matcher.deinit();
    const searcher = search.Searcher.init(std.testing.allocator, .{ .count_matches = true });
    const stats = try searcher.searchSlice(&matcher, "fooX", null);
    try std.testing.expectEqual(@as(u64, 1), stats.matches);
    var empty = try Matcher.init(std.testing.allocator, &.{"(?-u:)"}, .{ .crlf = true });
    defer empty.deinit();
    const crlf = search.Searcher.init(std.testing.allocator, .{ .count_matches = true, .crlf = true });
    const raw = try crlf.searchSlice(&empty, "a\r", null);
    try std.testing.expectEqual(@as(u64, 2), raw.matches);
    const terminated = try crlf.searchSlice(&empty, "a\r\n", null);
    try std.testing.expectEqual(@as(u64, 2), terminated.matches);
}

test "line matching context copied histories retain BOF and bounded ownership" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"^hit$"}, .{});
    defer matcher.deinit();
    const Check = struct {
        count: usize = 0,
        fn emit(context: ?*anyopaque, event: search.Event) !bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (event.kind != .context) return true;
            const matching = event.matching.?;
            try std.testing.expectEqualStrings(event.bytes, matching.buffer[matching.start..][0..event.bytes.len]);
            try std.testing.expectEqual(event.byte_offset != 0, matching.start != 0);
            self.count += 1;
            return true;
        }
    };
    var reader: std.Io.Reader = .fixed("first\nsecond\nhit\n");
    var check: Check = .{};
    _ = try search.Searcher.init(std.testing.allocator, .{ .before_context = 2 }).searchReader(&matcher, &reader, .{ .buffer_size = 3 }, .{ .context = &check, .emit = Check.emit });
    try std.testing.expectEqual(@as(usize, 2), check.count);
}

test "line matching context selects CRLF word empty independently of trimmed enumeration" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"(?-u:)"}, .{ .word = true, .crlf = true });
    defer matcher.deinit();
    const searcher = search.Searcher.init(std.testing.allocator, .{ .count_matches = true, .crlf = true });
    const stats = try searcher.searchSlice(&matcher, "a\r\n", null);
    try std.testing.expectEqual(@as(u64, 1), stats.matched_lines);
    try std.testing.expectEqual(@as(u64, 1), stats.matches);
    var reader: std.Io.Reader = .fixed("a\r\n");
    const streamed = try searcher.searchReader(&matcher, &reader, .{ .buffer_size = 1 }, null);
    try std.testing.expectEqualDeep(stats, streamed);
}

test "line matching context caches future confirmed candidates across fills and partial lines" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"hit[0-9]+"}, .{});
    defer matcher.deinit();
    try std.testing.expectEqual(Matcher.LineMatchMode.confirmed, matcher.lineMatchMode('\n', false));
    const input = "none\nmore\nhit42\nnone\nextra\nhit9";
    const searcher = search.Searcher.init(std.testing.allocator, .{ .before_context = 2, .after_context = 1, .count_matches = true });
    const sliced = try searcher.searchSlice(&matcher, input, null);
    try std.testing.expectEqual(@as(u64, 2), sliced.matched_lines);
    try std.testing.expectEqual(@as(u64, 2), sliced.matches);
    try std.testing.expectEqual(@as(u64, input.len), sliced.bytes_searched);
    for ([_]usize{ 1, 2, 3, 5, 8, 16, 32, 64 }) |size| {
        var reader: std.Io.Reader = .fixed(input);
        const streamed = try searcher.searchReader(&matcher, &reader, .{ .buffer_size = size }, null);
        try std.testing.expectEqualDeep(sliced, streamed);
    }
}

test "line matching context strips complete CRLF for slow anchors and retains isolated LF" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"[a-z]\\z"}, .{ .crlf = true });
    defer matcher.deinit();
    const searcher = search.Searcher.init(std.testing.allocator, .{ .crlf = true, .count_matches = true });
    const isolated = try searcher.searchSlice(&matcher, "a\nX", null);
    try std.testing.expectEqual(@as(u64, 0), isolated.matched_lines);
    const paired = try searcher.searchSlice(&matcher, "a\r\nX", null);
    try std.testing.expectEqual(@as(u64, 1), paired.matched_lines);
    try std.testing.expectEqual(@as(u64, 1), paired.matches);
}

test "line matching context retains an unterminated EOF line selected by multiline search" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"(?:\\p{Co})*$"}, .{ .multiline = true, .crlf = true });
    defer matcher.deinit();
    const Check = struct {
        last_line: bool = false,
        fn emit(context: ?*anyopaque, event: search.Event) !bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (event.kind == .match and event.line_number == 2) {
                try std.testing.expectEqualStrings("b", event.bytes);
                try std.testing.expectEqual(@as(u64, 4), event.group.?.end);
                self.last_line = true;
            }
            return true;
        }
    };
    var check: Check = .{};
    const stats = try search.Searcher.init(std.testing.allocator, .{ .multiline = true, .crlf = true }).searchSlice(&matcher, "a\r\nb", .{ .context = &check, .emit = Check.emit });
    try std.testing.expectEqual(@as(u64, 2), stats.matched_lines);
    try std.testing.expect(check.last_line);
}
