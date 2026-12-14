//! Bounded, allocation-free brace expansion over borrowed pattern slices.
//! The slice composition follows fsz's glob matcher; wildcard matching stays
//! in zgrep's existing component matcher.
const std = @import("std");
const classes = @import("glob_classes.zig");
pub const Error = classes.Error || error{PatternTooLarge};
pub const max_pattern_bytes = 4096;
pub const max_groups = 32;
pub const max_depth = 32;
pub const max_variants = 4096;
const max_parts = max_groups * 2 + 1;

const Metrics = struct { variants: usize = 1, emits: bool = false };
const Measure = struct { groups: usize = 0 };

pub fn validate(pattern: []const u8, allow_unclosed_class: bool, empty_alternates: bool) Error!void {
    if (pattern.len > max_pattern_bytes) return error.PatternTooLarge;
    var at: usize = 0;
    var measure: Measure = .{};
    _ = try measurePart(pattern, &at, 0, &measure, allow_unclosed_class, empty_alternates);
    if (at != pattern.len) return error.InvalidPattern;
}

fn measurePart(pattern: []const u8, at: *usize, depth: usize, measure: *Measure, allow_unclosed: bool, empty_alternates: bool) Error!Metrics {
    var result: Metrics = .{};
    while (at.* < pattern.len) {
        switch (pattern[at.*]) {
            '}', ',' => {
                if (depth != 0) return result;
                if (pattern[at.*] == '}') return error.InvalidPattern;
            },
            '\\' => {
                if (at.* + 1 == pattern.len) return error.InvalidPattern;
                at.* += 2;
                result.emits = true;
                continue;
            },
            '[' => {
                if (try classes.scan(pattern, at.*, 0, false)) |class| {
                    at.* = class.next;
                    result.emits = true;
                    continue;
                }
                if (!allow_unclosed) return error.InvalidPattern;
            },
            '{' => {
                if (depth == max_depth or measure.groups == max_groups) return error.PatternTooLarge;
                measure.groups += 1;
                at.* += 1;
                var sum: usize = 0;
                var emits = false;
                while (true) {
                    const branch = try measurePart(pattern, at, depth + 1, measure, allow_unclosed, empty_alternates);
                    if (branch.emits or empty_alternates) {
                        if (branch.variants > max_variants - sum) return error.PatternTooLarge;
                        sum += branch.variants;
                    }
                    emits = emits or branch.emits;
                    if (at.* == pattern.len) return error.InvalidPattern;
                    const separator = pattern[at.*];
                    at.* += 1;
                    if (separator == '}') break;
                }
                sum = @max(sum, 1);
                if (result.variants > max_variants / sum) return error.PatternTooLarge;
                result.variants *= sum;
                result.emits = result.emits or emits;
                continue;
            },
            else => {},
        }
        result.emits = true;
        at.* += 1;
    }
    if (depth != 0) return error.InvalidPattern;
    return result;
}

pub fn contains(pattern: []const u8) bool {
    if (std.mem.indexOfScalar(u8, pattern, '{') == null) return false;
    var at: usize = 0;
    while (at < pattern.len) {
        if (pattern[at] == '\\') {
            at += 2;
            continue;
        }
        if (pattern[at] == '[') {
            if (classes.scan(pattern, at, 0, false) catch null) |class| {
                at = class.next;
                continue;
            }
        }
        if (pattern[at] == '{') return true;
        at += 1;
    }
    return false;
}

pub const MatchFn = *const fn ([]const u8, []const u8, bool) bool;
pub fn matches(pattern: []const u8, path: []const u8, insensitive: bool, allow_unclosed: bool, empty_alternates: bool, match_fn: MatchFn) Error!bool {
    var buffer: [max_pattern_bytes]u8 = undefined;
    return matchParts(&.{pattern}, path, insensitive, allow_unclosed, empty_alternates, match_fn, &buffer);
}

