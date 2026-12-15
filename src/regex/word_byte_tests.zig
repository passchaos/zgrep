//! Public matcher/searcher coverage for byte scopes with Rust whole words.
const std = @import("std");
const matcher_mod = @import("../matcher.zig");
const Matcher = matcher_mod.Matcher;
const Span = matcher_mod.Span;
const searcher_mod = @import("../searcher.zig");
const Searcher = searcher_mod.Searcher;
const Event = searcher_mod.Event;

fn expectMatch(pattern: []const u8, options: matcher_mod.Options, input: []const u8, from: usize, expected: ?Span) !void {
    var matcher = try Matcher.init(std.testing.allocator, &.{pattern}, options);
    defer matcher.deinit();
    try std.testing.expectEqualDeep(expected, try matcher.find(input, from));
    const captured = try matcher.findCaptures(input, from);
    try std.testing.expectEqualDeep(expected, if (captured) |value| value.span else null);
    if (captured) |value| try std.testing.expectEqualStrings(input[value.span.start..value.span.end], value.group(0).?);
}

test "byte Unicode words require decoded nonword neighbours and retain Rust word properties" {
    const Case = struct { input: []const u8, expected: ?Span };
    for ([_]Case{
        .{ .input = "\xff", .expected = .{ .start = 0, .end = 1 } },
        .{ .input = " \xff ", .expected = .{ .start = 1, .end = 2 } },
        .{ .input = "-\xff-", .expected = .{ .start = 1, .end = 2 } },
        .{ .input = "x\xff ", .expected = null },
        .{ .input = " \xffx", .expected = null },
        .{ .input = "猫\xff", .expected = null },
        .{ .input = "\xff猫", .expected = null },
        .{ .input = "\u{0345}\xff", .expected = null },
        .{ .input = "\u{200c}\xff", .expected = null },
        .{ .input = "\xff\u{200d}", .expected = null },
        .{ .input = "\u{2160}\xff", .expected = null },
        .{ .input = "©\xff²", .expected = .{ .start = 2, .end = 3 } },
        .{ .input = "\u{f00ff}\xff\u{f0001}", .expected = .{ .start = 4, .end = 5 } },
    }) |case| try expectMatch("(?-u:\\xFF)", .{ .word = true }, case.input, 0, case.expected);
}

test "byte Unicode words reject malformed neighbours and continuation spans" {
    for ([_][]const u8{ "\xfe\xff", "\xff\xfe", "\x80\xff", "\xff\x80", "\xff\xc3", "\xc3\xff", "\xff\xc0\x80", "\xed\xa0\x80\xff" }) |input| {
        try expectMatch("(?-u:\\xFF)", .{ .word = true }, input, 0, null);
    }
    try expectMatch("(?-u:\\xA9)", .{ .word = true }, "é", 0, null);
    try expectMatch("(?-u:\\xA9)", .{ .word = true }, "é", 1, null);
    try expectMatch("(?-u:\\xC2)", .{ .word = true }, "©", 0, null);
    try expectMatch("(?-u:\\xC2\\xA9)", .{ .word = true }, "©", 0, .{ .start = 0, .end = 2 });
    try expectMatch("(?-u:\\xA9)", .{ .word = true }, "©\xa9", 0, .{ .start = 2, .end = 3 });
    try expectMatch("(?-u:\\xFF)", .{ .word = true }, "é \xff ", 1, .{ .start = 3, .end = 4 });
}

test "byte Unicode words retry alternatives at one start before choosing captures" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"(?-u:(?P<short>\\xFF)|(?P<long>\\xFF\\xFE))"}, .{ .word = true });
    defer matcher.deinit();
    const captured = (try matcher.findCaptures("é \xff\xfe ", 1)).?;
    try std.testing.expectEqual(Span{ .start = 3, .end = 5 }, captured.span);
    try std.testing.expectEqual(@as(usize, 2), matcher.captureCount());
    try std.testing.expectEqual(@as(?usize, 1), matcher.groupIndex("short"));
    try std.testing.expectEqual(@as(?usize, 2), matcher.groupIndex("long"));
    try std.testing.expect(captured.group(1) == null);
    try std.testing.expect(captured.namedGroup("short") == null);
    try std.testing.expectEqualStrings("\xff\xfe", captured.group(0).?);
    try std.testing.expectEqualStrings("\xff\xfe", captured.namedGroup("long").?);

    var ascii = try Matcher.init(std.testing.allocator, &.{"(?-u:(a)|(ab))"}, .{ .word = true });
    defer ascii.deinit();
    const longer = (try ascii.findCaptures("ab", 0)).?;
    try std.testing.expect(longer.group(1) == null);
    try std.testing.expectEqualStrings("ab", longer.group(2).?);
    try expectMatch("(?-u:\\xFF{1,3}?)", .{ .word = true }, " \xff\xff\xff ", 0, .{ .start = 1, .end = 4 });
}

test "byte Unicode words retain pattern ties global capture numbers and natural markers" {
    var matcher = try Matcher.init(std.testing.allocator, &.{
        "(?-u:(?P<short>\\xFF)|(?P<long>\\xFF\\xFE))",
        "(?u:(?P<natural>[\\x{F0000}-\\x{F00FF}]))",
        "(?-u:(?P<later>\\xFF\\xFE))",
    }, .{ .word = true });
    defer matcher.deinit();
    try std.testing.expectEqual(@as(usize, 4), matcher.captureCount());
    try std.testing.expectEqual(@as(?usize, 3), matcher.groupIndex("natural"));
    try std.testing.expectEqualStrings("later", matcher.groupName(4).?);
    const input = "\u{f00ff} \xff\xfe ";
    const natural = (try matcher.findCaptures(input, 0)).?;
    try std.testing.expectEqual(@as(usize, 1), natural.pattern_index);
    try std.testing.expectEqual(Span{ .start = 0, .end = 4 }, natural.span);
    try std.testing.expectEqualStrings("\u{f00ff}", natural.group(3).?);
    try std.testing.expect(natural.group(1) == null and natural.group(2) == null and natural.group(4) == null);
    const bytes = (try matcher.findCaptures(input, 4)).?;
    try std.testing.expectEqual(@as(usize, 0), bytes.pattern_index);
    try std.testing.expectEqual(Span{ .start = 5, .end = 7 }, bytes.span);
    try std.testing.expectEqualStrings("\xff\xfe", bytes.group(2).?);
    try std.testing.expect(bytes.group(1) == null and bytes.group(3) == null and bytes.group(4) == null);
    try expectMatch("(?-u:\\xFF)(?u:([^a]))", .{ .word = true }, "\xff\u{f0001}", 0, .{ .start = 0, .end = 5 });
}

test "byte Unicode words and ASCII words keep separate adjacency semantics" {
    try expectMatch("(?-u:\\xFF)", .{ .word = true }, "猫\xff猫", 0, null);
    try expectMatch("(?-u:\\xFF)", .{ .word = true, .unicode = false }, "猫\xff猫", 0, .{ .start = 3, .end = 4 });
    try expectMatch("(?-u:a)", .{ .word = true }, "éaé", 0, null);
    try expectMatch("(?-u:a)", .{ .word = true, .unicode = false }, "éaé", 0, .{ .start = 2, .end = 3 });
    try expectMatch("(?-u:\\xA9)", .{ .word = true, .unicode = false }, "é", 0, .{ .start = 1, .end = 2 });
    try expectMatch("(?-u:\\xFF)", .{ .word = true, .unicode = false }, "\xfe\xff\xfe", 0, .{ .start = 1, .end = 2 });
    try expectMatch("(?-u:a)", .{ .word = true, .unicode = false }, "_a", 0, null);
    try expectMatch("(?-u:a)", .{ .word = true, .unicode = false }, "a9", 0, null);
}

test "byte Unicode words retain RG reverse decoding before trailing continuation bytes" {
    const Case = struct { prefix: []const u8, match: bool };
    for ([_]Case{
        .{ .prefix = "\x80", .match = false },
        .{ .prefix = " \x80", .match = true },
        .{ .prefix = "!\xbf", .match = true },
        .{ .prefix = " \x80\x80", .match = true },
        .{ .prefix = " \x80\x80\x80", .match = true },
        .{ .prefix = " \x80\x80\x80\x80", .match = false },
        .{ .prefix = "a\x80", .match = false },
        .{ .prefix = "_\x80\x80", .match = false },
        .{ .prefix = "©\x80", .match = true },
        .{ .prefix = "©\x80\x80", .match = true },
        .{ .prefix = "©\x80\x80\x80", .match = false },
        .{ .prefix = "猫\x80", .match = false },
        .{ .prefix = "\u{e000}\x80", .match = true },
        .{ .prefix = "\u{e000}\x80\x80", .match = false },
        .{ .prefix = "\u{f0000}\x80", .match = false },
        .{ .prefix = " \xff\x80", .match = false },
    }) |case| {
        const input = try std.mem.concat(std.testing.allocator, u8, &.{ case.prefix, "foo " });
        defer std.testing.allocator.free(input);
        const expected: ?Span = if (case.match) .{ .start = case.prefix.len, .end = case.prefix.len + 3 } else null;
        for ([_][]const u8{ "foo", "foo+", "(?-u:foo)", "(?-u:\\bfoo\\b)", "(?-u:(?u:foo))" }) |pattern| {
            try expectMatch(pattern, .{ .word = true }, input, 0, expected);
        }
    }
    try expectMatch("(?-u:\\xFF)", .{ .word = true }, " \x80\xff ", 0, .{ .start = 2, .end = 3 });
}

