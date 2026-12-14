//! Allocation-free glob matching on slash-separated byte paths.
//! `*`, `?`, and bracket classes stay within a component. A component exactly
//! equal to `**` can consume any number of components. Backslash escapes the
//! next byte outside bracket classes. Legacy calls permit an unmatched `[`
//! as a literal, as Gitignore does; checked options can require closure.
const std = @import("std");
const classes = @import("filter/glob_classes.zig");
const braces = @import("filter/glob_braces.zig");

pub const Error = braces.Error;
pub const Options = struct {
    case_insensitive: bool = false,
    /// Gitignore-compatible default; CLI override globs can require closure.
    allow_unclosed_class: bool = true,
    empty_alternates: bool = false,
};

/// Check errors before retaining a pattern. An unclosed class is a literal.
pub fn validate(pattern: []const u8) Error!void {
    return validateOptions(pattern, .{});
}

/// All limits depend on the pattern and are checked before matching. Only
/// brace expansion needs a fixed-size buffer; ordinary patterns have no
/// imposed byte-length limit. Brace patterns permit 4096 bytes, 32 groups,
/// 32 nesting levels and 4096 expansions; excess returns PatternTooLarge.
pub fn validateOptions(pattern: []const u8, options: Options) Error!void {
    var i: usize = 0;
    while (i < pattern.len) {
        switch (pattern[i]) {
            '\\' => {
                if (i + 1 == pattern.len) return error.InvalidPattern;
                i += 2;
            },
            '[' => {
                if (try classes.scan(pattern, i, 0, false)) |class| {
                    i = class.next;
                } else {
                    if (!options.allow_unclosed_class) return error.InvalidPattern;
                    i += 1;
                }
            },
            '{' => return braces.validate(pattern, options.allow_unclosed_class, options.empty_alternates),
            '}' => return error.InvalidPattern,
            else => i += 1,
        }
    }
}

/// Match an entire path. Neither input is normalized or retained. Malformed
/// patterns return false; use `validate` when a diagnostic is needed.
pub fn matches(pattern: []const u8, path: []const u8) bool {
    return matchesWithOptions(pattern, path, .{}) catch false;
}

/// Checked matching preserves syntax/expansion errors for callers. The case
/// option folds ASCII, matching globset's non-Unicode regex mode.
pub fn matchesWithOptions(pattern: []const u8, path: []const u8, options: Options) Error!bool {
    // Literal paths avoid both parsing and component backtracking. Braces,
    // escapes and either bracket still go through syntax validation.
    if (std.mem.indexOfAny(u8, pattern, "\\*?[]{}") == null)
        return if (options.case_insensitive) std.ascii.eqlIgnoreCase(pattern, path) else std.mem.eql(u8, pattern, path);
    try validateOptions(pattern, options);
    if (braces.contains(pattern))
        return braces.matches(pattern, path, options.case_insensitive, options.allow_unclosed_class, options.empty_alternates, matchesPlain);
    return matchesPlain(pattern, path, options.case_insensitive);
}

fn matchesPlain(pattern: []const u8, path: []const u8, insensitive: bool) bool {
    var p: usize = 0;
    var t: usize = 0;
    var recursive_pattern: ?usize = null;
    var recursive_retry: usize = 0;

    while (true) {
        if (p > pattern.len) {
            if (t > path.len) return true;
        } else {
            const component = patternComponent(pattern, p);
            if (std.mem.eql(u8, component.bytes, "**")) {
                // A trailing / ** needs the preceding separator. In
                // particular `foo/**` does not match the directory `foo`.
                if (component.next > pattern.len) {
                    if (p == 0 or t <= path.len) return true;
                } else {
                    recursive_pattern = component.next;
                    recursive_retry = t;
                    p = component.next;
                    continue;
                }
            } else if (t <= path.len) {
                const candidate = pathComponent(path, t);
                if (matchesComponent(component.bytes, candidate.bytes, insensitive)) {
                    p = component.next;
                    t = candidate.next;
                    continue;
                }
            }
        }

        if (recursive_pattern) |retry_pattern| {
            if (recursive_retry <= path.len) {
                recursive_retry = pathComponent(path, recursive_retry).next;
                t = recursive_retry;
                p = retry_pattern;
                continue;
            }
        }
        return false;
    }
}