fn matchParts(parts: []const []const u8, path: []const u8, insensitive: bool, allow_unclosed: bool, empty_alternates: bool, match_fn: MatchFn, buffer: *[max_pattern_bytes]u8) Error!bool {
    for (parts, 0..) |part, part_index| {
        const open = firstBrace(part) orelse continue;
        const close = groupEnd(part, open);
        var begin = open + 1;
        var selected = false;
        while (true) {
            const end = branchEnd(part, begin, close);
            const branch = part[begin..end];
            var at: usize = 0;
            var measure: Measure = .{};
            const metric = try measurePart(branch, &at, 0, &measure, allow_unclosed, empty_alternates);
            if (metric.emits or empty_alternates) {
                selected = true;
                if (try matchBranch(parts, part_index, open, close, branch, path, insensitive, allow_unclosed, empty_alternates, match_fn, buffer)) return true;
            }
            if (end == close) break;
            begin = end + 1;
        }
        if (!selected) return matchBranch(parts, part_index, open, close, "", path, insensitive, allow_unclosed, empty_alternates, match_fn, buffer);
        return false;
    }
    var length: usize = 0;
    for (parts) |part| {
        if (part.len > buffer.len - length) return error.PatternTooLarge;
        @memcpy(buffer[length..][0..part.len], part);
        length += part.len;
    }
    return match_fn(buffer[0..length], path, insensitive);
}

fn matchBranch(parts: []const []const u8, index: usize, open: usize, close: usize, branch: []const u8, path: []const u8, insensitive: bool, allow_unclosed: bool, empty_alternates: bool, match_fn: MatchFn, buffer: *[max_pattern_bytes]u8) Error!bool {
    var next: [max_parts][]const u8 = undefined;
    var count: usize = 0;
    for (parts[0..index]) |part| {
        if (count == next.len) return error.PatternTooLarge;
        next[count] = part;
        count += 1;
    }
    for ([_][]const u8{ parts[index][0..open], branch, parts[index][close + 1 ..] }) |part| {
        if (part.len == 0) continue;
        if (count == next.len) return error.PatternTooLarge;
        next[count] = part;
        count += 1;
    }
    for (parts[index + 1 ..]) |part| {
        if (count == next.len) return error.PatternTooLarge;
        next[count] = part;
        count += 1;
    }
    return matchParts(next[0..count], path, insensitive, allow_unclosed, empty_alternates, match_fn, buffer);
}

fn firstBrace(pattern: []const u8) ?usize {
    var at: usize = 0;
    while (at < pattern.len) {
        if (pattern[at] == '\\') {
            at += 2;
            continue;
        }
        if (pattern[at] == '[') {
            if (classes.scan(pattern, at, 0, false) catch null) |class| {
                at = class.next;
                continue;
            }
        }
        if (pattern[at] == '{') return at;
        at += 1;
    }
    return null;
}

fn groupEnd(pattern: []const u8, open: usize) usize {
    var depth: usize = 1;
    var at = open + 1;
    while (at < pattern.len) {
        if (pattern[at] == '\\') {
            at += 2;
            continue;
        }
        if (pattern[at] == '[') {
            if (classes.scan(pattern, at, 0, false) catch null) |class| {
                at = class.next;
                continue;
            }
        }
        if (pattern[at] == '{') depth += 1;
        if (pattern[at] == '}') {
            depth -= 1;
            if (depth == 0) return at;
        }
        at += 1;
    }
    unreachable; // validated before expansion
}

fn branchEnd(pattern: []const u8, begin: usize, close: usize) usize {
    var at = begin;
    while (at < close) {
        if (pattern[at] == '\\') {
            at += 2;
            continue;
        }
        if (pattern[at] == '[') {
            if (classes.scan(pattern, at, 0, false) catch null) |class| {
                at = class.next;
                continue;
            }
        }
        if (pattern[at] == '{') {
            at = groupEnd(pattern, at) + 1;
            continue;
        }
        if (pattern[at] == ',') return at;
        at += 1;
    }
    return close;
}