test "byte Unicode words find the RG invalid line match after earlier rejected candidates" {
    const input = "\xfffoo foo\xff \x80foo foo\x80";
    for ([_][]const u8{ "foo", "(?-u:foo)", "(?-u:\\w+)", "(?-u:\\bfoo\\b)", "\\b(?-u:foo)\\b", "(?-u:(?u:\\w+))" }) |pattern| {
        var matcher = try Matcher.init(std.testing.allocator, &.{pattern}, .{ .word = true });
        defer matcher.deinit();
        const captured = (try matcher.findCaptures(input, 0)).?;
        try std.testing.expectEqual(Span{ .start = 11, .end = 14 }, captured.span);
        try std.testing.expectEqualStrings("foo", captured.group(0).?);
        try std.testing.expect((try matcher.find(input, 14)) == null);
        const stats = try Searcher.init(std.testing.allocator, .{ .count_matches = true }).searchSlice(&matcher, input ++ "\n", null);
        try std.testing.expectEqual(@as(u64, 1), stats.matches);
        try std.testing.expectEqual(@as(u64, 1), stats.matched_lines);
    }
}

test "byte Unicode word wrappers retry ordinary Unicode empty branches before invalid input" {
    const input = "\x00\xff\r";
    for ([_][]const u8{ "(?:(?:(?:\\w|[^a-z])|a-2))?", "(?:\\x00|)", "(\\x00?)" }) |pattern| {
        try expectMatch(pattern, .{ .word = true }, input, 0, .{ .start = 0, .end = 0 });
        try expectMatch(pattern, .{ .word = true }, input, 1, .{ .start = 3, .end = 3 });
        try expectMatch(pattern, .{ .word = true }, "\n" ++ input, 1, .{ .start = 1, .end = 1 });
    }
    var matcher = try Matcher.init(std.testing.allocator, &.{"(?:(?P<value>\\w|[^a-z])|a-2)?"}, .{ .word = true });
    defer matcher.deinit();
    const captured = (try matcher.findCaptures(input, 0)).?;
    try std.testing.expectEqual(Span{ .start = 0, .end = 0 }, captured.span);
    try std.testing.expectEqualStrings("", captured.group(0).?);
    try std.testing.expect(captured.namedGroup("value") == null);
    try std.testing.expectEqual(@as(usize, 1), matcher.captureCount());
}

test "byte ASCII boundaries compare adjacent bytes and retry same start captures" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"(?-u:(?P<inside>\\Bfoo)|(?P<boundary>\\bfoo))\\b"}, .{});
    defer matcher.deinit();
    const input = "foo\x80foo\xff";
    const first = (try matcher.findCaptures(input, 0)).?;
    try std.testing.expectEqual(Span{ .start = 0, .end = 3 }, first.span);
    try std.testing.expect(first.namedGroup("inside") == null);
    try std.testing.expectEqualStrings("foo", first.namedGroup("boundary").?);
    const second = (try matcher.findCaptures(input, 3)).?;
    try std.testing.expectEqual(Span{ .start = 4, .end = 7 }, second.span);
    try std.testing.expect(second.namedGroup("inside") == null);
    try std.testing.expectEqualStrings("foo", second.namedGroup("boundary").?);
    try expectMatch("(?-u:\\bfoo\\b)", .{}, input, 3, .{ .start = 4, .end = 7 });
    try expectMatch("(?-u:\\B)", .{}, "a\x80a", 0, null);
    try expectMatch("(?-u:\\B)", .{}, "é", 1, .{ .start = 1, .end = 1 });
    const stats = try Searcher.init(std.testing.allocator, .{ .count_matches = true }).searchSlice(&matcher, input ++ "\n", null);
    try std.testing.expectEqual(@as(u64, 2), stats.matches);
    try std.testing.expectEqual(@as(u64, 1), stats.matched_lines);
}

test "byte Unicode words give API whole line priority when both flags are enabled" {
    const input = "\xff\xff\n \xff \n\xff\n";
    for ([_]bool{ true, false }) |unicode| {
        var matcher = try Matcher.init(std.testing.allocator, &.{"(?-u:(?P<bytes>\\xFF+))"}, .{ .word = true, .whole_line = true, .unicode = unicode });
        defer matcher.deinit();
        const first = (try matcher.findCaptures(input, 0)).?;
        try std.testing.expectEqual(Span{ .start = 0, .end = 2 }, first.span);
        try std.testing.expectEqualStrings("\xff\xff", first.namedGroup("bytes").?);
        const second = (try matcher.findCaptures(input, 2)).?;
        try std.testing.expectEqual(Span{ .start = 7, .end = 8 }, second.span);
        const stats = try Searcher.init(std.testing.allocator, .{ .count_matches = true }).searchSlice(&matcher, input, null);
        try std.testing.expectEqual(@as(u64, 2), stats.matches);
        try std.testing.expectEqual(@as(u64, 2), stats.matched_lines);
    }
}

test "byte Unicode words keep empty EOF spans and skip invalid interior positions" {
    try expectMatch("(?-u:a?)", .{ .word = true }, "", 0, .{ .start = 0, .end = 0 });
    try expectMatch("(?-u:a?)", .{ .word = true }, " ", 0, .{ .start = 0, .end = 0 });
    try expectMatch("(?-u:a?)", .{ .word = true }, " ", 1, .{ .start = 1, .end = 1 });
    try expectMatch("(?-u:a?)", .{ .word = true }, "é", 0, null);
    try expectMatch("(?-u:a?)", .{ .word = true }, "©", 1, .{ .start = 2, .end = 2 });
    try expectMatch("(?-u:a?)", .{ .word = true }, "\xff", 0, null);
    try expectMatch("(?-u:a?)", .{ .word = true }, "\xff ", 0, .{ .start = 2, .end = 2 });
    try expectMatch("(?-u:\\xFF?)", .{ .word = true }, "\xff", 0, .{ .start = 0, .end = 1 });
    try expectMatch("(?-u:a?)", .{ .word = true }, " ", 2, null);
    var matcher = try Matcher.init(std.testing.allocator, &.{"(?-u:a?)"}, .{ .word = true });
    defer matcher.deinit();
    const stats = try Searcher.init(std.testing.allocator, .{ .count_matches = true }).searchSlice(&matcher, " \n", null);
    try std.testing.expectEqual(@as(u64, 2), stats.matches);
    try std.testing.expectEqual(@as(u64, 1), stats.matched_lines);
}

const Collector = struct {
    allocator: std.mem.Allocator,
    events: std.ArrayList(Event) = .empty,

    fn emit(context: ?*anyopaque, event: Event) !bool {
        const self: *Collector = @ptrCast(@alignCast(context.?));
        try self.events.append(self.allocator, event);
        return true;
    }
};

test "byte Unicode words search lines with CRLF custom terminators and whole line anchors" {
    const Case = struct {
        input: []const u8,
        options: matcher_mod.Options = .{ .word = true },
        expected: [2]Span,
        offset: u64,
    };
    for ([_]Case{
        .{ .input = " \xff \n猫\xff\n \xff\xff \n", .expected = .{ .{ .start = 1, .end = 2 }, .{ .start = 1, .end = 3 } }, .offset = 9 },
        .{ .input = "\xff\r\nx\xff\r\n\xff\xff\r\n", .options = .{ .word = true, .crlf = true }, .expected = .{ .{ .start = 0, .end = 1 }, .{ .start = 0, .end = 2 } }, .offset = 7 },
        .{ .input = "\xff\x00x\xff\x00\xff\xff\x00", .options = .{ .word = true, .terminator = 0 }, .expected = .{ .{ .start = 0, .end = 1 }, .{ .start = 0, .end = 2 } }, .offset = 5 },
        .{ .input = "\xff|x\xff|\xff\xff|", .options = .{ .word = true, .terminator = '|' }, .expected = .{ .{ .start = 0, .end = 1 }, .{ .start = 0, .end = 2 } }, .offset = 5 },
        .{ .input = "\xff\xff\n \xff \n\xff\n", .options = .{ .word = true, .whole_line = true }, .expected = .{ .{ .start = 0, .end = 2 }, .{ .start = 0, .end = 1 } }, .offset = 7 },
        .{ .input = "\xff\xff\r\n \xff \r\n\xff\r\n", .options = .{ .word = true, .whole_line = true, .crlf = true }, .expected = .{ .{ .start = 0, .end = 2 }, .{ .start = 0, .end = 1 } }, .offset = 9 },
    }) |case| {
        var matcher = try Matcher.init(std.testing.allocator, &.{"(?-u:\\xFF+)"}, case.options);
        defer matcher.deinit();
        var collector: Collector = .{ .allocator = std.testing.allocator };
        defer collector.events.deinit(collector.allocator);
        const searcher = Searcher.init(std.testing.allocator, .{ .count_matches = true, .crlf = case.options.crlf, .terminator = case.options.terminator });
        const stats = try searcher.searchSlice(&matcher, case.input, .{ .context = &collector, .emit = Collector.emit });
        try std.testing.expectEqual(@as(u64, 2), stats.matches);
        try std.testing.expectEqual(@as(u64, 2), stats.matched_lines);
        try std.testing.expectEqual(@as(u64, case.input.len), stats.bytes_searched);
        // Searcher emits a context break between nonadjacent matched lines,
        // independently of the requested before/after context counts.
        try std.testing.expectEqual(@as(usize, 3), collector.events.items.len);
        try std.testing.expectEqual(Event{ .kind = .context_break }, collector.events.items[1]);
        for (case.expected, 0..) |span, index| {
            const event = collector.events.items[index * 2];
            try std.testing.expectEqual(.match, event.kind);
            try std.testing.expectEqual(@as(u64, if (index == 0) 1 else 3), event.line_number);
            try std.testing.expectEqual(@as(u64, if (index == 0) 0 else case.offset), event.byte_offset);
            try std.testing.expectEqualDeep(@as(?Span, span), event.span);
        }
        try std.testing.expectEqualDeep(stats, try searcher.searchSlice(&matcher, case.input, null));
    }
}