const Component = struct { bytes: []const u8, next: usize };

fn pathComponent(path: []const u8, start: usize) Component {
    const end = std.mem.indexOfScalarPos(u8, path, start, '/') orelse path.len;
    return .{ .bytes = path[start..end], .next = end + 1 };
}

fn patternComponent(pattern: []const u8, start: usize) Component {
    var i = start;
    while (i < pattern.len) {
        switch (pattern[i]) {
            '/' => return .{ .bytes = pattern[start..i], .next = i + 1 },
            '\\' => {
                if (i + 1 < pattern.len and pattern[i + 1] == '/') {
                    return .{ .bytes = pattern[start..i], .next = i + 2 };
                }
                i += 2;
            },
            '[' => {
                if (scanClass(pattern, i, 0) catch null) |class| {
                    i = class.next;
                } else i += 1;
            },
            else => i += 1,
        }
    }
    return .{ .bytes = pattern[start..], .next = pattern.len + 1 };
}

fn matchesComponent(pattern: []const u8, text: []const u8, insensitive: bool) bool {
    var p: usize = 0;
    var t: usize = 0;
    var star_pattern: ?usize = null;
    var star_retry: usize = 0;
    while (true) {
        if (p == pattern.len) {
            if (t == text.len) return true;
        } else if (pattern[p] == '*') {
            while (p < pattern.len and pattern[p] == '*') p += 1;
            if (p == pattern.len) return true;
            star_pattern = p;
            star_retry = t;
            continue;
        } else if (t < text.len) {
            var next = p + 1;
            const matched = switch (pattern[p]) {
                '?' => true,
                '\\' => blk: {
                    if (p + 1 >= pattern.len) break :blk false;
                    next = p + 2;
                    break :blk equalByte(pattern[p + 1], text[t], insensitive);
                },
                '[' => blk: {
                    if (classes.scan(pattern, p, text[t], insensitive) catch return false) |class| {
                        next = class.next;
                        break :blk class.matched;
                    }
                    break :blk text[t] == '[';
                },
                else => equalByte(pattern[p], text[t], insensitive),
            };
            if (matched) {
                p = next;
                t += 1;
                continue;
            }
        }
        if (star_pattern) |retry_pattern| {
            if (star_retry < text.len) {
                star_retry += 1;
                t = star_retry;
                p = retry_pattern;
                continue;
            }
        }
        return false;
    }
}

fn scanClass(pattern: []const u8, start: usize, byte: u8) Error!?classes.Class {
    return classes.scan(pattern, start, byte, false);
}

fn equalByte(a: u8, b: u8, insensitive: bool) bool {
    return if (insensitive) std.ascii.toLower(a) == std.ascii.toLower(b) else a == b;
}

test "ordinary wildcards are confined to path components" {
    const cases = [_]struct { pattern: []const u8, path: []const u8, expected: bool }{
        .{ .pattern = "*.zig", .path = "main.zig", .expected = true },
        .{ .pattern = "*.zig", .path = "src/main.zig", .expected = false },
        .{ .pattern = "src/?.zig", .path = "src/a.zig", .expected = true },
        .{ .pattern = "src/?.zig", .path = "src/ab.zig", .expected = false },
        .{ .pattern = "a*b*c", .path = "axybzbc", .expected = true },
        .{ .pattern = "a*b*c", .path = "axybzbd", .expected = false },
        .{ .pattern = "a**b", .path = "a/x/b", .expected = false },
        .{ .pattern = "\\*\\?", .path = "*?", .expected = true },
        .{ .pattern = "foo\\/bar", .path = "foo/bar", .expected = true },
        .{ .pattern = "*", .path = ".hidden", .expected = true },
        .{ .pattern = "*", .path = "a\nb", .expected = true },
        .{ .pattern = "", .path = "", .expected = true },
    };
    for (cases) |case| try std.testing.expectEqual(case.expected, matches(case.pattern, case.path));
}

