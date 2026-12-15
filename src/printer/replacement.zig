//! Ripgrep replacement templates and reusable transformed output regions.
//! Captures are consumed immediately; returned output views borrow this module's
//! reusable storage and remain valid until its next expansion/render or deinit.
const std = @import("std");
const matcher_mod = @import("../matcher.zig");
const Matcher = matcher_mod.Matcher;
const CaptureMatch = matcher_mod.CaptureMatch;
const Span = matcher_mod.Span;
const matches = @import("matches.zig");
const Event = @import("../search/types.zig").Event;

pub const Replacement = struct {
    allocator: std.mem.Allocator,
    template: []u8,
    tokens: []Token,
    expanded: std.Io.Writer.Allocating,

    const Token = union(enum) { literal: []const u8, number: u32, named: []const u8 };

    /// Copy and tokenize arbitrary template bytes. Malformed references remain
    /// literal; unknown references are resolved to empty text during expansion.
    pub fn init(allocator: std.mem.Allocator, template: []const u8) !Replacement {
        const owned = try allocator.dupe(u8, template);
        errdefer allocator.free(owned);
        var tokens: std.ArrayList(Token) = .empty;
        defer tokens.deinit(allocator);
        var i: usize = 0;
        var literal: usize = 0;
        while (i < owned.len) {
            if (owned[i] != '$') {
                i += 1;
                continue;
            }
            if (i + 1 < owned.len and owned[i + 1] == '$') {
                if (literal < i) try tokens.append(allocator, .{ .literal = owned[literal..i] });
                try tokens.append(allocator, .{ .literal = owned[i .. i + 1] });
                i += 2;
                literal = i;
                continue;
            }
            const reference = parseReference(owned, i) orelse {
                i += 1;
                continue;
            };
            if (literal < i) try tokens.append(allocator, .{ .literal = owned[literal..i] });
            const number: ?u32 = if (allDigits(reference.name)) std.fmt.parseInt(u32, reference.name, 10) catch null else null;
            try tokens.append(allocator, if (number) |value| .{ .number = value } else .{ .named = reference.name });
            i = reference.end;
            literal = i;
        }
        if (literal < owned.len) try tokens.append(allocator, .{ .literal = owned[literal..] });
        return .{ .allocator = allocator, .template = owned, .tokens = try tokens.toOwnedSlice(allocator), .expanded = .init(allocator) };
    }

    pub fn deinit(self: *Replacement) void {
        self.expanded.deinit();
        self.allocator.free(self.tokens);
        self.allocator.free(self.template);
        self.* = undefined;
    }

    /// Append directly to the caller's writer without retaining capture views.
    /// This method propagates the writer's error without translating it.
    pub fn appendExpanded(self: *const Replacement, writer: *std.Io.Writer, match: CaptureMatch) !void {
        for (self.tokens) |token| {
            switch (token) {
                .literal => |bytes| try writer.writeAll(bytes),
                .number => |number| if (match.group(@as(usize, number))) |bytes| try writer.writeAll(bytes),
                .named => |name| if (match.namedGroup(name)) |bytes| try writer.writeAll(bytes),
            }
        }
    }

    /// Expand into reusable owned storage. Borrowed output remains valid until
    /// the next expand/deinit; appendExpanded does not invalidate this buffer.
    pub fn expand(self: *Replacement, match: CaptureMatch) ![]const u8 {
        self.expanded.clearRetainingCapacity();
        errdefer self.expanded.clearRetainingCapacity();
        self.appendExpanded(&self.expanded.writer, match) catch return error.OutOfMemory;
        return self.expanded.written();
    }
};

const Reference = struct { name: []const u8, end: usize };

fn parseReference(template: []const u8, dollar: usize) ?Reference {
    if (dollar + 1 >= template.len) return null;
    const braced = template[dollar + 1] == '{';
    const start = dollar + if (braced) @as(usize, 2) else @as(usize, 1);
    var end = start;
    while (end < template.len and referenceByte(template[end])) end += 1;
    if (start == end) return null;
    if (braced and (end == template.len or template[end] != '}')) return null;
    return .{ .name = template[start..end], .end = end + @as(usize, @intFromBool(braced)) };
}

