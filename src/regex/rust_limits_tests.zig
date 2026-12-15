//! Public Matcher acceptance of Rust regex-syntax compile limits.
//! Fixtures mirror the finite RG16 probes recorded in the evidence document.
const std = @import("std");
const matcher_mod = @import("../matcher.zig");
const Matcher = matcher_mod.Matcher;

test "Rust compile limits accept u32 counted repetition" {
    const gpa = std.testing.allocator;
    var small = try Matcher.init(gpa, &.{"a{1001}"}, .{});
    defer small.deinit();
    const thousand = "a" ** 1001;
    try std.testing.expectEqual(@as(usize, 1001), (try small.find(thousand, 0)).?.end);

    var pair = try Matcher.init(gpa, &.{"(?:ab){1001}"}, .{});
    defer pair.deinit();
    const pairs = "ab" ** 1001;
    try std.testing.expectEqual(@as(usize, 2002), (try pair.find(pairs, 0)).?.end);

    var folded = try Matcher.init(gpa, &.{"(?i:a){1001}"}, .{});
    defer folded.deinit();
    try std.testing.expectEqual(@as(usize, 1001), (try folded.find("A" ** 1001, 0)).?.end);

    var byte = try Matcher.init(gpa, &.{"(?-u:a{1001})"}, .{});
    defer byte.deinit();
    try std.testing.expectEqual(@as(usize, 1001), (try byte.find(thousand, 0)).?.end);

    var big = try Matcher.init(gpa, &.{"a{65536}"}, .{});
    defer big.deinit();
    const large = try gpa.alloc(u8, 65536);
    defer gpa.free(large);
    @memset(large, 'a');
    try std.testing.expectEqual(@as(usize, 65536), (try big.find(large, 0)).?.end);

    var ten_thousand = try Matcher.init(gpa, &.{"a{10000}"}, .{});
    defer ten_thousand.deinit();
    try std.testing.expectEqual(@as(usize, 10000), (try ten_thousand.find("a" ** 10000, 0)).?.end);
}

test "Rust compile limits reject u32 overflow as syntax and oversized counts as resources" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.InvalidRegex, Matcher.init(gpa, &.{"a{4294967296}"}, .{}));
    try std.testing.expectError(error.RegexLimitExceeded, Matcher.init(gpa, &.{"a{100000000}"}, .{}));
    // The nested count measures its first copy and rejects before growing
    // the arena to the instruction ceiling.
    try std.testing.expectError(error.RegexLimitExceeded, Matcher.init(gpa, &.{"(?:a{65536}){65536}"}, .{}));
}

test "Rust compile limits accept long flat alternation and word repetitions" {
    const gpa = std.testing.allocator;
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(gpa);
    for (0..1100) |index| {
        if (index != 0) try source.append(gpa, '|');
        var digits: [16]u8 = undefined;
        try source.appendSlice(gpa, try std.fmt.bufPrint(&digits, "item{d:0>4}", .{index}));
    }
    try std.testing.expectEqual(@as(usize, 9899), source.items.len);
    var alternation = try Matcher.init(gpa, &.{source.items}, .{});
    defer alternation.deinit();
    const found = (try alternation.find("xx item0000 yy item1099", 0)).?;
    try std.testing.expectEqual(@as(usize, 3), found.start);
    try std.testing.expectEqual(@as(usize, 11), found.end);

    var words = try Matcher.init(gpa, &.{"\\w{1001}"}, .{});
    defer words.deinit();
    try std.testing.expectEqual(@as(usize, 1001), (try words.find("a" ** 1001, 0)).?.end);
}

test "Rust compile limits accept 249 source groups and reject 250" {
    const gpa = std.testing.allocator;
    const deep249 = "(?:" ** 249 ++ "a" ++ ")" ** 249;
    var deep = try Matcher.init(gpa, &.{deep249}, .{});
    defer deep.deinit();
    try std.testing.expectEqual(@as(usize, 1), (try deep.find("a", 0)).?.end);
    const deep250 = "(?:" ** 250 ++ "a" ++ ")" ** 250;
    try std.testing.expectError(error.RegexLimitExceeded, Matcher.init(gpa, &.{deep250}, .{}));
}

test "Rust flag scopes and nested classes spill past 64 levels" {
    const gpa = std.testing.allocator;
    const scoped249 = "(?u:" ** 249 ++ "a" ++ ")" ** 249;
    var scoped = try Matcher.init(gpa, &.{scoped249}, .{});
    defer scoped.deinit();
    try std.testing.expectEqual(@as(usize, 1), (try scoped.find("a", 0)).?.end);
    const scoped250 = "(?u:" ** 250 ++ "a" ++ ")" ** 250;
    try std.testing.expectError(error.RegexLimitExceeded, Matcher.init(gpa, &.{scoped250}, .{}));

    const classes = "[" ** 70 ++ "a" ++ "]" ** 70;
    var nested = try Matcher.init(gpa, &.{classes}, .{});
    defer nested.deinit();
    try std.testing.expectEqual(@as(usize, 1), (try nested.find("a", 0)).?.end);
}
