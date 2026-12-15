//! Rust flag source generation through regexz's typed linear frontend.
//! Match fixtures are pinned to RG16; test runs need no external executable.
const std = @import("std");
const regexz = @import("regexz");
const flags = @import("unicode_flags.zig");
const Options = flags.Options;
const Config = regexz.source_bridge.Config;
const Span = struct { start: usize, end: usize };
const default_options: Options = .{ .unicode = true, .insensitive = false, .dotall = false, .crlf = false };

fn compile(allocator: std.mem.Allocator, pattern: []const u8, options: Options, config: Config) !regexz.Regex {
    var lowered = try flags.lowerBridged(allocator, pattern, options);
    defer lowered.deinit(allocator);
    return regexz.Regex.initBridged(allocator, lowered.bridge(config), .{ .unicode_perl_classes = true, .dollar_endonly = true });
}

fn expectMatch(pattern: []const u8, input: []const u8, from: usize, expected: ?Span, options: Options, config: Config) !void {
    var regex = try compile(std.testing.allocator, pattern, options, config);
    defer regex.deinit();
    try std.testing.expect(!regex.program.extended);
    var captures = try regexz.Captures.init(std.testing.allocator, regex.program);
    defer captures.deinit(std.testing.allocator);
    const match = try regex.findFrom(std.testing.allocator, input, from, &captures);
    try std.testing.expectEqualDeep(expected, if (match) |value| Span{ .start = value.start, .end = value.end } else null);
    if (match) |value| try std.testing.expectEqualStrings(input[value.start..value.end], captures.group(input, 0).?);
}

fn contains(mask: [4]u64, byte: u8) bool {
    return mask[byte >> 6] & (@as(u64, 1) << @intCast(byte & 63)) != 0;
}

test "bridge flags emit exact sorted byte spans without tagging natural classes or private use scalars" {
    var lowered = try flags.lowerBridged(std.testing.allocator, "[.](?-u:\\xFF)(?u:[\\x{F00FF}])(?-u:é{2})", default_options);
    defer lowered.deinit(std.testing.allocator);
    try std.testing.expect(lowered.byte_mode);
    try std.testing.expectEqual(@as(usize, 3), lowered.atoms.len);
    try std.testing.expectEqualStrings("[.]", lowered.bytes[0..3]);
    var previous: usize = 3;
    for (lowered.atoms) |atom| {
        try std.testing.expect(atom.start >= previous);
        try std.testing.expectEqualStrings(".", lowered.bytes[atom.start..atom.end]);
        try std.testing.expect(atom.atom == .byte_set);
        previous = atom.end;
    }
    try std.testing.expect(contains(lowered.atoms[0].atom.byte_set, 0xff));
    try std.testing.expect(!contains(lowered.atoms[0].atom.byte_set, 0xc3));
    try std.testing.expect(contains(lowered.atoms[1].atom.byte_set, 0xc3));
    try std.testing.expect(contains(lowered.atoms[2].atom.byte_set, 0xa9));
    try std.testing.expect(contains(lowered.byte_mask, 0xff));
    try std.testing.expect(contains(lowered.byte_mask, 0xc3));
    try std.testing.expect(!contains(lowered.byte_mask, '.'));
    try expectMatch("[.](?-u:\\xFF)(?u:[\\x{F00FF}])(?-u:é{2})", ".\xff\u{f00ff}éé", 0, .{ .start = 0, .end = 10 }, default_options, .{});
}

test "bridge flags retain byte continuation matches captures and full UTF8 literal quantifiers" {
    try expectMatch("(?-u:\\xA9)", "é", 0, .{ .start = 1, .end = 2 }, default_options, .{});
    try expectMatch("(?-u:[\\x80-\\xBF]+)", "猫", 0, .{ .start = 1, .end = 3 }, default_options, .{});
    try expectMatch("(?-u:é{2})", "éé", 0, .{ .start = 0, .end = 4 }, default_options, .{});
    try expectMatch("(?-u:é{2})", "é\xa9", 0, null, default_options, .{});
    try expectMatch("(?-u:\\x{E9}+)", "éé", 0, .{ .start = 0, .end = 4 }, default_options, .{});
    try expectMatch("(?-u:\\xE9+)", "\xe9\xe9", 0, .{ .start = 0, .end = 2 }, default_options, .{});
    const input = "\u{f00ff}\xff";
    var regex = try compile(std.testing.allocator, "([\\x{F00FF}])(?-u:(\\xFF))", default_options, .{});
    defer regex.deinit();
    try std.testing.expect(!regex.program.extended);
    var captures = try regexz.Captures.init(std.testing.allocator, regex.program);
    defer captures.deinit(std.testing.allocator);
    const matched = (try regex.find(std.testing.allocator, input, &captures)).?;
    try std.testing.expectEqual(Span{ .start = 0, .end = 5 }, Span{ .start = matched.start, .end = matched.end });
    try std.testing.expectEqualStrings("\u{f00ff}", captures.group(input, 1).?);
    try std.testing.expectEqualStrings("\xff", captures.group(input, 2).?);
}

