const std = @import("std");
const zgrep = @import("zgrep");
const Options = @import("options.zig").Options;

pub const Printer = struct {
    writer: *std.Io.Writer,
    options: *const Options,
    path: []const u8,
    filename: bool,
    matcher: *zgrep.Matcher,
    inter_file_break: bool = false,
    emitted: bool = false,
    input: []const u8 = "",
    next_match_offset: usize = 0,
    previous_match: ?zgrep.Span = null,
    match_count: u64 = 0,
    binary_offset: ?u64 = null,
    binary_policy: @FieldType(zgrep.SearchOptions, "binary") = .quit,

    pub fn emit(context: ?*anyopaque, event: zgrep.Event) !bool {
        const self: *Printer = @ptrCast(@alignCast(context.?));
        if (event.kind == .binary) {
            self.binary_offset = event.byte_offset;
            return true;
        }
        if (event.kind == .match) self.match_count += 1;
        if (self.binary_offset != null) return event.kind == .context_break;
        if (event.kind == .context_break) {
            if (self.options.search.before_context > 0 or self.options.search.after_context > 0) {
                try self.writer.writeAll("--");
                try self.lineTerminator();
            }
            return true;
        }
        const separator: u8 = if (event.kind == .match) ':' else '-';
        if (!self.emitted and self.inter_file_break) {
            try self.writer.writeAll("--");
            try self.lineTerminator();
        }
        self.emitted = true;
        if (self.options.only_matching and !self.options.search.invert and event.kind == .match) {
            if (self.options.search.multiline) {
                try self.multilineOnlyMatching(event);
                return true;
            }
            var content_end = event.bytes.len;
            if (content_end > 0 and event.bytes[content_end - 1] == self.options.search.terminator) content_end -= 1;
            if (self.options.search.crlf and content_end > 0 and event.bytes[content_end - 1] == '\r') content_end -= 1;
            const content = event.bytes[0..content_end];
            var from: usize = 0;
            var previous: ?zgrep.Span = null;
            while (from <= content.len) {
                if (previous != null and from == content.len and event.bytes[event.bytes.len - 1] != self.options.search.terminator) break;
                const span = try self.matcher.find(content, from) orelse break;
                const suppressed = if (previous) |p| span.start == span.end and p.end == span.start and p.start != p.end else false;
                if (!suppressed) {
                    try self.prefix(event, separator, span.start);
                    try self.writer.writeAll(content[span.start..span.end]);
                    try self.lineTerminator();
                }
                previous = span;
                from = if (span.end > span.start) span.end else span.end + 1;
            }
            return true;
        }
        if (self.options.only_matching and !self.options.search.invert) return true;
        try self.prefix(event, separator, if (event.span) |span| span.start else 0);
        try self.writer.writeAll(event.bytes);
        if (event.bytes.len == 0 or event.bytes[event.bytes.len - 1] != self.options.search.terminator) try self.lineTerminator();
        return true;
    }

    fn prefix(self: *Printer, event: zgrep.Event, separator: u8, match_start: usize) !void {
        if (self.filename) {
            try self.writer.writeAll(self.path);
            try self.writer.writeByte(if (self.options.null_filename) 0 else separator);
        }
        if (self.options.line_number) try self.writer.print("{d}{c}", .{ event.line_number, separator });
        if (self.options.column and event.span != null and (event.kind == .match or self.options.search.invert)) try self.writer.print("{d}{c}", .{ match_start + 1, separator });
        if (self.options.byte_offset) try self.writer.print("{d}{c}", .{ event.byte_offset + if (self.options.only_matching and !self.options.search.invert) match_start else @as(usize, 0), separator });
    }

    pub fn lineTerminator(self: *Printer) !void {
        if (self.options.search.crlf and self.options.search.terminator == '\n') try self.writer.writeByte('\r');
        try self.writer.writeByte(self.options.search.terminator);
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

    fn multilineOnlyMatching(self: *Printer, event: zgrep.Event) !void {
        self.next_match_offset = @max(self.next_match_offset, @as(usize, @intCast(event.byte_offset)));
        while (self.next_match_offset <= self.input.len) {
            const span = try self.matcher.find(self.input, self.next_match_offset) orelse break;
            if (span.start >= event.byte_offset + event.bytes.len) break;
            if (self.previous_match != null and span.start == self.input.len and self.input.len > 0 and self.input[self.input.len - 1] != self.options.search.terminator) break;
            self.next_match_offset = if (span.end > span.start) span.end else span.end + 1;
            const suppressed = if (self.previous_match) |p| span.start == span.end and p.end == span.start and p.start != p.end else false;
            self.previous_match = span;
            if (suppressed) continue;
            const line_start = if (std.mem.lastIndexOfScalar(u8, self.input[0..span.start], self.options.search.terminator)) |i| i + 1 else 0;
            var number = event.line_number;
            for (self.input[@intCast(event.byte_offset)..line_start]) |byte| {
                if (byte == self.options.search.terminator) number += 1;
            }
            var offset = span.start;
            if (span.start == span.end) {
                const column = span.start - line_start;
                try self.prefix(.{ .kind = .match, .line_number = number, .byte_offset = line_start, .span = .{ .start = column, .end = column } }, ':', column);
                try self.lineTerminator();
            }
            while (offset < span.end) {
                const term = std.mem.indexOfScalarPos(u8, self.input[0..span.end], offset, self.options.search.terminator);
                const end = if (term) |i| i else span.end;
                const part = zgrep.Event{ .kind = .match, .bytes = self.input[offset..end], .line_number = number, .byte_offset = offset, .span = .{ .start = if (offset == span.start) span.start - line_start else 0, .end = end - offset } };
                // Prefix offsets for -o refer to the match itself.
                const column = part.span.?.start;
                var prefix_event = part;
                prefix_event.byte_offset = span.start - column;
                try self.prefix(prefix_event, ':', column);
                try self.writer.writeAll(part.bytes);
                try self.lineTerminator();
                offset = if (term) |i| i + 1 else span.end;
                number += 1;
            }
        }
    }
};