fn referenceByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

fn allDigits(bytes: []const u8) bool {
    for (bytes) |byte| if (!std.ascii.isDigit(byte)) return false;
    return bytes.len > 0;
}

pub const View = struct {
    bytes: []const u8,
    /// Replacement spans relative to transformed bytes, including empty spans.
    spans: []const Span,
    /// Original match spans into the complete source input passed to rendering.
    original_spans: []const Span,
    source_offset: usize,
};

pub const Replacer = struct {
    allocator: std.mem.Allocator,
    replacement: Replacement,
    terminator: u8 = '\n',
    crlf: bool = false,
    buffer: std.Io.Writer.Allocating,
    transformed: std.ArrayList(Span) = .empty,
    original: std.ArrayList(Span) = .empty,

    pub fn init(allocator: std.mem.Allocator, template: []const u8) !Replacer {
        return .{ .allocator = allocator, .replacement = try Replacement.init(allocator, template), .buffer = .init(allocator) };
    }

    pub fn deinit(self: *Replacer) void {
        self.replacement.deinit();
        self.buffer.deinit();
        self.transformed.deinit(self.allocator);
        self.original.deinit(self.allocator);
        self.* = undefined;
    }

    /// Render a whole line/group, preserving its original terminator bytes.
    /// Single-line matching strips its terminator; multi-line matching retains
    /// full context. Physical EOF empty matches are omitted. Output is borrowed
    /// until the next render/deinit, and source input must not alias that output.
    pub fn render(self: *Replacer, matcher: *Matcher, input: []const u8, terminated: bool) !View {
        if (matcher.options.multiline) return self.renderRange(matcher, input, 0, input.len, false);
        return self.renderLine(matcher, input, terminated);
    }

    /// Render a line using the single-line matching context even when the
    /// matcher permits newlines but proves it cannot consume the terminator.
    pub fn renderLine(self: *Replacer, matcher: *Matcher, input: []const u8, terminated: bool) !View {
        const end = matches.contentEnd(input, self.terminator, self.crlf, terminated);
        var iterator = matches.Iterator.init(matcher, input, self.terminator, self.crlf, terminated);
        return self.renderIterator(&iterator, input, 0, end, input[end..]);
    }

    /// Preserve a borrowed event's preceding matching context while rendering
    /// only this source line. Original spans retain prefix coordinates, with
    /// source_offset identifying the beginning of the emitted line.
    pub fn renderEvent(self: *Replacer, matcher: *Matcher, event: Event) !View {
        var iterator = matches.Iterator.initEvent(matcher, event, self.terminator, self.crlf);
        const end = iterator.end - iterator.source_start;
        return self.renderIterator(&iterator, iterator.input, iterator.source_start, iterator.end, event.bytes[end..]);
    }

    /// Range bounds must cover every accepted consuming match. Cross-boundary
    /// matches return InvalidMatchRange rather than being clipped. Capture
    /// offsets remain absolute in full_input; transformed spans are view-local.
    pub fn renderRange(self: *Replacer, matcher: *Matcher, full_input: []const u8, start: usize, end: usize, allow_empty_end: bool) !View {
        self.clear();
        if (start > end or end > full_input.len) return error.InvalidMatchRange;
        var iterator = matches.Iterator.initRange(matcher, full_input, start, end, allow_empty_end);
        return self.renderIterator(&iterator, full_input, start, end, "");
    }

    fn clear(self: *Replacer) void {
        self.buffer.clearRetainingCapacity();
        self.transformed.clearRetainingCapacity();
        self.original.clearRetainingCapacity();
    }

    fn renderIterator(self: *Replacer, iterator: *matches.Iterator, input: []const u8, start: usize, end: usize, suffix: []const u8) !View {
        self.clear();
        errdefer self.clear();
        var copied = start;
        while (try iterator.next()) |match| {
            if (match.span.start < copied or match.span.end > end) return error.InvalidMatchRange;
            self.buffer.writer.writeAll(input[copied..match.span.start]) catch return error.OutOfMemory;
            const transformed_start = self.buffer.written().len;
            self.replacement.appendExpanded(&self.buffer.writer, match) catch return error.OutOfMemory;
            try self.transformed.append(self.allocator, .{ .start = transformed_start, .end = self.buffer.written().len });
            try self.original.append(self.allocator, match.span);
            copied = match.span.end;
        }
        self.buffer.writer.writeAll(input[copied..end]) catch return error.OutOfMemory;
        self.buffer.writer.writeAll(suffix) catch return error.OutOfMemory;
        return .{ .bytes = self.buffer.written(), .spans = self.transformed.items, .original_spans = self.original.items, .source_offset = start };
    }
};