test "bridge flags preserve ASCII negation order Unicode case scopes POSIX and x normalization" {
    try expectMatch("(?i-u:[^a-z])", "aAzZ_", 0, .{ .start = 4, .end = 5 }, default_options, .{});
    try expectMatch("(?i-u:[a-z--[a-c]])", "aAbBcCDd", 0, .{ .start = 6, .end = 7 }, default_options, .{});
    try expectMatch("(?i:(?i-u:[^a-z]))\\p{L}(?u-i:\\w)", "fooé猫α", 0, .{ .start = 4, .end = 10 }, default_options, .{});
    try expectMatch("(?i-u:k)(?iu:k)", "KK", 0, .{ .start = 0, .end = 4 }, default_options, .{});
    try expectMatch("(?i-u:k)(?u-i:k)", "KK", 0, null, default_options, .{});
    try expectMatch("[[:alpha:]]", "é猫α a", 0, .{ .start = 8, .end = 9 }, default_options, .{});
    try expectMatch("(?x-u: [ a # ] is comment text\n b ] { 2, # } is comment text\n 3 } )", "xabba", 0, .{ .start = 1, .end = 4 }, default_options, .{});
    try expectMatch("(?x)( ?-u: \\x F F )", "\xff", 0, .{ .start = 0, .end = 1 }, default_options, .{});
    try expectMatch("(?x-u:\\x { E 9 }+)", "éé", 0, .{ .start = 0, .end = 4 }, default_options, .{});
    try expectMatch("(?x)\\p { A l p h a b e t i c }+", "猫é", 0, .{ .start = 0, .end = 5 }, default_options, .{});
    try expectMatch("(?Ui-u:a+)", "AaA", 0, .{ .start = 0, .end = 1 }, default_options, .{});
}

test "bridge flags emit typed text line and CRLF assertions with scoped terminators" {
    var options = default_options;
    options.terminator = 0;
    var lowered = try flags.lowerBridged(std.testing.allocator, "(?Rm:^foo$)(?-m:^bar$)\\A\\z(?-R:^baz$)", options);
    defer lowered.deinit(std.testing.allocator);
    const kinds = [_]regexz.native_types.Kind{ .start_crlf, .end_crlf, .start_text, .end_text, .start_text, .end_text, .start_line, .end_line };
    try std.testing.expectEqual(kinds.len, lowered.atoms.len);
    for (lowered.atoms, kinds) |atom, kind| {
        try std.testing.expect(atom.atom == .assertion);
        try std.testing.expectEqual(kind, atom.atom.assertion.kind);
        try std.testing.expectEqual(@as(u8, 0), atom.atom.assertion.terminator);
    }
    try std.testing.expect(!lowered.byte_mode);
    try expectMatch("(?Rm:^foo$)", "head\r\nfoo\r\nnext", 0, .{ .start = 6, .end = 9 }, options, .{});
    try expectMatch("(?Rm:^)", "\r\n", 1, .{ .start = 2, .end = 2 }, options, .{});
    try expectMatch("(?Rm:$)", "\r\n", 1, .{ .start = 2, .end = 2 }, options, .{});
    try expectMatch("(?Rm:^foo$)", "head\x00foo\x00", 0, null, options, .{});
    try expectMatch("(?-R:^foo$)", "head\x00foo\x00", 0, .{ .start = 5, .end = 8 }, options, .{});
    try expectMatch("(?R-m:^foo$)", "foo\r\n", 0, null, options, .{});
    try expectMatch("(?-u:\\Afoo\\z)", "foo", 0, .{ .start = 0, .end = 3 }, options, .{});
    try expectMatch("(?-u:\\Afoo\\z)", "xfoo", 0, null, options, .{});
}

