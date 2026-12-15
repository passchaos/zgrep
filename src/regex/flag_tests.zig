//! Public Rust flag semantics, including scopes that use the byte VM.
const std = @import("std");
const matcher_mod = @import("../matcher.zig");
const Matcher = matcher_mod.Matcher;
const Span = matcher_mod.Span;
const flags = @import("unicode_flags.zig");

fn expectMatch(pattern: []const u8, options: matcher_mod.Options, input: []const u8, from: usize, expected: ?Span) !void {
    var matcher = try Matcher.init(std.testing.allocator, &.{pattern}, options);
    defer matcher.deinit();
    try std.testing.expectEqualDeep(expected, try matcher.find(input, from));
    const captured = try matcher.findCaptures(input, from);
    try std.testing.expectEqualDeep(expected, if (captured) |value| value.span else null);
    if (captured) |value| try std.testing.expectEqualStrings(input[value.span.start..value.span.end], value.group(0).?);
}

test "Rust R flags recognize CR LF and CRLF without matching between a pair" {
    for ([_]struct { input: []const u8, expected: Span }{
        .{ .input = "head\r\nfoo\r\nnext", .expected = .{ .start = 6, .end = 9 } },
        .{ .input = "head\rfoo\rnext", .expected = .{ .start = 5, .end = 8 } },
        .{ .input = "head\nfoo\nnext", .expected = .{ .start = 5, .end = 8 } },
        .{ .input = "foo", .expected = .{ .start = 0, .end = 3 } },
    }) |case| {
        try expectMatch("(?Rm:^foo$)", .{ .multiline = true }, case.input, 0, case.expected);
        try expectMatch("(?Rm-u:^foo$)", .{ .multiline = true }, case.input, 0, case.expected);
    }
    try expectMatch("(?Rm:^)", .{ .multiline = true }, "\r\n", 1, .{ .start = 2, .end = 2 });
    try expectMatch("(?Rm:$)", .{ .multiline = true }, "\r\n", 1, .{ .start = 2, .end = 2 });
    try expectMatch("(?Rm-u:^)", .{ .multiline = true }, "\r\n", 1, .{ .start = 2, .end = 2 });
    try expectMatch("(?Rm-u:$)", .{ .multiline = true }, "\r\n", 1, .{ .start = 2, .end = 2 });
    try expectMatch("(?Rm:^foo$)", .{ .multiline = true }, "head\r\nfoo\r\n", 7, null);
}

test "Rust R scopes override CLI CRLF and NUL then restore surrounding flags" {
    try expectMatch("(?-R:^foo\\r$)", .{ .multiline = true, .crlf = true }, "head\r\nfoo\r\n", 0, .{ .start = 6, .end = 10 });
    try expectMatch("(?-R:^foo$)", .{ .multiline = true, .crlf = true }, "head\rfoo\rnext", 0, null);
    try expectMatch("(?R:(?-R:^foo\\r$))", .{ .multiline = true }, "head\nfoo\r\n", 0, .{ .start = 5, .end = 9 });
    try expectMatch("(?R:(?-R:foo)\\r^bar$)", .{ .multiline = true }, "foo\rbar\r", 0, .{ .start = 0, .end = 7 });
    try expectMatch("(?R:^foo$)|^bar$", .{ .terminator = 0 }, "foo\x00bar\x00", 0, .{ .start = 4, .end = 7 });
    try expectMatch("(?m:^foo$)", .{ .terminator = 0 }, "head\x00foo\x00tail", 0, .{ .start = 5, .end = 8 });
    try expectMatch("(?Rm:^foo$)", .{ .multiline = true, .terminator = 0 }, "head\x00foo\x00tail", 0, null);
    try expectMatch("(?R-m:^foo$)", .{ .multiline = true }, "foo\r\n", 0, null);
    try expectMatch("(?R-m:^foo$)", .{ .multiline = true }, "foo", 0, .{ .start = 0, .end = 3 });
    try expectMatch("(?R-m:foo)\\n^bar$", .{ .multiline = true }, "foo\nbar", 0, .{ .start = 0, .end = 7 });
}