test "replacement grammar uses maximal ASCII references and literal malformed syntax" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"(?<name>a)(b)?"}, .{});
    defer matcher.deinit();
    const match = (try matcher.findCaptures("ab", 0)).?;
    const cases = [_]struct { template: []const u8, expected: []const u8 }{
        .{ .template = "$0|$1|$2|$name|${name}", .expected = "ab|a|b|a|a" },
        .{ .template = "$$|$$$1|${1}x|$1x", .expected = "$|$a|ax|" },
        .{ .template = "$01|$99|${missing}|$4294967296|$1_2", .expected = "a||||" },
        .{ .template = "$0_1|$4294967295", .expected = "|" },
        .{ .template = "$é|${é}", .expected = "$é|${é}" },
        .{ .template = "${1|${}|$-|$&|$<name>|$", .expected = "${1|${}|$-|$&|$<name>|$" },
        .{ .template = "\\1|\\$1|\\U$1\\E", .expected = "\\1|\\a|\\Ua\\E" },
        .{ .template = "\xff$1\xfe", .expected = "\xffa\xfe" },
    };
    for (cases) |case| {
        var replacement = try Replacement.init(std.testing.allocator, case.template);
        defer replacement.deinit();
        try std.testing.expectEqualStrings(case.expected, try replacement.expand(match));
    }
}

test "replacement owns template bytes and reuses expansion for absent captures" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"(a)(b)?"}, .{});
    defer matcher.deinit();
    var template = [_]u8{ '$', '1', '/', '$', '2' };
    var replacement = try Replacement.init(std.testing.allocator, &template);
    defer replacement.deinit();
    @memset(&template, 'z');
    try std.testing.expectEqualStrings("a/b", try replacement.expand((try matcher.findCaptures("ab a", 0)).?));
    try std.testing.expectEqualStrings("a/", try replacement.expand((try matcher.findCaptures("ab a", 3)).?));
    var fixed: [1]u8 = undefined;
    var writer = std.Io.Writer.fixed(&fixed);
    try std.testing.expectError(error.WriteFailed, replacement.appendExpanded(&writer, (try matcher.findCaptures("ab", 0)).?));
}

test "replacement preserves invalid source bytes referenced through captures" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"(.)"}, .{ .unicode = false });
    defer matcher.deinit();
    var replacement = try Replacement.init(std.testing.allocator, "<$0/$1>");
    defer replacement.deinit();
    try std.testing.expectEqualStrings("<\xff/\xff>", try replacement.expand((try matcher.findCaptures("pre\xff tail", 3)).?));
}

test "replacement resolves global captures across patterns and literal group zero" {
    var matcher = try Matcher.init(std.testing.allocator, &.{ "(alpha)", "(beta)" }, .{});
    defer matcher.deinit();
    var replacer = try Replacer.init(std.testing.allocator, "$1/$2");
    defer replacer.deinit();
    try std.testing.expectEqualStrings("alpha/ /beta\n", (try replacer.render(&matcher, "alpha beta\n", true)).bytes);
    var literal = try Matcher.init(std.testing.allocator, &.{"alpha"}, .{ .fixed_strings = true });
    defer literal.deinit();
    var replacement = try Replacement.init(std.testing.allocator, "$0/$1");
    defer replacement.deinit();
    try std.testing.expectEqualStrings("alpha/", try replacement.expand((try literal.findCaptures("alpha", 0)).?));
}