test "bridge flags use typed Unicode and ASCII boundaries with Rust malformed byte offsets" {
    const input = "ab\x80\xed\xa0\x80";
    try expectMatch("(?u:\\b)", input, 3, .{ .start = 3, .end = 3 }, default_options, .{});
    try expectMatch("(?u-i:(?:[[:alpha:]])*?\\b)", input, 1, .{ .start = 1, .end = 2 }, default_options, .{});
    try expectMatch("(?u-i:(?:[[:alpha:]])*?\\b)", input, 3, .{ .start = 3, .end = 3 }, default_options, .{});
    try expectMatch("(?u:\\B)", input, 0, .{ .start = 1, .end = 1 }, default_options, .{});
    try expectMatch("(?u:\\B)", input, 2, null, default_options, .{});
    try expectMatch("(?u:\\B)", "\xff", 0, null, default_options, .{});
    try expectMatch("(?u:\\B)", "aé", 2, null, default_options, .{});
    try expectMatch("(?u:\\b)", "é", 1, .{ .start = 2, .end = 2 }, default_options, .{});
    try expectMatch("(?-u:\\B)", "é", 1, .{ .start = 1, .end = 1 }, default_options, .{});
    try expectMatch("(?-u:\\b)", "\xffa", 0, .{ .start = 1, .end = 1 }, default_options, .{});
    try expectMatch("(?u:\\b)", "x\x80\x80", 2, .{ .start = 2, .end = 2 }, default_options, .{});
    try expectMatch("(?-u:\\b)", "x\x80\x80", 2, null, default_options, .{});
}

test "bridge flags keep raw byte dots independent of Unicode dots R and dotall" {
    var lowered = try flags.lowerBridged(std.testing.allocator, "(?R-u:.)", default_options);
    defer lowered.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), lowered.atoms.len);
    const mask = lowered.atoms[0].atom.byte_set;
    var count: usize = 0;
    for (mask) |word| count += @popCount(word);
    try std.testing.expectEqual(@as(usize, 254), count);
    try std.testing.expect(!contains(mask, '\r') and !contains(mask, '\n'));
    try std.testing.expect(contains(mask, 0) and contains(mask, 0xff));
    try expectMatch("(?R-u:.)", "\r\n\xff", 0, .{ .start = 2, .end = 3 }, default_options, .{});
    try expectMatch("(?sR-u:.)", "\r", 0, .{ .start = 0, .end = 1 }, default_options, .{});
    try expectMatch("(?R:.)", "\xff", 0, null, default_options, .{});
    try expectMatch("(?R:.)", "é", 0, .{ .start = 0, .end = 2 }, default_options, .{});
    try expectMatch("(?R:(?-R:.).)", "\r\r", 0, null, default_options, .{});
    try expectMatch("(?R:(?-R:.).)", "\rx", 0, .{ .start = 0, .end = 2 }, default_options, .{});
}

test "bridge flags leave line stripping and literal byte bans to the semantic AST" {
    const line_config: Config = .{ .line_ban = .{ .first = '\n' } };
    try expectMatch("\\n|a", "\na", 0, .{ .start = 1, .end = 2 }, default_options, line_config);
    try expectMatch("(?-u:\\n|a)", "\na", 0, .{ .start = 1, .end = 2 }, default_options, line_config);
    try std.testing.expectError(error.LineTerminatorInPattern, compile(std.testing.allocator, "\\n|ab", default_options, line_config));
    try std.testing.expectError(error.LineTerminatorInPattern, compile(std.testing.allocator, "(?-u:\\n|ab)", default_options, line_config));
    try std.testing.expectError(error.BannedByteInPattern, compile(std.testing.allocator, "(?-u:\\x00)", default_options, .{ .banned_byte = 0 }));
    try expectMatch("(?-u:\\x00|a)", "a", 0, .{ .start = 0, .end = 1 }, default_options, .{ .banned_byte = 0 });
    try expectMatch("(?Rm:^foo$)", "head\nfoo\n", 0, .{ .start = 5, .end = 8 }, default_options, line_config);
    var lowered = try flags.lowerBridged(std.testing.allocator, "(?-u:[\\x00a])", default_options);
    defer lowered.deinit(std.testing.allocator);
    try std.testing.expect(contains(lowered.atoms[0].atom.byte_set, 0));
    try expectMatch("(?-u:[\\x00a])", "\x00a", 0, .{ .start = 1, .end = 2 }, default_options, .{ .line_ban = .{ .first = 0 } });
}

fn allocationScenario(allocator: std.mem.Allocator) !void {
    var regex = try compile(allocator, "(?xRm-u: ^ ( é {2} ) $ )", default_options, .{ .line_ban = .{ .first = '\n' } });
    defer regex.deinit();
    var captures = try regexz.Captures.init(allocator, regex.program);
    defer captures.deinit(allocator);
    const input = "head\r\néé\r\n";
    _ = (try regex.find(allocator, input, &captures)).?;
    try std.testing.expectEqualStrings("éé", captures.group(input, 1).?);
}

fn rejectedAllocationScenario(allocator: std.mem.Allocator) !void {
    var lowered = flags.lowerBridged(allocator, "(?x-u:[ a # ] ignored\n b ]é+)(?R-R:b)", default_options) catch |err| switch (err) {
        error.InvalidRegex => return,
        else => return err,
    };
    defer lowered.deinit(allocator);
    return error.TestExpectedError;
}

test "bridge flags release source atom spans AST captures and linear workspace on every allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationScenario, .{});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, rejectedAllocationScenario, .{});
}