test "Rust R and s control Unicode and byte dots independently in nested scopes" {
    for ([_][]const u8{ "\r", "\n" }) |input| {
        try expectMatch("(?R:.)", .{ .multiline = true }, input, 0, null);
        try expectMatch("(?R-u:.)", .{ .multiline = true }, input, 0, null);
        try expectMatch("(?R-s:.)", .{ .multiline = true, .dotall = true }, input, 0, null);
        try expectMatch("(?R-su:.)", .{ .multiline = true, .dotall = true }, input, 0, null);
        try expectMatch("(?sR:.)", .{ .multiline = true }, input, 0, .{ .start = 0, .end = 1 });
        try expectMatch("(?sR-u:.)", .{ .multiline = true }, input, 0, .{ .start = 0, .end = 1 });
    }
    try expectMatch("(?-R:.)", .{ .multiline = true, .crlf = true }, "\r", 0, .{ .start = 0, .end = 1 });
    try expectMatch("(?R:(?-R:.).)", .{ .multiline = true }, "\r\r", 0, null);
    try expectMatch("(?R:(?-R:.).)", .{ .multiline = true }, "\rx", 0, .{ .start = 0, .end = 2 });
    try expectMatch("(?R:.)(?-R:.)(?R:.)", .{ .multiline = true }, "x\rx", 0, .{ .start = 0, .end = 3 });
    try expectMatch("(?R:.)", .{ .multiline = true }, "é", 0, .{ .start = 0, .end = 2 });
    try expectMatch("(?R-u:.)", .{ .multiline = true }, "é", 0, .{ .start = 0, .end = 1 });
    try expectMatch("(?sR:.)", .{ .multiline = true }, "\xff", 0, null);
    try expectMatch("(?sR-u:.)", .{ .multiline = true }, "\xff", 0, .{ .start = 0, .end = 1 });
}

test "Rust flag changes restore Unicode case folding and swapped greediness" {
    try expectMatch("(?i-u:k)(?u:k)", .{ .multiline = true, .case_insensitive = true }, "KK", 0, .{ .start = 0, .end = 4 });
    try expectMatch("(?i-u:k)(?u-i:k)", .{ .multiline = true, .case_insensitive = true }, "KK", 0, null);
    try expectMatch("(?i-u:k)k", .{ .multiline = true }, "KK", 0, null);
    try expectMatch("(?i-u:k)(?u-i:k)", .{ .multiline = true }, "Kk", 0, .{ .start = 0, .end = 2 });
    try expectMatch("(?Ui-u:a+)", .{ .multiline = true }, "AaA", 0, .{ .start = 0, .end = 1 });
    try expectMatch("(?U-u:a+?)", .{ .multiline = true }, "aaa", 0, .{ .start = 0, .end = 3 });
    try expectMatch("(?U-u:(?-U:a+))a*", .{ .multiline = true }, "aaa", 0, .{ .start = 0, .end = 3 });
    try expectMatch("(?i-u:k)(?i-u:k)", .{ .multiline = true }, "KK", 0, null);
}

test "Rust byte classes fold ASCII operands before negation and set algebra" {
    for ([_][]const u8{ "(?i-u:[^a-z])", "(?i-u:[^A-Z])", "(?i-u:[^[:alpha:]])" }) |pattern| {
        try expectMatch(pattern, .{ .multiline = true }, "aAzZ", 0, null);
        try expectMatch(pattern, .{ .multiline = true }, "aA_", 0, .{ .start = 2, .end = 3 });
        try expectMatch(pattern, .{ .multiline = true }, "é", 0, .{ .start = 0, .end = 1 });
        try expectMatch(pattern, .{ .multiline = true }, "\xff", 0, .{ .start = 0, .end = 1 });
    }
    try expectMatch("(?i-u:[^a])", .{ .multiline = true }, "aAbB", 0, .{ .start = 2, .end = 3 });
    try expectMatch("(?i-u:[a-z--[a-c]])", .{ .multiline = true }, "aAbBcCDd", 0, .{ .start = 6, .end = 7 });
    try expectMatch("(?i-u:[a-z&&[^a-c]])", .{ .multiline = true }, "aAbBcCDd", 0, .{ .start = 6, .end = 7 });
    try expectMatch("(?i:(?i-u:[^a-z]))\\p{L}(?u-i:\\w)", .{ .multiline = true }, "fooé猫α", 0, .{ .start = 4, .end = 10 });
    var matcher = try Matcher.init(std.testing.allocator, &.{"(?i-u:([^a-z]))\\p{L}(?u-i:\\w)"}, .{ .multiline = true });
    defer matcher.deinit();
    const captured = (try matcher.findCaptures("fooé猫α", 0)).?;
    try std.testing.expectEqual(Span{ .start = 4, .end = 10 }, captured.span);
    try std.testing.expectEqualStrings("\xa9", captured.group(1).?);
}