test "byte Unicode word metadata distinguishes neighbour assertions and multiline body consumption" {
    for ([_][]const u8{ "(?-u:a)", "(?-u:\\xFF)", "(?-u:\\xFF?)", "(?-u:\\xFF)(?u:.)" }) |pattern| {
        var matcher = try Matcher.init(std.testing.allocator, &.{pattern}, .{ .word = true, .multiline = true });
        defer matcher.deinit();
        try std.testing.expect(!matcher.canMatchTerminator('\n'));
        try std.testing.expect(!matcher.multilineWithMatcher('\n'));
        try std.testing.expect(!matcher.canSearchWhole('\n'));
    }
    var unicode_dotall = try Matcher.init(std.testing.allocator, &.{"(?-u:\\xFF)(?s:.)"}, .{ .word = true, .multiline = true });
    defer unicode_dotall.deinit();
    try std.testing.expect(unicode_dotall.multilineWithMatcher('\n'));
    var crlf = try Matcher.init(std.testing.allocator, &.{"(?-u:.)"}, .{ .word = true, .crlf = true, .multiline = true });
    defer crlf.deinit();
    try std.testing.expect(!crlf.canMatchTerminator('\r'));
    try std.testing.expect(!crlf.canMatchTerminator('\n'));
    var crossing = try Matcher.init(std.testing.allocator, &.{"(?-u:(\\xFF\\n\\xFF))"}, .{ .word = true, .multiline = true });
    defer crossing.deinit();
    try std.testing.expect(crossing.canMatchTerminator('\n'));
    const input = " \xff\n\xff \n";
    const captured = (try crossing.findCaptures(input, 0)).?;
    try std.testing.expectEqual(Span{ .start = 1, .end = 4 }, captured.span);
    try std.testing.expectEqualStrings("\xff\n\xff", captured.group(1).?);
    const stats = try Searcher.init(std.testing.allocator, .{ .multiline = true, .count_matches = true }).searchSlice(&crossing, input, null);
    try std.testing.expectEqual(@as(u64, 1), stats.matches);
    try std.testing.expectEqual(@as(u64, 2), stats.matched_lines);
    try std.testing.expectEqual(@as(u64, 1), stats.match_groups);
}

test "byte Unicode word wrappers preserve decoded byte bans and supported Rust grammar" {
    try std.testing.expectError(error.BannedByteInPattern, Matcher.init(std.testing.allocator, &.{"(?-u:\\x00)"}, .{ .word = true, .multiline = true, .banned_byte = 0 }));
    try std.testing.expectError(error.LineTerminatorInPattern, Matcher.init(std.testing.allocator, &.{"(?-u:\\x0A)"}, .{ .word = true }));
    try std.testing.expectError(error.LineTerminatorInPattern, Matcher.init(std.testing.allocator, &.{"(?-u:\\x0D)"}, .{ .word = true, .crlf = true }));
    try expectMatch("(?-u:[\\x00\\xFF])", .{ .word = true, .banned_byte = 0 }, "\xff", 0, .{ .start = 0, .end = 1 });
    try expectMatch("(?i-u:a)(?u:猫)", .{ .word = true }, "A猫", 0, .{ .start = 0, .end = 4 });
    try expectMatch("(?-u)\\xFF(?u)猫", .{ .word = true }, "\xff猫", 0, .{ .start = 0, .end = 4 });
    for ([_][]const u8{ "(?-u:(?=a)a)", "(?=a)(?-u:a)", "(?-u:(a))\\1", "(?-u:a)(a)\\1", "(?-u:\\C)", "(?-u:a)\\C" }) |pattern| {
        try std.testing.expectError(error.InvalidRegex, Matcher.init(std.testing.allocator, &.{pattern}, .{ .word = true }));
    }
}

test "byte Unicode word metadata excludes generated line assertion children in every mode" {
    for ([_][]const u8{ "(?R:^a$)", "(?-u:a)(?R:$)", "(?-mR:^a$)" }) |pattern| {
        var matcher = try Matcher.init(std.testing.allocator, &.{pattern}, .{ .banned_byte = '\r' });
        defer matcher.deinit();
        try std.testing.expectEqual(!std.mem.eql(u8, pattern, "(?-mR:^a$)"), matcher.canMatchTerminator('\r'));
        try std.testing.expect(matcher.canMatchTerminator('\n'));
        try std.testing.expectEqualDeep(@as(?Span, .{ .start = 0, .end = 1 }), try matcher.find("a", 0));
    }
    for ([_]u8{ 0, '|' }) |terminator| {
        var matcher = try Matcher.init(std.testing.allocator, &.{"(?-u:^a$)"}, .{ .terminator = terminator, .banned_byte = terminator });
        defer matcher.deinit();
        try std.testing.expect(!matcher.canMatchTerminator(terminator));
        const input = [_]u8{ 'a', terminator };
        try std.testing.expectEqualDeep(@as(?Span, .{ .start = 0, .end = 1 }), try matcher.find(&input, 0));
    }
    var multi = try Matcher.init(std.testing.allocator, &.{"(?-u:^a$)"}, .{ .multiline = true, .terminator = '|', .banned_byte = '\n' });
    defer multi.deinit();
    try std.testing.expect(multi.canMatchTerminator('\n'));
    try std.testing.expectEqualDeep(@as(?Span, .{ .start = 0, .end = 1 }), try multi.find("a\n", 0));
}

test "byte Unicode word source anchors force LF context without counting generated guards" {
    for ([_][]const u8{ "^alpha$", "\\A(?:a|b)", "a\\z", "(?-u:.$(?:-2|a))", "(?R:^a$)" }) |pattern| {
        var matcher = try Matcher.init(std.testing.allocator, &.{pattern}, .{ .word = true, .multiline = true });
        defer matcher.deinit();
        try std.testing.expect(matcher.canMatchTerminator('\n'));
        try std.testing.expect(matcher.multilineWithMatcher('\n'));
    }
    for ([_][]const u8{ "alpha", "alpha+", "\\bfoo\\b", "(?-u:foo)", "\\b(?-u:foo)\\b", "(?u:\\B)foo", "(?x:foo# ^ $ \\A \\z\n)" }) |pattern| {
        var matcher = try Matcher.init(std.testing.allocator, &.{pattern}, .{ .word = true, .multiline = true });
        defer matcher.deinit();
        try std.testing.expect(!matcher.canMatchTerminator('\n'));
    }
    var mixed = try Matcher.init(std.testing.allocator, &.{ "[a-z]+", "foo$" }, .{ .multiline = true });
    defer mixed.deinit();
    try std.testing.expect(mixed.canMatchTerminator('\n'));
}

test "byte Unicode word whole line metadata retains HIR anchor context for literals regular and empty patterns" {
    for ([_][]const []const u8{ &.{"foo"}, &.{"(foo)"}, &.{} }) |patterns| {
        for ([_]bool{ false, true }) |crlf| {
            var matcher = try Matcher.init(std.testing.allocator, patterns, .{ .whole_line = true, .multiline = true, .crlf = crlf });
            defer matcher.deinit();
            try std.testing.expect(matcher.canMatchTerminator('\n'));
            try std.testing.expect(matcher.multilineWithMatcher('\n'));
            try std.testing.expectEqual(crlf, matcher.canMatchTerminator('\r'));
            try std.testing.expect(!matcher.canReuseLineMatch());
            if (patterns.len == 0) {
                try std.testing.expect((try matcher.find("foo\nfoo\n", 0)) == null);
            } else {
                try std.testing.expectEqualDeep(@as(?Span, .{ .start = 0, .end = 3 }), try matcher.find("foo\nfoo\n", 0));
                try std.testing.expectEqualDeep(@as(?Span, .{ .start = 4, .end = 7 }), try matcher.find("foo\nfoo\n", 3));
            }
        }
    }
    var word = try Matcher.init(std.testing.allocator, &.{"(?-u:foo)"}, .{ .word = true, .multiline = true });
    defer word.deinit();
    try std.testing.expect(!word.canMatchTerminator('\n'));
}

test "byte Unicode word metadata leaves word assertions and scoped empty outside multiline strategy" {
    for ([_]bool{ false, true }) |word| {
        for ([_][]const u8{ "\\b", "\\B", "(?-u:\\b)", "(?-u:\\B)", "(?-u:)", "(?u:)", "()" }) |pattern| {
            var matcher = try Matcher.init(std.testing.allocator, &.{pattern}, .{ .word = word, .multiline = true });
            defer matcher.deinit();
            try std.testing.expect(!matcher.canMatchTerminator('\n'));
            try std.testing.expect(!matcher.canMatchTerminator('\r'));
            try std.testing.expect(!matcher.multilineWithMatcher('\n'));
        }
        for ([_][]const u8{ "^", "$", "\\A", "\\z", "(?-u:^$)" }) |pattern| {
            var matcher = try Matcher.init(std.testing.allocator, &.{pattern}, .{ .word = word, .multiline = true });
            defer matcher.deinit();
            try std.testing.expect(matcher.canMatchTerminator('\n'));
            try std.testing.expect(matcher.multilineWithMatcher('\n'));
        }
        for ([_][]const u8{ "\\s", "(?-u:\\s)" }) |pattern| {
            var matcher = try Matcher.init(std.testing.allocator, &.{pattern}, .{ .word = word, .multiline = true });
            defer matcher.deinit();
            try std.testing.expect(matcher.canMatchTerminator('\n'));
        }
    }
}

test "byte Unicode word source validation preserves fixed strings and rejects PCRE input" {
    const pattern = "(?=foo)\\C";
    try std.testing.expectError(error.InvalidRegex, Matcher.init(std.testing.allocator, &.{pattern}, .{}));
    try expectMatch(pattern, .{ .fixed_strings = true }, pattern, 0, .{ .start = 0, .end = pattern.len });
    try std.testing.expectError(error.InvalidRegex, Matcher.init(std.testing.allocator, &.{"(?J)(?<name>a)|(?<name>b)"}, .{}));
    try expectMatch("(?P<name.part>a)", .{}, "a", 0, .{ .start = 0, .end = 1 });
}

