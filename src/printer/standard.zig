const std = @import("std");
const Matcher = @import("../matcher.zig").Matcher;
const Span = @import("../matcher.zig").Span;
const search = @import("../search/types.zig");
const Event = search.Event;
const SearchOptions = search.Options;
const Replacer = @import("replacement.zig").Replacer;
const View = @import("replacement.zig").View;
const Iterator = @import("matches.zig").Iterator;
pub const Options = struct {
    search: SearchOptions = .{},
    line_number: bool = false,
    byte_offset: bool = false,
    column: bool = false,
    only_matching: bool = false,
    null_filename: bool = false,
    statistics: bool = false,
    context_separator: ?[]const u8 = "--",
};

pub const Printer = struct {
    writer: *std.Io.Writer,
    options: Options,
    path: []const u8,
    filename: bool,
    matcher: *Matcher,
    inter_file_break: bool = false,
    emitted: bool = false,
    input: []const u8 = "",
    replacer: ?*Replacer = null,
    last_replacement_group: ?search.GroupRange = null,
    last_statistics_group: ?search.GroupRange = null,
    last_only_group: ?search.GroupRange = null,
    matched_lines: u64 = 0,
    matches: u64 = 0,
    match_count: u64 = 0,
    binary_offset: ?u64 = null,
    binary_policy: @FieldType(SearchOptions, "binary") = .quit,

    pub fn emit(context: ?*anyopaque, source_event: Event) !bool {
        const self: *Printer = @ptrCast(@alignCast(context.?));
        const event = source_event;
        if (event.kind == .binary) {
            self.binary_offset = event.byte_offset;
            return true;
        }
        if (event.kind == .match and !self.options.search.invert and self.replacer != null) {
            if (event.group) |group| {
                if (self.last_replacement_group) |previous| {
                    if (group.start >= previous.start and group.start < previous.end) return true;
                }
            }
        }
        if (event.kind == .match) self.match_count += 1;
        if (event.kind == .match and self.options.statistics) {
            self.matched_lines += if (event.group != null and self.replacer != null and !self.options.search.invert)
                lineCount(self.input[@intCast(event.group.?.start)..@intCast(event.group.?.end)], self.options.search.terminator)
            else
                1;
            if (!self.options.search.invert) try self.countMatches(event);
        }
        if (self.binary_offset != null) return event.kind == .context_break;
        if (event.kind == .context_break) {
            if (self.options.search.before_context > 0 or self.options.search.after_context > 0) {
                if (self.options.context_separator) |context_separator| {
                    try self.writer.writeAll(context_separator);
                    try self.lineTerminator();
                }
            }
            return true;
        }
        const separator: u8 = if (event.kind == .match) ':' else '-';
        if (!self.emitted and self.inter_file_break) {
            if (self.options.context_separator) |context_separator| {
                try self.writer.writeAll(context_separator);
                try self.lineTerminator();
            }
        }
        if (self.replacer) |replacer| {
            if ((event.kind == .match and !self.options.search.invert) or (event.kind == .context and self.options.search.invert)) {
                try self.replaced(event, replacer, separator);
                return true;
            }
        }
        if (self.onlyMatching(event)) {
            if (self.multiLine() and event.kind == .match) {
                try self.multilineOnlyMatching(event);
                return true;
            }
            var iterator = Iterator.initEvent(self.matcher, event, self.options.search.terminator, self.options.search.crlf);
            var printed = false;
            while (try iterator.next()) |match| {
                const span = iterator.localSpan(match.span);
                try self.prefix(event, separator, span.start);
                try self.writer.writeAll(event.bytes[span.start..span.end]);
                try self.lineTerminator();
                printed = true;
            }
            if (printed) return true;
            var fallback = event;
            fallback.span = null;
            try self.writeSource(fallback, separator, 0);
            return true;
        }
        var report = event;
        if (self.options.column and event.kind == .match and !self.options.search.invert) {
            var iterator = Iterator.initEvent(self.matcher, event, self.options.search.terminator, self.options.search.crlf);
            report.span = if (try iterator.next()) |match| iterator.localSpan(match.span) else null;
            if (self.multiLine() and event.group != null) {
                const group = event.group.?;
                var full = Iterator.initRange(self.matcher, self.input, @intCast(group.start), @intCast(group.end), false);
                report.span = if (try full.next()) |match| .{ .start = match.span.start - @as(usize, @intCast(group.start)), .end = match.span.end - @as(usize, @intCast(group.start)) } else null;
            }
        }
        try self.writeSource(report, separator, if (report.span) |span| span.start else 0);
        return true;
    }

    fn writeSource(self: *Printer, event: Event, separator: u8, start: usize) !void {
        try self.prefix(event, separator, start);
        try self.writer.writeAll(event.bytes);
        if (event.bytes.len != 0) self.emitted = true;
        if (event.bytes.len == 0 or event.bytes[event.bytes.len - 1] != self.options.search.terminator) try self.lineTerminator();
    }

    fn prefix(self: *Printer, event: Event, separator: u8, match_start: usize) !void {
        if (self.filename) {
            try self.writer.writeAll(self.path);
            try self.writer.writeByte(if (self.options.null_filename) 0 else separator);
        }
        if (self.options.line_number) try self.writer.print("{d}{c}", .{ event.line_number, separator });
        if (self.options.column and event.span != null and (event.kind == .match or self.options.search.invert)) try self.writer.print("{d}{c}", .{ match_start + 1, separator });
        if (self.options.byte_offset) try self.writer.print("{d}{c}", .{ event.byte_offset + if (self.onlyMatching(event)) match_start else @as(usize, 0), separator });
        if (self.filename or self.options.line_number or self.options.byte_offset or
            (self.options.column and event.span != null and (event.kind == .match or self.options.search.invert))) self.emitted = true;
    }

    pub fn lineTerminator(self: *Printer) !void {
        if (self.options.search.crlf and self.options.search.terminator == '\n') try self.writer.writeByte('\r');
        try self.writer.writeByte(self.options.search.terminator);
        self.emitted = true;
    }

    pub fn finishBinary(self: *Printer, offset: ?u64) !void {
        const binary_offset = offset orelse return;
        if (self.match_count == 0) return;
        if (self.filename) {
            try self.writer.writeAll(self.path);
            try self.writer.writeAll(": ");
        }
        if (self.binary_policy == .quit) try self.writer.writeAll("WARNING: stopped searching binary file after match") else try self.writer.writeAll("binary file matches");
        try self.writer.print(" (found \"\\0\" byte around offset {d})\n", .{binary_offset});
        self.emitted = true;
    }

    fn multilineOnlyMatching(self: *Printer, event: Event) !void {
        const group = event.group orelse search.GroupRange{ .start = event.byte_offset, .end = event.byte_offset + event.bytes.len };
        if (self.last_only_group) |previous| {
            if (previous.start == group.start and previous.end == group.end) return;
        }
        self.last_only_group = group;
        var iterator = Iterator.initRange(self.matcher, self.input, @intCast(group.start), @intCast(group.end), false);
        var accepted = false;
        while (try iterator.next()) |match| {
            accepted = true;
            const span = match.span;
            if (span.start == span.end) continue;
            const line_start = if (std.mem.lastIndexOfScalar(u8, self.input[0..span.start], self.options.search.terminator)) |i| i + 1 else 0;
            var number = event.line_number;
            for (self.input[@intCast(group.start)..line_start]) |byte| {
                if (byte == self.options.search.terminator) number += 1;
            }
            // Rediscovery may consume past the sink's source group. The
            // reference prints only the portions of that match in the group.
            const match_end = @min(span.end, @as(usize, @intCast(group.end)));
            var offset = span.start;
            while (offset < match_end) {
                const term = std.mem.indexOfScalarPos(u8, self.input[0..match_end], offset, self.options.search.terminator);
                var end = if (term) |i| i else match_end;
                if (term != null and self.options.search.crlf and end > offset and self.input[end - 1] == '\r') end -= 1;
                const column = span.start - @as(usize, @intCast(group.start));
                if (end > offset) {
                    try self.prefix(.{ .kind = .match, .line_number = number, .byte_offset = group.start, .span = .{ .start = column, .end = column } }, ':', column);
                    try self.writer.writeAll(self.input[offset..end]);
                    try self.lineTerminator();
                }
                offset = if (term) |i| i + 1 else match_end;
                number += 1;
            }
        }
        if (!accepted) {
            var fallback = event;
            fallback.span = null;
            try self.writeSource(fallback, ':', 0);
        }
    }

    fn countMatches(self: *Printer, event: Event) !void {
        if (event.group) |group| {
            if (self.last_statistics_group) |previous| {
                if (previous.start == group.start and previous.end == group.end) return;
            }
            self.last_statistics_group = group;
            var iterator = Iterator.initRange(self.matcher, self.input, @intCast(group.start), @intCast(group.end), false);
            while (try iterator.next()) |_| self.matches += 1;
        } else {
            var iterator = Iterator.initEvent(self.matcher, event, self.options.search.terminator, self.options.search.crlf);
            while (try iterator.next()) |_| self.matches += 1;
        }
    }

    fn replaced(self: *Printer, event: Event, replacer: *Replacer, separator: u8) !void {
        var report = event;
        const view: View = if (self.multiLine() and event.kind == .match and event.group != null) blk: {
            const group = event.group.?;
            if (group.start > group.end or group.end > self.input.len) return error.InvalidMatchRange;
            self.last_replacement_group = group;
            report.byte_offset = group.start;
            break :blk try replacer.renderRange(self.matcher, self.input, @intCast(group.start), @intCast(group.end), false);
        } else try replacer.renderEvent(self.matcher, event);
        // Single-line printing keeps replacement LF bytes inside the same
        // source-line prelude. Only a true multiline strategy splits them.
        if (!self.multiLine() or event.kind == .context) {
            if (self.onlyMatching(event) and view.spans.len != 0) {
                for (view.spans) |span| {
                    try self.prefix(report, separator, span.start);
                    try self.writer.writeAll(view.bytes[span.start..span.end]);
                    try self.lineTerminator();
                }
            } else {
                if (view.spans.len == 0) report.span = null;
                try self.prefix(report, separator, if (view.spans.len != 0) view.spans[0].start else 0);
                try self.writer.writeAll(view.bytes);
                if (view.bytes.len != 0) self.emitted = true;
                if (!terminated(view.bytes, self.options.search.terminator)) try self.lineTerminator();
            }
            return;
        }
        if (self.onlyMatching(event) and view.spans.len != 0) {
            for (view.spans) |span| {
                if (span.start == span.end) continue;
                const start = if (std.mem.lastIndexOfScalar(u8, view.bytes[0..span.start], self.options.search.terminator)) |i| i + 1 else 0;
                var number = report.line_number;
                for (view.bytes[0..start]) |byte| {
                    if (byte == self.options.search.terminator) number += 1;
                }
                var offset = span.start;
                while (true) {
                    const term = std.mem.indexOfScalarPos(u8, view.bytes[0..span.end], offset, self.options.search.terminator);
                    var end = term orelse span.end;
                    if (term != null and self.options.search.crlf and end > offset and view.bytes[end - 1] == '\r') end -= 1;
                    const column = span.start;
                    var part = report;
                    part.line_number = number;
                    part.byte_offset = report.byte_offset;
                    part.span = .{ .start = column, .end = column };
                    // The reference steps over the transformed source lines
                    // and prints only nonempty intersections with a match.
                    if (end > offset) {
                        try self.prefix(part, separator, column);
                        try self.writer.writeAll(view.bytes[offset..end]);
                        try self.lineTerminator();
                    }
                    if (term == null or term.? + 1 >= span.end) break;
                    offset = term.? + 1;
                    number += 1;
                }
            }
            return;
        }
        var offset: usize = 0;
        var number = report.line_number;
        while (offset < view.bytes.len) {
            const term = std.mem.indexOfScalarPos(u8, view.bytes, offset, self.options.search.terminator);
            const end = if (term) |i| i + 1 else view.bytes.len;
            var part = report;
            part.line_number = number;
            part.byte_offset = report.byte_offset + offset;
            const column = if (view.spans.len != 0) view.spans[0].start else 0;
            const found = view.spans.len != 0;
            part.span = if (found) .{ .start = column, .end = column } else null;
            try self.prefix(part, separator, column);
            try self.writer.writeAll(view.bytes[offset..end]);
            self.emitted = true;
            if (term == null) try self.lineTerminator();
            offset = end;
            number += 1;
        }
        if (view.bytes.len == 0) {
            try self.prefix(report, separator, 0);
            try self.lineTerminator();
        }
    }

    fn multiLine(self: *const Printer) bool {
        return self.options.search.multiline and self.matcher.canMatchTerminator(self.options.search.terminator);
    }

    fn onlyMatching(self: *const Printer, event: Event) bool {
        return self.options.only_matching and ((event.kind == .match and !self.options.search.invert) or (event.kind == .context and self.options.search.invert));
    }
};