test "replacer tracks original and changed-length spans and preserves CRLF" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"alpha"}, .{});
    defer matcher.deinit();
    var replacer = try Replacer.init(std.testing.allocator, "X");
    defer replacer.deinit();
    const view = try replacer.render(&matcher, "zz alpha xx alpha\r\n", true);
    try std.testing.expectEqualStrings("zz X xx X\r\n", view.bytes);
    try std.testing.expectEqualSlices(Span, &.{ .{ .start = 3, .end = 4 }, .{ .start = 8, .end = 9 } }, view.spans);
    try std.testing.expectEqualSlices(Span, &.{ .{ .start = 3, .end = 8 }, .{ .start = 12, .end = 17 } }, view.original_spans);
    const reuse = try replacer.render(&matcher, "beta\n", true);
    try std.testing.expectEqualStrings("beta\n", reuse.bytes);
    try std.testing.expectEqual(@as(usize, 0), reuse.spans.len);
    var longer = try Replacer.init(std.testing.allocator, "LONGER");
    defer longer.deinit();
    const grown = try longer.render(&matcher, "zz alpha xx alpha\n", true);
    try std.testing.expectEqual(Span{ .start = 13, .end = 19 }, grown.spans[1]);
}

test "replacer event rendering preserves prefix captures and original EOF filtering" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"\\A|(bar)$"}, .{});
    defer matcher.deinit();
    const input = "foo\nbar\nfollowing\n";
    var replacer = try Replacer.init(std.testing.allocator, "<$1>");
    defer replacer.deinit();
    const view = try replacer.renderEvent(&matcher, .{ .kind = .match, .bytes = input[4..8], .matching = .{ .buffer = input, .start = 4 } });
    try std.testing.expectEqualStrings("<bar>\n", view.bytes);
    try std.testing.expectEqual(@as(usize, 4), view.source_offset);
    try std.testing.expectEqualSlices(Span, &.{.{ .start = 4, .end = 7 }}, view.original_spans);
    try std.testing.expectEqualSlices(Span, &.{.{ .start = 0, .end = 5 }}, view.spans);
    var anchor = try Matcher.init(std.testing.allocator, &.{"\\A|\\z"}, .{});
    defer anchor.deinit();
    const eof_input = "head\ntail";
    const eof = try replacer.renderEvent(&anchor, .{ .kind = .match, .bytes = eof_input[5..], .matching = .{ .buffer = eof_input, .start = 5 } });
    try std.testing.expectEqualStrings("tail", eof.bytes);
    try std.testing.expectEqual(@as(usize, 0), eof.spans.len);
    replacer.crlf = true;
    const crlf_input = "head\nab\r";
    try std.testing.expectEqualStrings("ab\r", (try replacer.renderEvent(&anchor, .{ .kind = .match, .bytes = crlf_input[5..], .matching = .{ .buffer = crlf_input, .start = 5 } })).bytes);
}

test "replacer handles empty templates and terminated versus physical EOF matches" {
    var matcher = try Matcher.init(std.testing.allocator, &.{""}, .{});
    defer matcher.deinit();
    var replacer = try Replacer.init(std.testing.allocator, "X");
    defer replacer.deinit();
    try std.testing.expectEqualStrings("XaXbX\n", (try replacer.render(&matcher, "ab\n", true)).bytes);
    try std.testing.expectEqualStrings("XaXb", (try replacer.render(&matcher, "ab", false)).bytes);
    try std.testing.expectEqualStrings("", (try replacer.render(&matcher, "", false)).bytes);
    var consuming = try Matcher.init(std.testing.allocator, &.{"ab"}, .{});
    defer consuming.deinit();
    var empty = try Replacer.init(std.testing.allocator, "");
    defer empty.deinit();
    const view = try empty.render(&consuming, "ab\n", true);
    try std.testing.expectEqualStrings("\n", view.bytes);
    try std.testing.expectEqual(Span{ .start = 0, .end = 0 }, view.spans[0]);
    var anchor = try Matcher.init(std.testing.allocator, &.{"$"}, .{});
    defer anchor.deinit();
    const eof = try replacer.render(&anchor, "ab", false);
    try std.testing.expectEqualStrings("ab", eof.bytes);
    try std.testing.expectEqual(@as(usize, 0), eof.spans.len);
}