test "byte Unicode word default dot retains LF exclusion with NUL terminators" {
    for ([_][]const u8{ ".", "(.+)" }) |pattern| {
        try expectMatch(pattern, .{ .terminator = 0 }, "\n", 0, null);
        try expectMatch(pattern, .{ .terminator = 0 }, "\x00", 0, null);
        try expectMatch(pattern, .{ .terminator = 0 }, "a", 0, .{ .start = 0, .end = 1 });
    }
    try expectMatch(".", .{ .terminator = 0, .dotall = true }, "\n", 0, .{ .start = 0, .end = 1 });
    try expectMatch(".", .{ .terminator = 0, .dotall = true }, "\x00", 0, null);
    try expectMatch(".", .{ .terminator = 0, .multiline = true }, "\n", 0, null);
    try expectMatch(".", .{ .terminator = 0, .multiline = true }, "\x00", 0, .{ .start = 0, .end = 1 });
}

test "byte Unicode word line match reuse caches assertion sensitivity" {
    for ([_][]const u8{ "literal", "a+", "(a|bc)+", "[a-z]+", "(?i:foo)" }) |pattern| {
        var matcher = try Matcher.init(std.testing.allocator, &.{pattern}, .{});
        defer matcher.deinit();
        try std.testing.expect(matcher.canReuseLineMatch());
    }
    for ([_][]const u8{ "^a", "a$", "\\bfoo\\b", "(?Rm:^a$)", "(?-u:a)" }) |pattern| {
        var matcher = try Matcher.init(std.testing.allocator, &.{pattern}, .{});
        defer matcher.deinit();
        try std.testing.expect(!matcher.canReuseLineMatch());
    }
    var word = try Matcher.init(std.testing.allocator, &.{"literal"}, .{ .word = true });
    defer word.deinit();
    try std.testing.expect(!word.canReuseLineMatch());
    var whole = try Matcher.init(std.testing.allocator, &.{"a+"}, .{ .whole_line = true });
    defer whole.deinit();
    try std.testing.expect(!whole.canReuseLineMatch());
    for ([_][]const u8{ "", "literal" }) |pattern| {
        var whole_literal = try Matcher.init(std.testing.allocator, &.{pattern}, .{ .whole_line = true });
        defer whole_literal.deinit();
        try std.testing.expect(!whole_literal.canReuseLineMatch());
    }
    var mixed = try Matcher.init(std.testing.allocator, &.{ "literal", "a+", "(?R:a$)" }, .{});
    defer mixed.deinit();
    try std.testing.expect(!mixed.canReuseLineMatch());
}

test "byte Unicode word line match mode reuses mandatory literals and source absolute anchors" {
    const Case = struct {
        patterns: []const []const u8,
        options: matcher_mod.Options = .{},
        mode: Matcher.LineMatchMode,
    };
    for ([_]Case{
        .{ .patterns = &.{"(?Rm:^foo$)"}, .options = .{ .word = true }, .mode = .candidate },
        .{ .patterns = &.{"(?Rm:^foo$)"}, .mode = .confirmed },
        .{ .patterns = &.{"foo"}, .options = .{ .word = true }, .mode = .candidate },
        .{ .patterns = &.{"(?-u:foo)"}, .options = .{ .word = true }, .mode = .candidate },
        .{ .patterns = &.{"(?-u:\\xFF)"}, .options = .{ .word = true }, .mode = .confirmed },
        .{ .patterns = &.{"(?-u:foo)?"}, .options = .{ .word = true }, .mode = .confirmed },
        .{ .patterns = &.{""}, .options = .{ .word = true }, .mode = .confirmed },
        .{ .patterns = &.{ "foo", "bar" }, .options = .{ .word = true }, .mode = .candidate },
        .{ .patterns = &.{ "foo", "a" }, .options = .{ .word = true }, .mode = .confirmed },
        .{ .patterns = &.{"foo"}, .options = .{ .word = true, .unicode = false }, .mode = .confirmed },
        .{ .patterns = &.{"\\Afoo"}, .mode = .slow },
        .{ .patterns = &.{"\\Afoo"}, .options = .{ .word = true }, .mode = .slow },
        .{ .patterns = &.{"(?-m:^foo$)"}, .mode = .slow },
        .{ .patterns = &.{ "foo", "a\\z" }, .mode = .slow },
        .{ .patterns = &.{"(\\d\\z)\\b"}, .options = .{ .word = true, .terminator = 0 }, .mode = .confirmed },
        .{ .patterns = &.{"foo\\z"}, .options = .{ .word = true, .terminator = 0 }, .mode = .candidate },
    }) |case| {
        errdefer std.debug.print("lineMatchMode case: {s}\n", .{case.patterns[0]});
        var matcher = try Matcher.init(std.testing.allocator, case.patterns, case.options);
        defer matcher.deinit();
        try std.testing.expectEqual(case.mode, matcher.lineMatchMode(case.options.terminator, case.options.crlf));
        try std.testing.expectEqual(.slow, matcher.lineMatchMode(if (case.options.terminator == 0) '\n' else 0, case.options.crlf));
        try std.testing.expectEqual(.slow, matcher.lineMatchMode(case.options.terminator, !case.options.crlf));
    }
}

test "byte Unicode word line stripping filters broad sets stars and class alternatives" {
    for ([_][]const u8{ "[\\s\\S]+", "([\\x00-\\x7F]+)", "(?:\\n|a)+", "[\\na]+" }) |pattern| {
        try expectMatch(pattern, .{}, "aa\naa", 0, .{ .start = 0, .end = 2 });
        try expectMatch(pattern, .{}, "aa\naa", 2, .{ .start = 3, .end = 5 });
        try expectMatch(pattern, .{}, "\n", 0, null);
    }
    try expectMatch("[\\s\\S]*", .{}, "a\nb", 0, .{ .start = 0, .end = 1 });
    try expectMatch("(?:\\n|a)", .{}, "\na", 0, .{ .start = 1, .end = 2 });
    try expectMatch("(?s:.)", .{}, "\n", 0, null);
    try expectMatch("(?s:.)", .{ .multiline = true }, "\n", 0, .{ .start = 0, .end = 1 });
    var capture = try Matcher.init(std.testing.allocator, &.{"(?:\\n|a)(?P<tail>b?)"}, .{});
    defer capture.deinit();
    const found = (try capture.findCaptures("\nab", 0)).?;
    try std.testing.expectEqual(Span{ .start = 1, .end = 3 }, found.span);
    try std.testing.expectEqualStrings("b", found.namedGroup("tail").?);
    try std.testing.expectEqual(@as(usize, 1), capture.captureCount());
}

test "byte Unicode word line stripping keeps nullable class unions on the linear engine" {
    const Case = struct { pattern: []const u8, end: usize };
    for ([_]Case{
        .{ .pattern = "(?P<whole>(?:\\n|a)*)", .end = 2 },
        .{ .pattern = "(?P<whole>(?:\\n|a)?)", .end = 1 },
    }) |case| {
        var matcher = try Matcher.init(std.testing.allocator, &.{case.pattern}, .{});
        defer matcher.deinit();
        const first = (try matcher.findCaptures("aa\nb", 0)).?;
        try std.testing.expectEqual(Span{ .start = 0, .end = case.end }, first.span);
        try std.testing.expectEqualStrings("aa"[0..case.end], first.namedGroup("whole").?);
        const empty = (try matcher.findCaptures("aa\nb", 2)).?;
        try std.testing.expectEqual(Span{ .start = 2, .end = 2 }, empty.span);
        try std.testing.expectEqualStrings("", empty.namedGroup("whole").?);
        try std.testing.expectEqual(@as(usize, 1), matcher.captureCount());
        try std.testing.expect(!matcher.canMatchTerminator('\n'));
    }
    try expectMatch("(?:\\n|a)*", .{}, "\na", 0, .{ .start = 0, .end = 0 });
    try expectMatch("(?:\\n|a)*", .{}, "\na", 1, .{ .start = 1, .end = 2 });
    try expectMatch("(?:\\n|a)?", .{}, "\na", 0, .{ .start = 0, .end = 0 });
    try expectMatch("(?:\\n|a)?", .{}, "\na", 1, .{ .start = 1, .end = 2 });
}

test "byte Unicode word line stripping keeps raw byte scan prefix and assertion context" {
    const pattern = "(?-u:[\\x00-\\xFF]+)";
    try expectMatch(pattern, .{}, "\xff\n\x80", 0, .{ .start = 0, .end = 1 });
    try expectMatch(pattern, .{}, "\xff\n\x80", 1, .{ .start = 2, .end = 3 });
    try expectMatch(pattern, .{}, "\n\xff", 0, .{ .start = 1, .end = 2 });
    try expectMatch(pattern, .{}, "é\n", 1, .{ .start = 1, .end = 2 });
    try expectMatch(pattern, .{}, "\n", 0, null);
    try expectMatch("(?-u:\\xFF)", .{ .word = true }, "\n\xff\n", 0, .{ .start = 1, .end = 2 });
    try expectMatch("(?Rm:^foo$)", .{ .word = true }, "foo\r\n", 0, .{ .start = 0, .end = 3 });
    var matcher = try Matcher.init(std.testing.allocator, &.{pattern}, .{});
    defer matcher.deinit();
    try std.testing.expect(!matcher.canMatchTerminator('\n'));
    try std.testing.expect(matcher.canMatchTerminator('\r'));
}

test "byte Unicode word line stripping covers lone CR CRLF NUL and custom terminators" {
    for ([_][]const u8{ "[\\s\\S]+", "(?-u:[\\x00-\\xFF]+)" }) |pattern| {
        try expectMatch(pattern, .{ .crlf = true }, " \ra\r\nb\n", 0, .{ .start = 0, .end = 1 });
        try expectMatch(pattern, .{ .crlf = true }, " \ra\r\nb\n", 1, .{ .start = 2, .end = 3 });
        try expectMatch(pattern, .{ .crlf = true }, " \ra\r\nb\n", 3, .{ .start = 5, .end = 6 });
        try expectMatch(pattern, .{ .crlf = true }, "\r", 0, null);
        try expectMatch(pattern, .{ .crlf = true }, "\r\n", 0, null);
        try expectMatch(pattern, .{ .terminator = 0 }, "a\x00b\nc", 1, .{ .start = 2, .end = 5 });
        try expectMatch(pattern, .{ .terminator = '|' }, "a|b\nc", 1, .{ .start = 2, .end = 5 });
    }
    try expectMatch("(?:\\x00|a)", .{ .terminator = 0 }, "\x00a", 0, .{ .start = 1, .end = 2 });
    try expectMatch("(?:\\||a)", .{ .terminator = '|' }, "|a", 0, .{ .start = 1, .end = 2 });
    // Binary bans validate singleton atoms but do not strip broad classes.
    try expectMatch("[\\x00a]", .{ .banned_byte = 0 }, "\x00", 0, .{ .start = 0, .end = 1 });
    try expectMatch("(?-u:[\\x00-\\xFF])", .{ .banned_byte = 0 }, "\x00", 0, .{ .start = 0, .end = 1 });
}