test "Rust scoped Unicode boundaries retain reverse continuation decoding with POSIX atoms" {
    const input = "ab\x80\xed\xa0\x80";
    for ([_][]const u8{ "\\b", "(?u:\\b)", "(?u-i:\\b)" }) |pattern| {
        try expectMatch(pattern, .{ .multiline = true }, input, 0, .{ .start = 0, .end = 0 });
        try expectMatch(pattern, .{ .multiline = true }, input, 1, .{ .start = 2, .end = 2 });
        try expectMatch(pattern, .{ .multiline = true }, input, 3, .{ .start = 3, .end = 3 });
        try expectMatch(pattern, .{ .multiline = true }, input, 4, null);
    }
    const pattern = "(?u-i:(?:[[:alpha:]])*?\\b)";
    try expectMatch(pattern, .{ .multiline = true }, input, 0, .{ .start = 0, .end = 0 });
    try expectMatch(pattern, .{ .multiline = true }, input, 1, .{ .start = 1, .end = 2 });
    try expectMatch(pattern, .{ .multiline = true }, input, 3, .{ .start = 3, .end = 3 });
    try expectMatch(pattern, .{ .multiline = true }, input, 4, null);
    try expectMatch("(?u:\\b)", .{ .multiline = true }, "x\x80\x80", 2, .{ .start = 2, .end = 2 });
    try expectMatch("(?u:\\b)", .{ .multiline = true }, "\x80x", 0, .{ .start = 1, .end = 1 });
    try expectMatch("(?u:\\b)", .{ .multiline = true }, "\xff", 0, null);
    try expectMatch("(?u:\\b)", .{ .multiline = true }, "a\xffa", 1, .{ .start = 1, .end = 1 });
    try expectMatch("(?u:\\b)", .{ .multiline = true }, "é", 1, .{ .start = 2, .end = 2 });
    try expectMatch("(?u:\\b)", .{ .multiline = true }, "猫", 1, .{ .start = 3, .end = 3 });
}

test "Rust scoped Unicode nonboundaries require valid neighbours and avoid UTF8 interiors" {
    try expectMatch("(?u:\\B)", .{ .multiline = true }, "ab\x80\xed\xa0\x80", 0, .{ .start = 1, .end = 1 });
    try expectMatch("(?u:\\B)", .{ .multiline = true }, "ab\x80\xed\xa0\x80", 2, null);
    for ([_][]const u8{ "\xff", "x\x80", "\x80x", "a\xffa", "x\x80\x80" }) |input| {
        try expectMatch("(?u:\\B)", .{ .multiline = true }, input, 0, null);
    }
    try expectMatch("(?u:\\B)", .{ .multiline = true }, "aé", 1, .{ .start = 1, .end = 1 });
    try expectMatch("(?u:\\B)", .{ .multiline = true }, "aé", 2, null);
    try expectMatch("(?u:\\B)", .{ .multiline = true }, "© ", 1, .{ .start = 2, .end = 2 });
}

test "Rust byte scopes preserve text assertions and complete UTF8 literal quantifiers" {
    try expectMatch("(?-u:\\A(?:[\\x80-\\xBF]){1,3}\\z)", .{ .multiline = true }, "\x80\xbf", 0, .{ .start = 0, .end = 2 });
    try expectMatch("(?i-u:\\A[a-z](?:.){1,3}\\z)", .{ .multiline = true }, "A\xff", 0, .{ .start = 0, .end = 2 });
    try expectMatch("(?-u:(?-u:a)\\z)", .{ .multiline = true }, "ba", 0, .{ .start = 1, .end = 2 });
    try expectMatch("(?-u:\\Aa\\z)", .{ .multiline = true }, "ba", 0, null);
    for ([_][]const u8{ "(?-u:(é+))", "(?-u:(\\u00E9+))", "(?-u:(\\x{E9}+))", "(?-u:(\\U000000E9+))" }) |pattern| {
        var matcher = try Matcher.init(std.testing.allocator, &.{pattern}, .{ .multiline = true });
        defer matcher.deinit();
        const captured = (try matcher.findCaptures("xééy", 0)).?;
        try std.testing.expectEqual(Span{ .start = 1, .end = 5 }, captured.span);
        try std.testing.expectEqualStrings("éé", captured.group(1).?);
        try std.testing.expectEqualDeep(@as(?Span, null), try matcher.find("\xc3\xa9\xa9", 2));
    }
    try expectMatch("(?-u:\\xE9+)", .{ .multiline = true }, "\xe9\xe9", 0, .{ .start = 0, .end = 2 });
    try expectMatch("(?-u:é{2})", .{ .multiline = true }, "éé", 0, .{ .start = 0, .end = 4 });
    try expectMatch("(?-u:é{2})", .{ .multiline = true }, "é\xa9", 0, null);
}