fn terminated(bytes: []const u8, term: u8) bool {
    return bytes.len > 0 and bytes[bytes.len - 1] == term;
}
fn lineCount(bytes: []const u8, term: u8) u64 {
    var count: u64 = 0;
    for (bytes) |byte| {
        if (byte == term) count += 1;
    }
    if (bytes.len > 0 and !terminated(bytes, term)) count += 1;
    return count;
}

fn expectPrinted(input: []const u8, patterns: []const []const u8, match_options: @import("../matcher.zig").Options, options: Options, template: ?[]const u8, expected: []const u8) !void {
    var matcher = try Matcher.init(std.testing.allocator, patterns, match_options);
    defer matcher.deinit();
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var replacer: ?Replacer = null;
    defer if (replacer) |*value| value.deinit();
    if (template) |bytes| replacer = try Replacer.init(std.testing.allocator, bytes);
    var printer = Printer{
        .writer = &output.writer,
        .matcher = &matcher,
        .options = options,
        .path = "a.txt",
        .filename = false,
        .input = input,
        .replacer = if (replacer) |*value| value else null,
    };
    _ = try @import("../searcher.zig").Searcher.init(std.testing.allocator, options.search).searchDecodedSlice(&matcher, input, .{ .context = &printer, .emit = Printer.emit });
    try std.testing.expectEqualStrings(expected, output.written());
}