fn strippingAllocationScenario(allocator: std.mem.Allocator) !void {
    var matcher = try Matcher.init(allocator, &.{ "(?P<set>[\\s\\S]+)", "(?:\\n|a)(?P<tail>b?)" }, .{});
    defer matcher.deinit();
    const set = (try matcher.findCaptures("\nab", 0)).?;
    try std.testing.expectEqual(Span{ .start = 1, .end = 3 }, set.span);
    try std.testing.expectEqualStrings("ab", set.namedGroup("set").?);
    try std.testing.expect(set.namedGroup("tail") == null);
    var bytes = try Matcher.init(allocator, &.{"(?-u:(?P<raw>[\\x00-\\xFF]+))"}, .{ .crlf = true });
    defer bytes.deinit();
    const raw = (try bytes.findCaptures(" \r\xff\n", 1)).?;
    try std.testing.expectEqual(Span{ .start = 2, .end = 3 }, raw.span);
    try std.testing.expectEqualStrings("\xff", raw.namedGroup("raw").?);
    try std.testing.expect(!bytes.canMatchTerminator('\r'));
    try std.testing.expect(!bytes.canMatchTerminator('\n'));
}

test "byte Unicode word line stripping releases cloned ranges and byte guards on every allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, strippingAllocationScenario, .{});
}

test "byte Unicode word optional scan rejection preserves original winners and global captures" {
    var matcher = try Matcher.init(std.testing.allocator, &.{ "(?P<set>[\\s\\S]+)", "(?:\\n|a)(?P<tail>b?)" }, .{});
    defer matcher.deinit();
    const input = "\nab";
    try std.testing.expectEqualDeep(@as(?Span, .{ .start = 1, .end = 3 }), try matcher.find(input, 0));
    const found = (try matcher.findCaptures(input, 0)).?;
    try std.testing.expectEqual(@as(usize, 0), found.pattern_index);
    try std.testing.expectEqual(@as(usize, 2), matcher.captureCount());
    try std.testing.expectEqual(@as(?usize, 1), matcher.groupIndex("set"));
    try std.testing.expectEqual(@as(?usize, 2), matcher.groupIndex("tail"));
    try std.testing.expectEqualStrings("ab", found.group(1).?);
    try std.testing.expect(found.group(2) == null);
    var reversed = try Matcher.init(std.testing.allocator, &.{ "(?:\\n|a)(?P<tail>b?)", "(?P<set>[\\s\\S]+)" }, .{});
    defer reversed.deinit();
    try std.testing.expectEqualDeep(@as(?Span, .{ .start = 1, .end = 3 }), try reversed.find(input, 0));
    const first = (try reversed.findCaptures(input, 0)).?;
    try std.testing.expectEqual(@as(usize, 0), first.pattern_index);
    try std.testing.expectEqualStrings("b", first.group(1).?);
    try std.testing.expect(first.group(2) == null);
    const later = (try reversed.findCaptures("c", 0)).?;
    try std.testing.expectEqual(@as(usize, 1), later.pattern_index);
    try std.testing.expectEqualStrings("c", later.group(2).?);
    try std.testing.expect(later.group(1) == null);
}

test "byte Unicode word ASCII start guard keeps captures nullable bytes and Unicode restoration" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"(?-u:(?P<two>\\s(?m:\\s)))"}, .{ .word = true, .terminator = 0 });
    defer matcher.deinit();
    const input = "!!! \t\t !";
    const first = (try matcher.findCaptures(input, 0)).?;
    try std.testing.expectEqual(Span{ .start = 3, .end = 5 }, first.span);
    try std.testing.expectEqualStrings(" \t", first.namedGroup("two").?);
    const second = (try matcher.findCaptures(input, 5)).?;
    try std.testing.expectEqual(Span{ .start = 5, .end = 7 }, second.span);
    try std.testing.expectEqualStrings("\t ", second.namedGroup("two").?);
    try std.testing.expectEqual(@as(usize, 1), matcher.captureCount());
    try expectMatch("(?-u:(a)?)", .{ .word = true }, "!", 0, .{ .start = 0, .end = 0 });
    try expectMatch("(?-u:(a)?)", .{ .word = true }, "", 0, .{ .start = 0, .end = 0 });
    try expectMatch("(?-u:\\xFFa)", .{ .word = true }, "\xffa", 0, .{ .start = 0, .end = 2 });
    try expectMatch("(?u:.)(?-u:a)", .{ .word = true }, "猫a", 0, .{ .start = 0, .end = 4 });
    try expectMatch("(?-u:a)(?u:.)", .{ .word = true }, "a猫", 0, .{ .start = 0, .end = 4 });
}

test "byte Unicode word ASCII start guard rejects dense raw origins within the VM budget" {
    // Frozen random/00264.dat: the first nonempty ASCII pattern must reject
    // all 378 bytes without entering the word wrapper at every raw origin.
    const input = "\x90\x05\x2f\xa6\xec\x0d\xbd\x0e\xf9\xd9\xa0\xc1\xc8\x2f\x04\x81\x12\x51\x90\x20\x24\xed\xf4\x90" ++
        "\x1a\xa9\x61\x75\xc0\x70\x53\x7c\x1c\xbf\x02\x6c\x07\xa5\xfa\x50\x03\x7c\x3e\xb9\xe3\x7b\xe2\xb6" ++
        "\x8d\x58\x18\xd8\xba\x53\xca\x86\x7e\x3b\xc7\x56\xb2\x89\x0f\x1c\x90\x2c\x45\xc3\xf4\x76\x1a\xe2" ++
        "\xfa\x49\x39\x66\xaf\x0c\xbc\xa7\xf6\x7b\xf1\x5c\x94\x5f\x5d\x92\xf4\xc1\x61\x9d\x93\x79\x67\x9e" ++
        "\xa9\xa6\x94\x94\x41\xc9\xcf\x2e\xf1\x18\x91\x7c\x88\x65\x58\x20\xbb\x65\x32\xd1\xb9\x9e\x1b\x73" ++
        "\x29\x51\xef\x4f\xdf\x76\xc0\x26\xba\x86\x7d\x7c\xe6\x30\xeb\x7b\x64\x1d\xd2\x0f\x7d\xc3\x61\x80" ++
        "\xa5\xa8\x5e\xef\xd2\x4e\x1a\x1c\xad\xb4\x5a\x05\xaa\x34\x4e\xc8\x6e\x7a\x7d\xd9\x45\xc9\xda\x96" ++
        "\xf7\x45\x76\x01\xa4\xb2\xd6\xb3\x55\xd8\x6b\x0c\x3f\xa1\xfb\x0e\x48\x49\xba\x41\x7e\xe8\xa7\xec" ++
        "\xe2\x68\xf6\x33\x2a\xc9\x52\x8e\x52\x7d\xc8\xcd\x1b\x83\xff\x25\x19\x1a\x2e\xea\x89\x84\x85\x92" ++
        "\x32\x46\x77\x33\x2a\x32\x97\xa6\x97\x71\x68\xdb\xe4\x23\xa4\x07\xd5\xb0\xad\xf8\x22\xbc\xf5\x0e" ++
        "\xfe\xbb\x0f\x39\xeb\xaa\x74\x9f\x92\x62\x9b\xf5\x24\x6a\xe1\xba\x7a\x94\x2b\x63\xef\xe4\x5d\x8e" ++
        "\x56\x95\x10\x24\xbc\x4f\x0d\x93\x3c\x9b\x49\x68\xc7\x69\xc9\x6e\x3e\x27\xf2\x4e\xdc\xae\x85\x7b" ++
        "\x69\x6b\x68\x1b\xbb\x0e\x63\x22\x73\xf1\xda\x8a\x0b\xa6\xfa\xde\x23\x17\x58\xbb\x73\x44\x68\xef" ++
        "\xd3\x67\x85\xa2\x7b\x2b\x95\x5a\x4d\x39\xce\xc2\xfb\xc3\x7a\x0f\xae\xec\x40\xa1\x50\xf7\x5f\x72" ++
        "\x3f\xbe\xd5\x89\x8f\x2e\xfc\x80\x9a\x0d\xb6\xc0\x3f\x32\xb9\x7b\xc2\x13\xc4\x88\x10\xbc\x44\x80" ++
        "\x5b\x4b\x4b\xd2\xa4\xe6\x52\xd1\xa2\x02\x89\x5b\xdb\xc8\xbe\x76\x54\x30";
    try std.testing.expectEqual(@as(usize, 378), input.len);
    const first = "(?-u:\\s(?m:\\s))";
    try expectMatch(first, .{ .word = true, .terminator = 0 }, input, 0, null);
    var combined = try Matcher.init(std.testing.allocator, &.{ first, "(?:(?i-u:[\\x00-\\xFF][\\x00-\\xFF]))*" }, .{ .word = true, .terminator = 0 });
    defer combined.deinit();
    const found = (try combined.findCaptures(input, 0)).?;
    try std.testing.expectEqual(@as(usize, 1), found.pattern_index);
    try std.testing.expectEqual(Span{ .start = 0, .end = input.len }, found.span);
    try std.testing.expectEqualStrings(input, found.group(0).?);
}