test "Rust x removes comments and Unicode whitespace inside classes and quantifiers" {
    const pattern = "(?x: [ a # ] and (? -u:) are only comment text\n b ] { 2, # } is comment text\n 3 } )";
    try expectMatch(pattern, .{ .multiline = true }, "xabba", 0, .{ .start = 1, .end = 4 });
    try expectMatch("(?x-u: [ a # ignored ]\n b ] { 2, # ignored }\n 3 } )", .{ .multiline = true }, "xabba", 0, .{ .start = 1, .end = 4 });
    try expectMatch("(?x: a\u{a0}b\u{2003}c[ d\u{3000}e ] )", .{ .multiline = true }, "xabcd", 0, .{ .start = 1, .end = 5 });
    try expectMatch("(?x: a\\ b[\\ \\#] )", .{ .multiline = true }, "a b#", 0, .{ .start = 0, .end = 4 });
    try expectMatch("(?x:[ ] a ])", .{ .multiline = true }, "]", 0, .{ .start = 0, .end = 1 });
    try expectMatch("(?x:a(?-x: b )c)", .{ .multiline = true }, "a b c", 0, .{ .start = 0, .end = 5 });
    try expectMatch("(?x:a(?-x: b ) c)", .{ .multiline = true }, "a b c", 0, .{ .start = 0, .end = 5 });
    try expectMatch("(?x)a # (? -u:)\n b", .{ .multiline = true }, "ab", 0, .{ .start = 0, .end = 2 });
    try expectMatch("(?x:a)b c", .{ .multiline = true }, "ab c", 0, .{ .start = 0, .end = 4 });
}

test "Rust x skips whitespace after group openings and within hexadecimal and property escapes" {
    try expectMatch("(?x)( # header comment\n ?: a )", .{ .multiline = true }, "a", 0, .{ .start = 0, .end = 1 });
    try expectMatch("(?x)( ?i: a )", .{ .multiline = true }, "A", 0, .{ .start = 0, .end = 1 });
    try expectMatch("(?x)( ?-u: \\x F F )", .{ .multiline = true }, "\xff", 0, .{ .start = 0, .end = 1 });
    try expectMatch("(?x)\\x 4 1 \\u{ 0 0 4 2 } \\U 0 0 0 0 0 0 4 3", .{ .multiline = true }, "ABC", 0, .{ .start = 0, .end = 3 });
    try expectMatch("(?x-u:\\x { E 9 }+)", .{ .multiline = true }, "éé", 0, .{ .start = 0, .end = 4 });
    try expectMatch("(?x-u:\\x E 9+)", .{ .multiline = true }, "\xe9\xe9", 0, .{ .start = 0, .end = 2 });
    try expectMatch("(?x:[\\x{ 4 1 }])", .{ .multiline = true }, "A", 0, .{ .start = 0, .end = 1 });
    try expectMatch("(?x-u:[\\x E 9])", .{ .multiline = true }, "\xe9", 0, .{ .start = 0, .end = 1 });
    try expectMatch("(?x)\\p { A l p h a b e t i c }+", .{ .multiline = true }, "猫é", 0, .{ .start = 0, .end = 5 });
    try expectMatch("(?x)\\p L", .{ .multiline = true }, "猫", 0, .{ .start = 0, .end = 3 });
    var matcher = try Matcher.init(std.testing.allocator, &.{"(?x)( ?<named> a )"}, .{ .multiline = true });
    defer matcher.deinit();
    const captured = (try matcher.findCaptures("a", 0)).?;
    try std.testing.expectEqualStrings("a", captured.namedGroup("named").?);
}

test "Rust flag lowering rejects duplicate and dangling flag switches" {
    for ([_][]const u8{ "(?uu:a)", "(?i-i:a)", "(?RR:a)", "(?x-x:a)", "(?u-:a)", "(?u--i:a)", "(?-:a)" }) |pattern| {
        try std.testing.expectError(error.InvalidRegex, flags.lower(std.testing.allocator, pattern, .{ .unicode = true, .insensitive = false, .dotall = false, .crlf = false }));
    }
}