test "range rendering retains multiline captures and reports crossing bounds" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"(aaa\\nbbb)"}, .{ .multiline = true });
    defer matcher.deinit();
    const input = "head\naaa\nbbb\ntail\n";
    var replacer = try Replacer.init(std.testing.allocator, "X\nY");
    defer replacer.deinit();
    const view = try replacer.renderRange(&matcher, input, 5, 13, false);
    try std.testing.expectEqualStrings("X\nY\n", view.bytes);
    try std.testing.expectEqual(@as(usize, 5), view.source_offset);
    try std.testing.expectEqual(Span{ .start = 5, .end = 12 }, view.original_spans[0]);
    try std.testing.expectEqual(Span{ .start = 0, .end = 3 }, view.spans[0]);
    const capture = (try matcher.findCaptures(input, 5)).?;
    try std.testing.expectEqualStrings(input, capture.input);
    try std.testing.expectEqual(Span{ .start = 5, .end = 12 }, capture.span);
    try std.testing.expectEqualStrings("aaa\nbbb", capture.group(1).?);
    var captured = try Replacer.init(std.testing.allocator, "<$1>");
    defer captured.deinit();
    try std.testing.expectEqualStrings("<aaa\nbbb>\n", (try captured.renderRange(&matcher, input, 5, 13, false)).bytes);
    var crossing = try Matcher.init(std.testing.allocator, &.{"aaa\nbbb\ntail"}, .{ .multiline = true });
    defer crossing.deinit();
    try std.testing.expectError(error.InvalidMatchRange, replacer.renderRange(&crossing, input, 5, 13, false));
    try std.testing.expectEqual(@as(usize, 0), replacer.buffer.written().len);
    try std.testing.expectEqual(@as(usize, 0), replacer.original.items.len);
    try std.testing.expectEqualStrings("X\nY\n", (try replacer.renderRange(&crossing, input, 5, input.len, false)).bytes);
}

fn renderAllocationScenario(allocator: std.mem.Allocator, matcher: *Matcher) !void {
    var replacer = try Replacer.init(allocator, "long-$0");
    defer replacer.deinit();
    const view = replacer.render(matcher, "alpha alpha\n", true) catch |err| {
        try std.testing.expectEqual(@as(usize, 0), replacer.buffer.written().len);
        try std.testing.expectEqual(@as(usize, 0), replacer.transformed.items.len);
        try std.testing.expectEqual(@as(usize, 0), replacer.original.items.len);
        return err;
    };
    try std.testing.expectEqualStrings("long-alpha long-alpha\n", view.bytes);
    try std.testing.expectEqual(@as(usize, 2), view.spans.len);
}

fn expandAllocationScenario(allocator: std.mem.Allocator, match: CaptureMatch) !void {
    var replacement = try Replacement.init(allocator, "long-$0-$1-$missing");
    defer replacement.deinit();
    const bytes = replacement.expand(match) catch |err| {
        try std.testing.expectEqual(@as(usize, 0), replacement.expanded.written().len);
        return err;
    };
    try std.testing.expectEqualStrings("long-alpha--", bytes);
}

test "replacement buffers release every allocation and reset failed renders" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"alpha"}, .{});
    defer matcher.deinit();
    try std.testing.checkAllAllocationFailures(std.testing.allocator, renderAllocationScenario, .{&matcher});
    const match = (try matcher.findCaptures("alpha", 0)).?;
    try std.testing.checkAllAllocationFailures(std.testing.allocator, expandAllocationScenario, .{match});
}