fn asciiGuardAllocationScenario(allocator: std.mem.Allocator) !void {
    var matcher = try Matcher.init(allocator, &.{"(?-u:(?P<two>\\s(?m:\\s)))"}, .{ .word = true, .terminator = 0 });
    defer matcher.deinit();
    const found = (try matcher.findCaptures("!!! \t\t !", 0)).?;
    try std.testing.expectEqual(Span{ .start = 3, .end = 5 }, found.span);
    try std.testing.expectEqualStrings(" \t", found.namedGroup("two").?);
}

test "byte Unicode word ASCII start guard releases arena sets instructions and rebuilt masks on every allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, asciiGuardAllocationScenario, .{});
}

fn allocationScenario(allocator: std.mem.Allocator) !void {
    var matcher = try Matcher.init(allocator, &.{
        "(?-u:(?P<byte.short>\\xFF)|(?P<byte.long>\\xFF\\xFE))",
        "(?u:(?P<natural>\\x{F00FF}))(?-u:a?)",
        "(?-u:(?P<punct>!))(?u:\\b)(?P<word>a)",
    }, .{ .word = true, .banned_byte = 0 });
    defer matcher.deinit();
    const input = " \xff\xfe \n\u{f00ff}\n!a\n";
    const captured = (try matcher.findCaptures(input, 0)).?;
    try std.testing.expectEqualStrings("\xff\xfe", captured.namedGroup("byte.long").?);
    try std.testing.expect(captured.namedGroup("byte.short") == null);
    const natural = (try matcher.findCaptures(input, 3)).?;
    try std.testing.expectEqualStrings("\u{f00ff}", natural.group(3).?);
    var collector: Collector = .{ .allocator = allocator };
    defer collector.events.deinit(allocator);
    const stats = try Searcher.init(allocator, .{ .count_matches = true }).searchSlice(&matcher, input, .{ .context = &collector, .emit = Collector.emit });
    try std.testing.expectEqual(@as(u64, 3), stats.matches);
    try std.testing.expectEqual(@as(u64, 3), stats.matched_lines);
    try std.testing.expectEqual(@as(usize, 3), collector.events.items.len);
    var ascii = try Matcher.init(allocator, &.{"(?-u:(?P<ascii>\\bfoo\\b))"}, .{});
    defer ascii.deinit();
    const second = (try ascii.findCaptures("foo\x80foo\xff", 3)).?;
    try std.testing.expectEqualStrings("foo", second.namedGroup("ascii").?);
    try std.testing.expectEqual(Span{ .start = 4, .end = 7 }, second.span);
}

fn rejectedAllocationScenario(allocator: std.mem.Allocator) !void {
    var matcher = Matcher.init(allocator, &.{"(?-u:(?P<byte.part>\\x00))(?u:\\B)"}, .{ .word = true, .multiline = true, .banned_byte = 0 }) catch |err| {
        if (err == error.BannedByteInPattern) return;
        return err;
    };
    defer matcher.deinit();
    return error.ExpectedBannedByte;
}

test "byte Unicode words release compilation capture VM and searcher storage on every allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationScenario, .{});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, rejectedAllocationScenario, .{});
}

test "byte Unicode repeated classes use a bounded native program budget and preserve global captures" {
    var matcher = try Matcher.init(std.testing.allocator, &.{
        "(?-u:(?u-i:(\\w)))",
        "(?:((?:\\p{L}){1,3})){1,3}",
    }, .{ .word = true, .multiline = true });
    defer matcher.deinit();
    const input = "_ foo ab -2\n";
    for ([_]struct { from: usize, span: Span, pattern: usize, group: usize, value: []const u8 }{
        .{ .from = 0, .span = .{ .start = 0, .end = 1 }, .pattern = 0, .group = 1, .value = "_" },
        .{ .from = 1, .span = .{ .start = 2, .end = 5 }, .pattern = 1, .group = 2, .value = "foo" },
        .{ .from = 5, .span = .{ .start = 6, .end = 8 }, .pattern = 1, .group = 2, .value = "ab" },
        .{ .from = 8, .span = .{ .start = 10, .end = 11 }, .pattern = 0, .group = 1, .value = "2" },
    }) |case| {
        const found = (try matcher.findCaptures(input, case.from)).?;
        try std.testing.expectEqual(case.span, found.span);
        try std.testing.expectEqual(case.pattern, found.pattern_index);
        try std.testing.expectEqualStrings(case.value, found.group(case.group).?);
        try std.testing.expect(found.group(if (case.group == 1) 2 else 1) == null);
    }
    try std.testing.expect((try matcher.find(input, input.len)) == null);
}

test "byte Unicode whole line compiles repeated complements before rejecting an impossible text anchor" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"(?:\\W){1,3}\\z(?u-i:(\\w))"}, .{ .whole_line = true });
    defer matcher.deinit();
    try std.testing.expect((try matcher.find("\xff\xee\x80\x80foo foo\xee\x80\x80\x80\nfoo\xff", 0)) == null);
    try std.testing.expect((try matcher.findCaptures(" !a", 0)) == null);
}

test "byte Unicode fixed IR scan preserves global captures and multi-pattern cursor rollback" {
    var matcher = try Matcher.init(std.testing.allocator, &.{
        "(?P<missing>absent)", "(?P<head>needle)(?P<digit>7)",
        "(?u:(?P<cat>猫))",
    }, .{});
    defer matcher.deinit();
    const input = "!!needle7 猫";
    try std.testing.expectEqualDeep(@as(?Span, .{ .start = 2, .end = 9 }), try matcher.find(input, 0));
    const first = (try matcher.findCaptures(input, 0)).?;
    try std.testing.expectEqual(@as(usize, 1), first.pattern_index);
    try std.testing.expectEqualStrings("needle", first.group(2).?);
    try std.testing.expectEqualStrings("7", first.group(3).?);
    try std.testing.expect(first.group(1) == null and first.group(4) == null);
    const later = (try matcher.findCaptures(input, 9)).?;
    try std.testing.expectEqual(@as(usize, 2), later.pattern_index);
    try std.testing.expectEqualStrings("猫", later.group(4).?);
    try std.testing.expect(later.group(1) == null and later.group(2) == null and later.group(3) == null);
    try std.testing.expectEqual(@as(usize, 4), matcher.captureCount());
    var cursor = matcher.literalCursor(input).?;
    try std.testing.expectEqualDeep(@as(?Span, .{ .start = 2, .end = 9 }), try cursor.next(0));
    try std.testing.expectEqualDeep(@as(?Span, .{ .start = 10, .end = 13 }), try cursor.next(9));
    try std.testing.expectEqualDeep(@as(?Span, .{ .start = 2, .end = 9 }), try cursor.next(0));
    try std.testing.expect(!matcher.canMatchTerminator('\n'));
}

test "byte Unicode fixed IR scan retains byte-prefix continuation spans and winner order" {
    var matcher = try Matcher.init(std.testing.allocator, &.{
        "(?-u:(?P<lead>\\xC3))", "(?-u:(?P<tail>\\xA9))",
        "(?u:(?P<whole>é))",
    }, .{});
    defer matcher.deinit();
    const input = "é é";
    const lead = (try matcher.findCaptures(input, 0)).?;
    try std.testing.expectEqual(Span{ .start = 0, .end = 1 }, lead.span);
    try std.testing.expectEqual(@as(usize, 0), lead.pattern_index);
    try std.testing.expectEqualStrings("\xc3", lead.group(1).?);
    try std.testing.expect(lead.group(2) == null and lead.group(3) == null);
    const tail = (try matcher.findCaptures(input, 1)).?;
    try std.testing.expectEqual(Span{ .start = 1, .end = 2 }, tail.span);
    try std.testing.expectEqual(@as(usize, 1), tail.pattern_index);
    try std.testing.expectEqualStrings("\xa9", tail.group(2).?);
    try std.testing.expect(tail.group(1) == null and tail.group(3) == null);
    var cursor = matcher.literalCursor(input).?;
    for ([_]struct { from: usize, expected: Span }{
        .{ .from = 0, .expected = .{ .start = 0, .end = 1 } },
        .{ .from = 1, .expected = .{ .start = 1, .end = 2 } },
        .{ .from = 2, .expected = .{ .start = 3, .end = 4 } },
        .{ .from = 0, .expected = .{ .start = 0, .end = 1 } },
    }) |case| {
        try std.testing.expectEqualDeep(@as(?Span, case.expected), try cursor.next(case.from));
        try std.testing.expectEqualDeep(@as(?Span, case.expected), try matcher.find(input, case.from));
    }
    var word = try Matcher.init(std.testing.allocator, &.{ "(?-u:(?P<short>\\xC3))", "(?u:(?P<long>é))" }, .{ .word = true });
    defer word.deinit();
    const whole = (try word.findCaptures("é", 0)).?;
    try std.testing.expectEqual(@as(usize, 1), whole.pattern_index);
    try std.testing.expectEqualStrings("é", whole.group(2).?);
    try std.testing.expect(whole.group(1) == null);
}

test "byte Unicode fixed IR scan applies CLI word and whole-line wrappers before replay" {
    var word = try Matcher.init(std.testing.allocator, &.{"(?u:(?P<cat>猫))"}, .{ .word = true });
    defer word.deinit();
    const found = (try word.findCaptures("猫猫 猫", 0)).?;
    try std.testing.expectEqual(Span{ .start = 7, .end = 10 }, found.span);
    try std.testing.expectEqualStrings("猫", found.namedGroup("cat").?);
    var cursor = word.literalCursor("猫猫 猫").?;
    try std.testing.expectEqualDeep(@as(?Span, found.span), try cursor.next(0));
    try std.testing.expect((try cursor.next(10)) == null);
    try std.testing.expectEqualDeep(@as(?Span, found.span), try cursor.next(0));
    var bytes = try Matcher.init(std.testing.allocator, &.{"(?-u:(?P<byte>\\xFF))"}, .{ .word = true });
    defer bytes.deinit();
    const raw = (try bytes.findCaptures("\xffx \xff", 0)).?;
    try std.testing.expectEqual(Span{ .start = 3, .end = 4 }, raw.span);
    try std.testing.expectEqualStrings("\xff", raw.namedGroup("byte").?);
    var line = try Matcher.init(std.testing.allocator, &.{"(?P<value>a)"}, .{ .whole_line = true });
    defer line.deinit();
    try std.testing.expect(line.literalCursor("\na\nab\n") != null);
    const exact = (try line.findCaptures("\na\nab\n", 0)).?;
    try std.testing.expectEqual(Span{ .start = 1, .end = 2 }, exact.span);
    try std.testing.expectEqualStrings("a", exact.namedGroup("value").?);
    try std.testing.expect((try line.find("\na\nab\n", 2)) == null);
    try std.testing.expect(line.canMatchTerminator('\n'));
}