test "Rust POSIX classes stay ASCII and retain nested set algebra and Unicode folding" {
    for ([_]struct { name: []const u8, input: []const u8, expected: Span }{
        .{ .name = "alpha", .input = "é猫α a", .expected = .{ .start = 8, .end = 9 } },
        .{ .name = "alnum", .input = "é９9", .expected = .{ .start = 5, .end = 6 } },
        .{ .name = "ascii", .input = "猫a", .expected = .{ .start = 3, .end = 4 } },
        .{ .name = "blank", .input = "\u{3000} ", .expected = .{ .start = 3, .end = 4 } },
        .{ .name = "cntrl", .input = "\u{0085}\x7f", .expected = .{ .start = 2, .end = 3 } },
        .{ .name = "digit", .input = "²９9", .expected = .{ .start = 5, .end = 6 } },
        .{ .name = "graph", .input = "\u{00a0}!", .expected = .{ .start = 2, .end = 3 } },
        .{ .name = "lower", .input = "éa", .expected = .{ .start = 2, .end = 3 } },
        .{ .name = "print", .input = "\u{00a0} ", .expected = .{ .start = 2, .end = 3 } },
        .{ .name = "punct", .input = "。!", .expected = .{ .start = 3, .end = 4 } },
        .{ .name = "space", .input = "\u{00a0}\t", .expected = .{ .start = 2, .end = 3 } },
        .{ .name = "upper", .input = "ÉA", .expected = .{ .start = 2, .end = 3 } },
        .{ .name = "word", .input = "猫_", .expected = .{ .start = 3, .end = 4 } },
        .{ .name = "xdigit", .input = "ＦF", .expected = .{ .start = 3, .end = 4 } },
    }) |case| {
        var buffer: [32]u8 = undefined;
        const pattern = try std.fmt.bufPrint(&buffer, "[[:{s}:]]", .{case.name});
        try expectMatch(pattern, .{ .multiline = true }, case.input, 0, case.expected);
    }
    try expectMatch("[[:^alpha:]]", .{ .multiline = true }, "éa", 0, .{ .start = 0, .end = 2 });
    try expectMatch("[[:alpha:]--[a-z]]", .{ .multiline = true }, "aZ", 0, .{ .start = 1, .end = 2 });
    try expectMatch("[[:alpha:]&&\\p{Greek}]", .{ .multiline = true }, "aα", 0, null);
    try expectMatch("[a[:digit:]z]", .{ .multiline = true }, "猫5", 0, .{ .start = 3, .end = 4 });
    try expectMatch("(?i:[[:alpha:]])", .{ .multiline = true }, "K", 0, .{ .start = 0, .end = 3 });
    try expectMatch("(?i:[[:alpha:]])", .{ .multiline = true }, "ſ", 0, .{ .start = 0, .end = 2 });
    try expectMatch("[[:alpha:]]", .{ .multiline = true, .unicode = false }, "é a", 0, .{ .start = 3, .end = 4 });
    try expectMatch("[:alpha:]", .{ .multiline = true }, ":", 0, .{ .start = 0, .end = 1 });
}

fn loweringAllocationScenario(allocator: std.mem.Allocator) !void {
    var lowered = try flags.lower(allocator, "(?xRm-u: [ a # ] ignored\n b ] {2,3}\\Aé+\\z)(?u-i:[[:alpha:]])", .{ .unicode = true, .insensitive = true, .dotall = false, .crlf = false });
    defer lowered.deinit(allocator);
    try std.testing.expect(lowered.byte_mode);
}

fn matcherAllocationScenario(allocator: std.mem.Allocator) !void {
    var matcher = try Matcher.init(allocator, &.{"(?xRm-u: ^ ( é {2} ) $ )"}, .{ .multiline = true });
    defer matcher.deinit();
    const matched = (try matcher.findCaptures("head\r\néé\r\n", 0)).?;
    try std.testing.expectEqualStrings("éé", matched.group(1).?);
}

fn rejectedAllocationScenario(allocator: std.mem.Allocator) !void {
    // The valid prefix allocates class normalization, regexz compilation and
    // byte atom output before the final duplicate R flag rejects the pattern.
    // Preserve OutOfMemory so checkAllAllocationFailures can verify cleanup.
    var lowered = flags.lower(allocator, "(?x-u: [ a # ] ignored\n b ] {2,3}é+)(?R-R:b)", .{ .unicode = true, .insensitive = false, .dotall = false, .crlf = false }) catch |err| switch (err) {
        error.InvalidRegex => return,
        else => return err,
    };
    defer lowered.deinit(allocator);
    return error.TestExpectedError;
}

test "Rust flag lowering frees class normalization byte atoms and compilation on every allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, loweringAllocationScenario, .{});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, matcherAllocationScenario, .{});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, rejectedAllocationScenario, .{});
}