test "recursive stars consume zero or more whole components" {
    const cases = [_]struct { pattern: []const u8, path: []const u8, expected: bool }{
        .{ .pattern = "**", .path = "a/b/c", .expected = true },
        .{ .pattern = "**/foo", .path = "foo", .expected = true },
        .{ .pattern = "**/foo", .path = "a/b/foo", .expected = true },
        .{ .pattern = "**/foo/bar", .path = "foo/a/bar", .expected = false },
        .{ .pattern = "a/**/b", .path = "a/b", .expected = true },
        .{ .pattern = "a/**/b", .path = "a/x/y/b", .expected = true },
        .{ .pattern = "a/**/b", .path = "ab/b", .expected = false },
        .{ .pattern = "foo/**", .path = "foo", .expected = false },
        .{ .pattern = "foo/**", .path = "foo/x/y", .expected = true },
        .{ .pattern = "**/foo/**", .path = "x/foo/y/z", .expected = true },
        .{ .pattern = "**/foo/**", .path = "x/foo", .expected = false },
        .{ .pattern = "**/**/foo", .path = "foo", .expected = true },
        .{ .pattern = "a/**/b/**/c", .path = "a/x/b/y/b/z/c", .expected = true },
        .{ .pattern = "**/a/*/z", .path = "a/b/c/a/d/z", .expected = true },
        .{ .pattern = "**/", .path = "a/", .expected = true },
        .{ .pattern = "**/", .path = "a", .expected = false },
    };
    for (cases) |case| try std.testing.expectEqual(case.expected, matches(case.pattern, case.path));
}

test "classes, ranges and malformed patterns" {
    try std.testing.expect(matches("[a-c][!0-9]", "bX"));
    try std.testing.expect(!matches("[a-c][^0-9]", "b1"));
    try std.testing.expect(matches("[]][-a-z]", "]-"));
    try std.testing.expect(matches("[a-]", "-"));
    try std.testing.expect(!matches("[ -~]", "/"));
    try std.testing.expect(!matches("*[/]*", "a/b"));
    try std.testing.expect(matches("[", "["));
    try std.testing.expect(matches("[abc", "[abc"));
    try std.testing.expectError(error.InvalidPattern, validate("[z-a]"));
    try std.testing.expectError(error.InvalidPattern, validate("bad\\"));
    try std.testing.expect(!matches("bad\\", "bad"));
}

test "brace alternation crosses components and preserves recursive stars" {
    const Case = struct { pattern: []const u8, path: []const u8, expected: bool };
    for ([_]Case{
        .{ .pattern = "test.{c,h}", .path = "test.h", .expected = true },
        .{ .pattern = "test.{c,h}", .path = "test.zig", .expected = false },
        .{ .pattern = "{src,lib}/**", .path = "src/deep/main.zig", .expected = true },
        .{ .pattern = "{src,lib}/**", .path = "lib/main.zig", .expected = true },
        .{ .pattern = "{src,lib}/**", .path = "src", .expected = false },
        .{ .pattern = "{src/**,include/**}", .path = "include/x.h", .expected = true },
        .{ .pattern = "{a/x,a/y/z}", .path = "a/y/z", .expected = true },
        .{ .pattern = "{foo,{bar,baz}}", .path = "baz", .expected = true },
        .{ .pattern = "{foo}", .path = "foo", .expected = true },
        .{ .pattern = "foo{,.txt}", .path = "foo", .expected = false },
        .{ .pattern = "foo{,.txt}", .path = "foo.txt", .expected = true },
        .{ .pattern = "a{}b", .path = "ab", .expected = true },
        .{ .pattern = "{{},a}", .path = "", .expected = false },
        .{ .pattern = "{{},a}", .path = "a", .expected = true },
        .{ .pattern = "\\{foo\\}", .path = "{foo}", .expected = true },
        .{ .pattern = "[{]x[}]", .path = "{x}", .expected = true },
        .{ .pattern = "a{b,c}{d,e}", .path = "ace", .expected = true },
    }) |case| try std.testing.expectEqual(case.expected, try matchesWithOptions(case.pattern, case.path, .{}));
    try std.testing.expect(try matchesWithOptions("foo{,.txt}", "foo", .{ .empty_alternates = true }));
}