test "byte Unicode fixed IR scan refuses source assertions and variable native bodies" {
    for ([_][]const u8{ "(?P<value>a)\\b", "(?P<value>a)\\z", "(?-u:(?P<value>a)\\b)" }) |pattern| {
        var matcher = try Matcher.init(std.testing.allocator, &.{pattern}, .{});
        defer matcher.deinit();
        try std.testing.expect(matcher.literalCursor("a_") == null);
        try std.testing.expect((try matcher.find("a_", 0)) == null);
        try std.testing.expect((try matcher.findCaptures("a_", 0)) == null);
    }
    for ([_][]const u8{ "(?-u:(a)?)", "(?-u:a*)", "(?-u:a|b)", "(?-u:[a-z])" }) |pattern| {
        var matcher = try Matcher.init(std.testing.allocator, &.{pattern}, .{});
        defer matcher.deinit();
        try std.testing.expect(matcher.literalCursor("a") == null);
        try std.testing.expect((try matcher.find("a", 0)) != null);
    }
    var term = try Matcher.init(std.testing.allocator, &.{"(?P<term>\\n)"}, .{ .multiline = true });
    defer term.deinit();
    try std.testing.expect(term.canMatchTerminator('\n'));
    try std.testing.expectEqualDeep(@as(?Span, .{ .start = 0, .end = 1 }), try term.find("\n", 0));
}

test "byte Unicode fixed empty scan and zero-width plans report byte-offset empty guarantees" {
    for ([_][]const u8{ "", "()", "(?-u:)" }) |pattern| {
        var matcher = try Matcher.init(std.testing.allocator, &.{pattern}, .{});
        defer matcher.deinit();
        try std.testing.expect(matcher.matchesEmptyEverywhere());
        try std.testing.expectEqualDeep(@as(?Span, .{ .start = 2, .end = 2 }), try matcher.find("aé猫", 2));
    }
    for ([_][]const u8{ "\\A|\\z", "(?u:\\B)", "a" }) |pattern| {
        var matcher = try Matcher.init(std.testing.allocator, &.{pattern}, .{});
        defer matcher.deinit();
        try std.testing.expect(!matcher.matchesEmptyEverywhere());
    }
    var word = try Matcher.init(std.testing.allocator, &.{""}, .{ .word = true });
    defer word.deinit();
    try std.testing.expect(!word.matchesEmptyEverywhere());
    var line = try Matcher.init(std.testing.allocator, &.{""}, .{ .whole_line = true });
    defer line.deinit();
    try std.testing.expect(!line.matchesEmptyEverywhere());
    var multiple = try Matcher.init(std.testing.allocator, &.{ "", "" }, .{});
    defer multiple.deinit();
    try std.testing.expect(!multiple.matchesEmptyEverywhere());
}

fn fixedScanAllocationScenario(allocator: std.mem.Allocator) !void {
    var matcher = try Matcher.init(allocator, &.{ "(?P<missing>absent)", "(?P<head>needle)(?P<digit>7)", "(?u:(?P<cat>猫))" }, .{ .word = true });
    defer matcher.deinit();
    const first = (try matcher.findCaptures("needle7 猫", 0)).?;
    try std.testing.expectEqualStrings("needle", first.group(2).?);
    try std.testing.expectEqualStrings("7", first.group(3).?);
    try std.testing.expect(first.group(1) == null and first.group(4) == null);
    const later = (try matcher.findCaptures("needle7 猫", 7)).?;
    try std.testing.expectEqualStrings("猫", later.group(4).?);
    var raw = try Matcher.init(allocator, &.{ "(?-u:(?P<lead>\\xC3))", "(?-u:(?P<tail>\\xA9))" }, .{});
    defer raw.deinit();
    const captured = (try raw.findCaptures("é", 1)).?;
    try std.testing.expectEqualStrings("\xa9", captured.group(2).?);
    try std.testing.expect(captured.group(1) == null);
    var cursor = raw.literalCursor("é").?;
    try std.testing.expectEqualDeep(@as(?Span, .{ .start = 0, .end = 1 }), try cursor.next(0));
    try std.testing.expectEqualDeep(@as(?Span, .{ .start = 1, .end = 2 }), try cursor.next(1));
}

test "byte Unicode fixed IR scan frees literal descriptors cursors and capture replay on every allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, fixedScanAllocationScenario, .{});
}

test "byte Unicode single fixed matchers keep direct discovery without duplicate scan sets" {
    for ([_][]const u8{ "a", "猫", "" }) |pattern| {
        var matcher = try Matcher.init(std.testing.allocator, &.{pattern}, .{});
        defer matcher.deinit();
        try std.testing.expect(matcher.scan_literal_set == null);
        try std.testing.expect(matcher.literalCursor("a 猫") == null);
    }
    var literals = try Matcher.init(std.testing.allocator, &.{ "missing", "a" }, .{});
    defer literals.deinit();
    try std.testing.expect(literals.literal_set != null);
    try std.testing.expect(literals.scan_literal_set == null);
    var regular = try Matcher.init(std.testing.allocator, &.{"(?-u:(?P<body>foo))"}, .{ .word = true });
    defer regular.deinit();
    try std.testing.expect(regular.scan_literal_set == null);
    try std.testing.expectEqualDeep(@as(?Span, .{ .start = 1, .end = 4 }), try regular.find(" foo ", 0));
    try std.testing.expectEqualStrings("foo", (try regular.findCaptures(" foo ", 0)).?.namedGroup("body").?);
}

fn countFixedByFind(matcher: *Matcher, input: []const u8, start: usize) !u64 {
    var count: u64 = 0;
    var from = start;
    while (from < input.len) {
        const span = try matcher.find(input, from) orelse break;
        try std.testing.expect(span.end > span.start);
        count += 1;
        from = span.end;
    }
    return count;
}

test "byte Unicode fixed occurrence batches equal public nonoverlapping span iteration" {
    const Case = struct { pattern: []const u8, input: []const u8, options: matcher_mod.Options = .{} };
    for ([_]Case{
        .{ .pattern = "aa", .input = "aaaaa" },
        .{ .pattern = "(?P<body>aa)", .input = "aaaaa" },
        .{ .pattern = "(?-u:(?P<body>\\xC3))", .input = "é é" },
        .{ .pattern = "(?-u:(?P<body>\\xA9))", .input = "é é" },
        .{ .pattern = "(?u:(?P<cat>猫))", .input = "猫猫 猫 猫", .options = .{ .word = true } },
        .{ .pattern = "(?-u:(?P<byte>\\xFF))", .input = "\xffx \xff \xff", .options = .{ .word = true } },
        .{ .pattern = "(?P<line>a)", .input = "a\nab\na\n", .options = .{ .whole_line = true } },
        .{ .pattern = "foo", .input = "FOO foo fOo", .options = .{ .unicode = false, .case_insensitive = true } },
    }) |case| {
        var matcher = try Matcher.init(std.testing.allocator, &.{case.pattern}, case.options);
        defer matcher.deinit();
        for ([_]usize{ 0, 1, case.input.len, case.input.len + 1 }) |start| {
            const expected = try countFixedByFind(&matcher, case.input, start);
            for ([_]bool{ false, true }) |terminated| {
                try std.testing.expectEqual(@as(?u64, expected), try matcher.countFixedOccurrences(case.input, start, terminated, null));
            }
        }
    }
}

test "byte Unicode fixed occurrence batches reject variable modes and leave capture storage intact" {
    for ([_][]const u8{ "", "(?-u:a*)", "(?P<value>a)\\b", "(?P<value>a)\\z" }) |pattern| {
        var matcher = try Matcher.init(std.testing.allocator, &.{pattern}, .{});
        defer matcher.deinit();
        try std.testing.expect((try matcher.countFixedOccurrences("a a", 0, false, null)) == null);
    }
    var multiple = try Matcher.init(std.testing.allocator, &.{ "a", "b" }, .{});
    defer multiple.deinit();
    try std.testing.expect((try multiple.countFixedOccurrences("ab", 0, false, null)) == null);
    var capture = try Matcher.init(std.testing.allocator, &.{"(?P<value>aa)"}, .{});
    defer capture.deinit();
    const first = (try capture.findCaptures("aaaa", 0)).?;
    try std.testing.expectEqual(@as(usize, 0), first.slots[2]);
    try std.testing.expectEqual(@as(?u64, 2), try capture.countFixedOccurrences("aaaa", 0, false, null));
    try std.testing.expectEqual(@as(usize, 0), first.slots[2]);
    var token: searcher_mod.CancellationToken = .init;
    token.cancel();
    try std.testing.expectEqual(@as(?u64, 0), try capture.countFixedOccurrences("aaaa", 0, false, &token));
}

