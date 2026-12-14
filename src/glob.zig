//! Allocation-free, case-sensitive glob matching on slash-separated byte paths.
//! `*`, `?`, and bracket classes stay within a component. A component exactly
//! equal to `**` can consume any number of components. Backslash escapes the
//! next byte outside bracket classes; unmatched `[` is a literal, like ripgrep.
const std = @import("std");

pub const Error = error{InvalidPattern};

/// Check errors before retaining a pattern. An unclosed class is a literal.
pub fn validate(pattern: []const u8) Error!void {
    var i: usize = 0;
    while (i < pattern.len) {
        switch (pattern[i]) {
            '\\' => {
                if (i + 1 == pattern.len) return error.InvalidPattern;
                i += 2;
            },
            '[' => {
                if (try scanClass(pattern, i, 0)) |class| {
                    i = class.next;
                } else i += 1;
            },
            else => i += 1,
        }
    }
}

/// Match an entire path. Neither input is normalized or retained. Malformed
/// patterns return false; use `validate` when a diagnostic is needed.
pub fn matches(pattern: []const u8, path: []const u8) bool {
    validate(pattern) catch return false;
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
                if (matchesComponent(component.bytes, candidate.bytes)) {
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

fn matchesComponent(pattern: []const u8, text: []const u8) bool {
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
                    break :blk pattern[p + 1] == text[t];
                },
                '[' => blk: {
                    if (scanClass(pattern, p, text[t]) catch return false) |class| {
                        next = class.next;
                        break :blk class.matched;
                    }
                    break :blk text[t] == '[';
                },
                else => pattern[p] == text[t],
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

const Class = struct { next: usize, matched: bool };
const Range = struct { low: u8, high: u8 };

fn inRange(byte: u8, range: Range) bool {
    return byte >= range.low and byte <= range.high;
}

fn scanClass(pattern: []const u8, start: usize, byte: u8) Error!?Class {
    var i = start + 1;
    var negated = false;
    if (i < pattern.len and (pattern[i] == '!' or pattern[i] == '^')) {
        negated = true;
        i += 1;
    }
    var first = true;
    var pending: ?Range = null;
    var in_range = false;
    var member = false;
    while (i < pattern.len) : (i += 1) {
        const c = pattern[i];
        if (c == ']' and !first) {
            if (pending) |range| member = member or inRange(byte, range);
            if (in_range) member = member or byte == '-';
            return .{ .next = i + 1, .matched = byte != '/' and (member != negated) };
        }
        if (c == '-' and !first) {
            if (in_range) {
                pending.?.high = '-';
                if (pending.?.low > pending.?.high) return error.InvalidPattern;
                in_range = false;
            } else in_range = true;
        } else if (in_range) {
            pending.?.high = c;
            if (pending.?.low > c) return error.InvalidPattern;
            in_range = false;
        } else {
            if (pending) |range| member = member or inRange(byte, range);
            pending = .{ .low = c, .high = c };
        }
        first = false;
    }
    return null;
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