test "standard single-line replacement LF keeps source prelude and transformed match offsets" {
    const options = Options{ .line_number = true, .byte_offset = true, .column = true };
    try expectPrinted("zz alpha xx alpha\nbeta\n", &.{"alpha"}, .{}, options, "X\nY", "1:4:0:zz X\nY xx X\nY\n");
    var only = options;
    only.only_matching = true;
    try expectPrinted("zz alpha xx alpha\nbeta\n", &.{"alpha"}, .{}, only, "X\nY", "1:4:3:X\nY\n1:11:10:X\nY\n");
    try expectPrinted("ab\n", &.{"a"}, .{ .multiline = true }, .{ .search = .{ .multiline = true }, .line_number = true }, "X\nY", "1:X\nYb\n");
}

test "standard true multiline replacement shares group prelude and skips empty replacement fragments" {
    const options = Options{ .search = .{ .multiline = true }, .line_number = true, .byte_offset = true, .column = true };
    try expectPrinted("zz alpha xx alpha\nbeta\n", &.{"$"}, .{ .multiline = true }, options, "X", "1:18:0:zz alpha xx alphaX\n2:18:19:betaX\n");
    var only = options;
    only.only_matching = true;
    try expectPrinted("head\naaa\nbbb\ntail\n", &.{"aaa\\nbbb"}, .{ .multiline = true }, only, "X\nY", "2:1:5:X\n3:1:5:Y\n");
    try expectPrinted("head\naaa\nbbb\ntail\n", &.{"aaa\\nbbb"}, .{ .multiline = true }, only, "", "");
    try expectPrinted("head\naaa\nbbb\ntail\n", &.{"aaa\\nbbb"}, .{ .multiline = true }, only, "X\n\nY", "2:1:5:X\n4:1:5:Y\n");
}