test "byte Unicode single-set repeat signatures expose actual greedy and lazy IR sets" {
    const Case = struct { pattern: []const u8, kind: @FieldType(Matcher.SingleSetRepeat, "kind"), byte_mode: bool };
    for ([_]Case{
        .{ .pattern = "a*", .kind = .greedy_star, .byte_mode = false },
        .{ .pattern = "\\w*", .kind = .greedy_star, .byte_mode = false },
        .{ .pattern = "(?-u:[a-z]*)", .kind = .greedy_star, .byte_mode = true },
        .{ .pattern = "\\w+?", .kind = .lazy_plus, .byte_mode = false },
        .{ .pattern = "[xyz]+?", .kind = .lazy_plus, .byte_mode = false },
        .{ .pattern = "[xyz][xyz]*?", .kind = .lazy_plus, .byte_mode = false },
        .{ .pattern = "(?-u:[a-z]+?)", .kind = .lazy_plus, .byte_mode = true },
        .{ .pattern = "(?-u:[xyz][xyz]*?)", .kind = .lazy_plus, .byte_mode = true },
    }) |case| {
        var matcher = try Matcher.init(std.testing.allocator, &.{case.pattern}, .{});
        defer matcher.deinit();
        const repeat = matcher.singleSetRepeat().?;
        try std.testing.expectEqual(case.kind, repeat.kind);
        try std.testing.expectEqual(case.byte_mode, repeat.byte_mode);
        const member: u8 = if (std.mem.indexOf(u8, case.pattern, "xyz") != null) 'x' else 'a';
        try std.testing.expect(repeat.set.matches(member));
        try std.testing.expect(!repeat.set.matches('!'));
        const expected: Span = .{ .start = 0, .end = if (case.kind == .greedy_star) 3 else 1 };
        const input = [_]u8{ member, member, member, '!' };
        try std.testing.expectEqualDeep(@as(?Span, expected), try matcher.find(&input, 0));
    }
    var unicode = try Matcher.init(std.testing.allocator, &.{"\\w*"}, .{});
    defer unicode.deinit();
    const repeat = unicode.singleSetRepeat().?;
    try std.testing.expectEqual(@as(?usize, 3), repeat.set.matchAdvance("猫", 0));
    var nul = try Matcher.init(std.testing.allocator, &.{"[\\s\\S]*"}, .{ .terminator = 0 });
    defer nul.deinit();
    try std.testing.expect(!nul.singleSetRepeat().?.set.matches(0));
    try std.testing.expect(nul.singleSetRepeat().?.set.matches('\n'));
}

test "byte Unicode single-set repeat signatures refuse assertions captures tails and mode overrides" {
    for ([_][]const u8{ "a", "[a-z]", "a*b", "a*\\b", "^a*", "(a*)", "[xyz][xy]*?", "[xyz]{2,}?" }) |pattern| {
        var matcher = try Matcher.init(std.testing.allocator, &.{pattern}, .{});
        defer matcher.deinit();
        try std.testing.expect(matcher.singleSetRepeat() == null);
    }
    for ([_]matcher_mod.Options{ .{ .word = true }, .{ .whole_line = true } }) |options| {
        var matcher = try Matcher.init(std.testing.allocator, &.{"a*"}, options);
        defer matcher.deinit();
        try std.testing.expect(matcher.singleSetRepeat() == null);
    }
    var matcher = try Matcher.init(std.testing.allocator, &.{"a*"}, .{});
    defer matcher.deinit();
    matcher.entries[0].regular.regex.limits.longest = true;
    try std.testing.expect(matcher.singleSetRepeat() == null);
    matcher.entries[0].regular.regex.limits.longest = false;
    matcher.entries[0].regular.regex.program.notempty = true;
    try std.testing.expect(matcher.singleSetRepeat() == null);
    matcher.entries[0].regular.regex.program.notempty = false;
    matcher.entries[0].regular.regex.program.notempty_atstart = true;
    try std.testing.expect(matcher.singleSetRepeat() == null);
}

fn fixedBatchAllocationScenario(allocator: std.mem.Allocator) !void {
    var matcher = try Matcher.init(allocator, &.{"(?-u:(?P<body>foo))"}, .{ .word = true });
    defer matcher.deinit();
    try std.testing.expect(matcher.scan_literal_set == null);
    try std.testing.expectEqual(@as(?u64, 2), try matcher.countFixedOccurrences("foo foo", 0, false, null));
    try std.testing.expectEqualStrings("foo", (try matcher.findCaptures("foo foo", 0)).?.namedGroup("body").?);
    var star = try Matcher.init(allocator, &.{"a*"}, .{});
    defer star.deinit();
    try std.testing.expect(star.singleSetRepeat() != null);
}

test "byte Unicode fixed batches and repeat signatures require no allocation after initialization" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var matcher = try Matcher.init(failing.allocator(), &.{"(?-u:(?P<body>foo))"}, .{ .word = true });
    defer matcher.deinit();
    const initialized = failing.alloc_index;
    failing.fail_index = initialized;
    try std.testing.expectEqual(@as(?u64, 2), try matcher.countFixedOccurrences("foo foo", 0, true, null));
    try std.testing.expectEqual(initialized, failing.alloc_index);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, fixedBatchAllocationScenario, .{});
}

test "byte Unicode literal window counts preserve public word rejection and raw continuation spans" {
    const Case = struct { pattern: []const u8, input: []const u8, options: matcher_mod.Options = .{} };
    for ([_]Case{
        .{ .pattern = "aa", .input = "a" ** 193 },
        .{ .pattern = "(?P<body>aba)", .input = ("ab" ** 96) ++ "a" },
        .{ .pattern = "(?-u:(?P<byte>\\xC3))", .input = "é " ** 64 },
        .{ .pattern = "(?-u:(?P<byte>\\xA9))", .input = "é " ** 64 },
        .{ .pattern = "(?u:(?P<cat>猫))", .input = "猫 " ** 64, .options = .{ .word = true } },
        .{ .pattern = "(?-u:(?P<byte>\\xFF))", .input = " \xff " ** 64, .options = .{ .word = true } },
        .{ .pattern = "aBa", .input = "ABA aba aBa " ** 32, .options = .{ .unicode = false, .case_insensitive = true } },
        .{ .pattern = "(?P<line>a)", .input = "a\nab\na\n" ** 32, .options = .{ .whole_line = true } },
    }) |case| {
        var matcher = try Matcher.init(std.testing.allocator, &.{case.pattern}, case.options);
        defer matcher.deinit();
        for ([_]usize{ 0, 1, 31, 32, 127, 128, case.input.len }) |start| {
            const expected = try countFixedByFind(&matcher, case.input, start);
            try std.testing.expectEqual(@as(?u64, expected), try matcher.countFixedOccurrences(case.input, start, true, null));
            try std.testing.expectEqual(@as(?u64, expected), try matcher.countFixedOccurrences(case.input, start, false, null));
        }
    }
    var input: [96]u8 = @splat(' ');
    @memcpy(input[30..34], "a!!!");
    var word = try Matcher.init(std.testing.allocator, &.{"(?-u:(?P<body>!!))"}, .{ .word = true });
    defer word.deinit();
    try std.testing.expectEqual(@as(?u64, 1), try word.countFixedOccurrences(&input, 0, false, null));
    const matched = (try word.findCaptures(&input, 0)).?;
    try std.testing.expectEqual(Span{ .start = 32, .end = 34 }, matched.span);
    try std.testing.expectEqualStrings("!!", matched.namedGroup("body").?);
}

test "byte Unicode finite literal branches preserve inner priority captures and line counting" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"(?-u:(?P<short>a)|(?P<long>ab)|(?u:(?P<cat>猫)))"}, .{ .word = true });
    defer matcher.deinit();
    try std.testing.expect(matcher.canCountFixedInLine());
    const input = "ab 猫 a";
    const long = (try matcher.findCaptures(input, 0)).?;
    try std.testing.expectEqual(Span{ .start = 0, .end = 2 }, long.span);
    try std.testing.expect(long.namedGroup("short") == null);
    try std.testing.expectEqualStrings("ab", long.namedGroup("long").?);
    try std.testing.expect(long.namedGroup("cat") == null);
    const cat = (try matcher.findCaptures(input, 2)).?;
    try std.testing.expectEqualStrings("猫", cat.namedGroup("cat").?);
    try std.testing.expect(cat.namedGroup("long") == null);
    try std.testing.expectEqual(@as(?u64, 3), try matcher.countFixedOccurrences(input, 0, false, null));
    for ([_][]const u8{ "(?-u:(\\xC3)|(?u:(é)))", "(?-u:(?u:(é))|(\\xC3))" }, 0..) |pattern, index| {
        var bytes = try Matcher.init(std.testing.allocator, &.{pattern}, .{});
        defer bytes.deinit();
        try std.testing.expect(bytes.canCountFixedInLine());
        try std.testing.expectEqual(Span{ .start = 0, .end = if (index == 0) 1 else 2 }, (try bytes.find("é", 0)).?);
    }
    var empty_first = try Matcher.init(std.testing.allocator, &.{"(?:|ab)"}, .{});
    defer empty_first.deinit();
    try std.testing.expectEqual(@as(?u64, 2), try empty_first.countFixedOccurrences("ab", 0, false, null));
    try std.testing.expectEqual(@as(?u64, 3), try empty_first.countFixedOccurrences("ab", 0, true, null));
    var consuming_first = try Matcher.init(std.testing.allocator, &.{"(?:ab|)"}, .{});
    defer consuming_first.deinit();
    try std.testing.expectEqual(@as(?u64, 1), try consuming_first.countFixedOccurrences("ab", 0, true, null));
    for ([_][]const u8{ "(?:a+|b)", "(?:a|b)\\b", "(?:a|b)$", "(?:[xyz]*|b)" }) |pattern| {
        var variable = try Matcher.init(std.testing.allocator, &.{pattern}, .{});
        defer variable.deinit();
        try std.testing.expect(!variable.canCountFixedInLine());
    }
}

fn finiteLiteralAllocationScenario(allocator: std.mem.Allocator) !void {
    var matcher = try Matcher.init(allocator, &.{"(?-u:(?P<byte>\\xFF)|needle7|(?u:(?P<cat>猫)))"}, .{ .word = true });
    defer matcher.deinit();
    try std.testing.expect(matcher.canCountFixedInLine());
    try std.testing.expectEqual(@as(?u64, 3), try matcher.countFixedOccurrences(" \xff needle7 猫 ", 0, false, null));
    try std.testing.expectEqualStrings("\xff", (try matcher.findCaptures(" \xff needle7 猫 ", 0)).?.namedGroup("byte").?);
}

test "byte Unicode finite literal branches release owned alternatives and capture replay failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, finiteLiteralAllocationScenario, .{});
}