test "glob POSIX classes are ASCII sets and combine with ordinary ranges" {
    const Case = struct { pattern: []const u8, path: []const u8, expected: bool };
    for ([_]Case{
        .{ .pattern = "[[:alpha:]][[:digit:]]", .path = "A5", .expected = true },
        .{ .pattern = "[a-f[:digit:]]", .path = "5", .expected = true },
        .{ .pattern = "[[:alpha:][:digit:]]", .path = "Z", .expected = true },
        .{ .pattern = "[^[:digit:]]", .path = "7", .expected = false },
        .{ .pattern = "[[:space:]]", .path = "\n", .expected = true },
        .{ .pattern = "[[:blank:]]", .path = "\n", .expected = false },
        .{ .pattern = "[[:alnum:]]", .path = "_", .expected = false },
        .{ .pattern = "[[:cntrl:]]", .path = "\x7f", .expected = true },
        .{ .pattern = "[[:graph:]]", .path = " ", .expected = false },
        .{ .pattern = "[[:print:]]", .path = " ", .expected = true },
        .{ .pattern = "[[:punct:]]", .path = "_", .expected = true },
        .{ .pattern = "[[:xdigit:]]", .path = "F", .expected = true },
        .{ .pattern = "[[:alpha:]]", .path = "é", .expected = false },
        .{ .pattern = "[[:bogus:]]", .path = "[", .expected = true },
    }) |case| try std.testing.expectEqual(case.expected, matches(case.pattern, case.path));
}

test "UTF8 question marks and class members use bytes with scalar range validation" {
    try std.testing.expect(!matches("?", "é"));
    try std.testing.expect(matches("??", "é"));
    try std.testing.expect(matches("???", "猫"));
    try std.testing.expect(!matches("[é]", "é"));
    try std.testing.expect(matches("[é][é]", "é"));
    try std.testing.expect(matches("[α-γ][α-γ]", "β"));
    try std.testing.expect(matches("[α-γ]", "\xce"));
    try std.testing.expectError(error.InvalidPattern, validate("[γ-α]"));
    try std.testing.expect(!matches("[é]*", "/é"));
    try std.testing.expect(matches("[\\]]", "\\]"));
    try std.testing.expect(!matches("[\\]]", "]"));
    try std.testing.expect(matches("[\\-]", "-"));
    try std.testing.expect(matches("[\\-]", "\\"));
}

test "case options fold ASCII literals ranges and POSIX classes" {
    try std.testing.expect(try matchesWithOptions("{SRC,LIB}/**/*.ZIG", "lib/main.zig", .{ .case_insensitive = true }));
    try std.testing.expect(try matchesWithOptions("[A-Z]", "m", .{ .case_insensitive = true }));
    try std.testing.expect(try matchesWithOptions("[A-z]", "_", .{ .case_insensitive = true }));
    try std.testing.expect(try matchesWithOptions("[[:upper:]]", "m", .{ .case_insensitive = true }));
    try std.testing.expect(!(try matchesWithOptions("É", "é", .{ .case_insensitive = true })));
}

test "brace syntax and expansion limits are checked before matching" {
    for ([_][]const u8{ "{foo", "foo}", "{foo,{bar}", "foo{bar}}", "{bad\\" }) |pattern| {
        try std.testing.expectError(error.InvalidPattern, validate(pattern));
        try std.testing.expectError(error.InvalidPattern, matchesWithOptions(pattern, "anything", .{}));
    }
    try std.testing.expectError(error.InvalidPattern, validateOptions("[", .{ .allow_unclosed_class = false }));
    try validate("[");
    const too_many_variants = "{a,b}" ** 13;
    try std.testing.expectError(error.PatternTooLarge, validate(too_many_variants));
    const too_many_groups = "{a}" ** 33;
    try std.testing.expectError(error.PatternTooLarge, validate(too_many_groups));
    const too_deep = "{" ** 33 ++ "a" ++ "}" ** 33;
    try std.testing.expectError(error.PatternTooLarge, validate(too_deep));
    const long_literal = "x" ** 4097;
    try validate(long_literal);
    try std.testing.expect(matches(long_literal, long_literal));
    try std.testing.expectError(error.PatternTooLarge, validate("{" ++ long_literal ++ "}"));
}