test "standard multiline replacement skips empty lines inside expanded match ranges" {
    const input = "ab\nfoo\nab\n\n\n\xff\n\n";
    const options = Options{ .search = .{ .multiline = true }, .only_matching = true, .line_number = true, .byte_offset = true, .column = true };
    try expectPrinted(input, &.{ "(?u:(?-u:(?:.|_)))", "^(?:(?:[^a-z]|\\W))*" }, .{ .multiline = true }, options, "[$0][$1][$2][$3]", "1:1:0:[a][][][]\n1:10:9:[b][][][]\n2:20:19:[f][][][]\n2:29:28:[o][][][]\n2:38:37:[o][][][]\n3:48:47:[a][][][]\n3:57:56:[b][][][]\n4:67:66:[\n6:67:66:][][][]\n6:77:76:[\xff][][][]\n7:87:86:[\n8:87:86:][][][]\n");
}

test "standard multiline replacement columns retain expanded offsets across anchored source groups" {
    const options = Options{ .search = .{ .multiline = true }, .only_matching = true, .line_number = true, .byte_offset = true, .column = true };
    try expectPrinted("a\n!\nb\n", &.{ "(?-u:.$(?:-2|a))", "(((?:[[:alpha:]])*?))" }, .{ .multiline = true, .word = true }, options, "[$0][$1][$2][$3]", "1:1:0:[a][a][a][]\n2:13:12:[][][][]\n2:22:21:[][][][]\n3:31:30:[b][b][b][]\n");
}

test "standard multiline anchored alternatives suppress only-matching empty spans" {
    const options = Options{ .search = .{ .multiline = true }, .only_matching = true, .line_number = true, .byte_offset = true, .column = true };
    try expectPrinted("!\n!\n", &.{ "(?-u:\\A[A-Z0-9_]\\z)", "(?:\\b(?i-u:\\x61)){0,2}" }, .{ .multiline = true, .word = true }, options, null, "");
}

test "standard multiline whole-line replacement preserves expanded group offsets" {
    const options = Options{ .search = .{ .multiline = true }, .only_matching = true, .line_number = true, .byte_offset = true, .column = true };
    try expectPrinted("foo\nfoo\n", &.{"foo"}, .{ .whole_line = true, .multiline = true }, options, "[$0]", "1:1:0:[foo]\n2:7:6:[foo]\n");
}

test "standard physical EOF fallback omits unavailable column and multiline empty spans" {
    const options = Options{ .only_matching = true, .line_number = true, .byte_offset = true, .column = true };
    try expectPrinted("ab", &.{"$"}, .{}, options, null, "1:0:ab\n");
    try expectPrinted("ab", &.{"$"}, .{}, options, "X", "1:0:ab\n");
    var multi = options;
    multi.search.multiline = true;
    try expectPrinted("ab\n", &.{"$"}, .{ .multiline = true }, multi, null, "");
    try expectPrinted("ab", &.{"$"}, .{ .multiline = true }, multi, null, "1:0:ab\n");
}

test "standard event matching preserves anchors and falls back without an unavailable column" {
    const options = Options{ .only_matching = true, .line_number = true, .byte_offset = true, .column = true };
    try expectPrinted("a\nb\n", &.{"\\A[a-z]"}, .{}, options, null, "1:1:0:a\n2:2:b\n");
    try expectPrinted("a\nb\n", &.{"\\A[a-z]"}, .{}, options, "X", "1:1:0:X\n2:2:b\n");
    try expectPrinted("foo\nbar\nbaz", &.{"\\A|\\z"}, .{}, options, null, "1:1:0:\n1:4:3:\n2:4:7:\n3:8:baz\n");
}

test "standard multiline only-matching bounds rediscovered nullable matches to the source group" {
    const input = "head\nfoo\nbar\n\u{e000}foo\nbar\ntail\nfoo\nbar";
    const options = Options{ .search = .{ .multiline = true }, .only_matching = true, .line_number = true, .byte_offset = true, .column = true };
    try expectPrinted(input, &.{"(?-u:foo\\nbar)?"}, .{ .multiline = true, .word = true }, options, null, "2:1:5:foo\n3:1:5:bar\n4:12:16:foo\n7:1:29:foo\n8:1:29:bar\n");
}

test "standard binary conversion counts its selected match before suppressing source output" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"alpha"}, .{});
    defer matcher.deinit();
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var printer = Printer{ .writer = &output.writer, .matcher = &matcher, .options = .{ .statistics = true }, .path = "a", .filename = false, .binary_policy = .convert };
    _ = try Printer.emit(&printer, .{ .kind = .binary, .byte_offset = 5 });
    try std.testing.expect(!try Printer.emit(&printer, .{ .kind = .match, .bytes = "alpha\x00tail\n", .line_number = 1, .span = .{ .start = 0, .end = 5 } }));
    try std.testing.expectEqual(@as(u64, 1), printer.matched_lines);
    try std.testing.expectEqual(@as(u64, 1), printer.matches);
    try std.testing.expectEqualStrings("", output.written());
}

test "standard only-matching keeps full ordinary contexts and match spans in inverted contexts" {
    const input = "before\nzz alpha xx alpha\nno\nalpha\n";
    const options = Options{ .search = .{ .before_context = 1, .after_context = 1 }, .only_matching = true, .line_number = true, .byte_offset = true, .column = true };
    try expectPrinted(input, &.{"alpha"}, .{}, options, null, "1-0-before\n2:4:10:alpha\n2:13:19:alpha\n3-25-no\n4:1:28:alpha\n");
    var inverted = options;
    inverted.search.invert = true;
    try expectPrinted(input, &.{"alpha"}, .{}, inverted, null, "1:0:before\n2-4-10-alpha\n2-13-19-alpha\n3:25:no\n4-1-28-alpha\n");
    try expectPrinted(input, &.{"alpha"}, .{}, inverted, "X", "1:0:before\n2-4-10-X\n2-9-15-X\n3:25:no\n4-1-28-X\n");
}

test "empty multiline only-matching output does not mark a file as written" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"^$"}, .{ .multiline = true });
    defer matcher.deinit();
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var printer = Printer{ .writer = &output.writer, .matcher = &matcher, .options = .{ .search = .{ .multiline = true, .before_context = 1, .after_context = 1 }, .only_matching = true }, .path = "a", .filename = true, .input = "\n" };
    _ = try @import("../searcher.zig").Searcher.init(std.testing.allocator, printer.options.search).searchSlice(&matcher, printer.input, .{ .context = &printer, .emit = Printer.emit });
    try std.testing.expectEqualStrings("", output.written());
    try std.testing.expect(!printer.emitted);
}
