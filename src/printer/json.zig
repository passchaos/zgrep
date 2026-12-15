//! RG16-compatible JSON-lines sink. Event bytes/captures are consumed during
//! emit; only numeric spans and owned replacement/serialization buffers persist.
const std = @import("std");
const search = @import("../searcher.zig");
const matcher_mod = @import("../matcher.zig");
const Matcher = matcher_mod.Matcher;
const Span = matcher_mod.Span;
const Replacement = @import("replacement.zig").Replacement;
const Iterator = @import("matches.zig").Iterator;
const data_mod = @import("json_data.zig");
const Data = data_mod.Data;
const stats_mod = @import("json_stats.zig");
pub const JsonStats = stats_mod.JsonStats;

pub const Options = struct {
    matcher: *Matcher,
    line_number: bool = true,
    invert: bool = false,
    terminator: u8 = '\n',
    crlf: bool = false,
    multiline: bool = false,
    /// Borrowed decoded input for normal multiline groups/assertions. The
    /// caller keeps it alive throughout this printer's search.
    full_input: []const u8 = &.{},
    replacement: ?*Replacement = null,
    quiet: bool = false,
    always_begin_end: bool = false,
};

const Group = struct { start: u64, end: u64 };
const Original = struct { span: Span, replacement: ?Span = null };
const Submatch = struct {
    match: Data,
    replacement: ?Data,
    start: usize,
    end: usize,

    pub fn jsonStringify(self: Submatch, stringify: *std.json.Stringify) std.Io.Writer.Error!void {
        try stringify.beginObject();
        try stringify.objectField("match");
        try stringify.write(self.match);
        if (self.replacement) |replacement| {
            try stringify.objectField("replacement");
            try stringify.write(replacement);
        }
        try stringify.objectField("start");
        try stringify.write(self.start);
        try stringify.objectField("end");
        try stringify.write(self.end);
        try stringify.endObject();
    }
};

pub const Json = struct {
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    /// Borrowed path, valid through finish/deinit. A null path stays JSON null.
    path: ?[]const u8,
    options: Options,
    stats: JsonStats = .{},
    record: std.Io.Writer.Allocating,
    data: data_mod.Context,
    originals: std.ArrayList(Original) = .empty,
    submatches: std.ArrayList(Submatch) = .empty,
    replacements: std.ArrayList(u8) = .empty,
    begin_printed: bool = false,
    finished: bool = false,
    selected_events: u64 = 0,
    last_group: ?Group = null,

    /// Pure construction: no output or allocation occurs until emit/finish.
    pub fn init(allocator: std.mem.Allocator, writer: *std.Io.Writer, path: ?[]const u8, options: Options) Json {
        return .{
            .allocator = allocator,
            .writer = writer,
            .path = path,
            .options = options,
            .record = .init(allocator),
            .data = .{ .allocator = allocator },
        };
    }

    pub fn deinit(self: *Json) void {
        self.record.deinit();
        self.data.deinit();
        self.originals.deinit(self.allocator);
        self.submatches.deinit(self.allocator);
        self.replacements.deinit(self.allocator);
        self.* = init(self.allocator, self.writer, self.path, self.options);
    }

    /// Sink callback. It never retains event bytes or capture views beyond this
    /// call; matching contexts under invert are enumerated but do not add to
    /// selected-match statistics. Quiet mode still performs this enumeration.
    pub fn emit(context: ?*anyopaque, event: search.Event) !bool {
        const self: *Json = @ptrCast(@alignCast(context orelse return error.MissingContext));
        if (self.finished) return error.AlreadyFinished;
        switch (event.kind) {
            .binary, .context_break => return true,
            .match, .context => {},
        }

        var bytes = event.bytes;
        var absolute_offset = event.byte_offset;
        var group: ?Group = null;
        if (event.kind == .match and !self.options.invert and self.options.multiline) {
            if (event.group) |range| {
                const current = Group{ .start = range.start, .end = range.end };
                if (self.last_group) |last| {
                    if (last.start == current.start and last.end == current.end) return true;
                }
                if (current.start > current.end or current.end > self.options.full_input.len) return error.InvalidGroup;
                bytes = self.options.full_input[@intCast(current.start)..@intCast(current.end)];
                absolute_offset = current.start;
                group = current;
            }
        }

        var haystack = bytes;
        var range_start: usize = 0;
        var range_end = bytes.len;
        var iterator: Iterator = undefined;
        if (self.options.multiline) {
            if (event.kind == .match and !self.options.invert and self.options.full_input.len != 0) {
                if (absolute_offset > self.options.full_input.len or bytes.len > self.options.full_input.len - absolute_offset) return error.InvalidGroup;
                range_start = @intCast(absolute_offset);
                range_end = range_start + bytes.len;
                haystack = self.options.full_input;
            }
            iterator = Iterator.initRange(self.options.matcher, haystack, range_start, range_end, false);
        } else {
            iterator = Iterator.initEvent(self.options.matcher, event, self.options.terminator, self.options.crlf);
            haystack = iterator.input;
            range_start = iterator.source_start;
        }

        self.originals.clearRetainingCapacity();
        self.submatches.clearRetainingCapacity();
        self.replacements.clearRetainingCapacity();
        defer {
            self.originals.clearRetainingCapacity();
            self.submatches.clearRetainingCapacity();
            self.replacements.clearRetainingCapacity();
        }
        const enumerate = (event.kind == .match and !self.options.invert) or (event.kind == .context and self.options.invert);
        var match_count: u64 = 0;
        if (enumerate) {
            while (try iterator.nextCaptures()) |capture| {
                match_count += 1;
                if (self.options.quiet) continue;
                var original = Original{ .span = capture.span };
                if (self.options.replacement) |replacement| {
                    const expanded = try replacement.expand(capture);
                    const start = self.replacements.items.len;
                    try self.replacements.appendSlice(self.allocator, expanded);
                    original.replacement = .{ .start = start, .end = self.replacements.items.len };
                }
                try self.originals.append(self.allocator, original);
            }
        }

        var selected_lines: u64 = 0;
        if (!self.options.quiet) {
            for (self.originals.items) |original| {
                try self.submatches.append(self.allocator, .{
                    .match = self.asData(haystack[original.span.start..original.span.end]),
                    .replacement = if (original.replacement) |span| self.asData(self.replacements.items[span.start..span.end]) else null,
                    .start = original.span.start - range_start,
                    .end = original.span.end - range_start,
                });
            }
            try self.writeBegin();
            const line_number = if (self.options.line_number and event.line_number != 0) @as(?u64, event.line_number) else null;
            if (event.kind == .match) {
                selected_lines = try self.writeMatchMessages(bytes, line_number, absolute_offset);
            } else try self.writeRecord(.{
                .type = "context",
                .data = .{
                    .path = self.pathData(),
                    .lines = self.asData(bytes),
                    .line_number = line_number,
                    .absolute_offset = absolute_offset,
                    .submatches = self.submatches.items,
                },
            }, true);
        } else if (event.kind == .match) {
            selected_lines = sourceLineCount(bytes, self.options.terminator);
        }
        if (event.kind == .match) {
            self.selected_events += 1;
            self.stats.matched_lines += selected_lines;
            if (!self.options.invert) self.stats.matches += match_count;
        }
        if (group) |current| self.last_group = current;
        return true;
    }

    /// Successful search completion. Read/write errors should bypass finish,
    /// matching the reference's possibility of an already-started file with
    /// no end record. Searcher's decoded finish byte count is authoritative.
    pub fn finish(self: *Json, stats: search.Stats, elapsed_ns: u64) !void {
        if (self.finished) return error.AlreadyFinished;
        self.stats.elapsed_ns = elapsed_ns;
        self.stats.searches = 1;
        self.stats.searches_with_match = if (self.selected_events != 0) 1 else 0;
        self.stats.bytes_searched = stats.bytes_searched;
        if (!self.options.quiet) {
            if (self.options.always_begin_end) try self.writeBegin();
            if (self.begin_printed) try self.writeRecord(.{
                .type = "end",
                .data = .{ .path = self.pathData(), .binary_offset = stats.binary_offset, .stats = stats_mod.WireStats{ .stats = self.stats } },
            }, false);
        }
        self.finished = true;
    }

    /// One final aggregate record. Key order follows core's serde_json map
    /// ordering, while file records follow the printer's declared field order.
    pub fn writeSummary(writer: *std.Io.Writer, aggregate: JsonStats, total_ns: u64) !void {
        try std.json.Stringify.value(.{
            .data = .{
                .elapsed_total = stats_mod.Duration{ .nanoseconds = total_ns, .sorted = true },
                .stats = stats_mod.WireStats{ .stats = aggregate, .sorted = true },
            },
            .type = "summary",
        }, .{}, writer);
        try writer.writeByte('\n');
    }

    fn asData(self: *Json, bytes: []const u8) Data {
        return .{ .bytes = bytes, .context = &self.data };
    }

    fn pathData(self: *Json) ?Data {
        return if (self.path) |path| self.asData(path) else null;
    }

    /// The searcher may combine adjacent matching lines into one source group.
    /// JSON joins them only while an original submatch crosses the boundary.
    /// Captures/replacements were enumerated once for the complete group; the
    /// remaining wire spans are rebased as each independent record is emitted.
    fn writeMatchMessages(self: *Json, bytes: []const u8, first_line_number: ?u64, absolute_offset: u64) !u64 {
        var remaining = self.submatches.items;
        var submatch_end: usize = 0;
        var start: usize = 0;
        var end: usize = 0;
        var line_index: usize = 0;
        var line_number = first_line_number;
        while (end < bytes.len) : (line_index += 1) {
            end = if (std.mem.indexOfScalarPos(u8, bytes, end, self.options.terminator)) |position| position + 1 else bytes.len;
            while (submatch_end < remaining.len and remaining[submatch_end].start < end) submatch_end += 1;
            if (submatch_end != 0 and remaining[submatch_end - 1].end > end) continue;

            const current = remaining[0..submatch_end];
            for (current) |*submatch| {
                submatch.start -= start;
                submatch.end -= start;
            }
            try self.writeRecord(.{
                .type = "match",
                .data = .{
                    .path = self.pathData(),
                    .lines = self.asData(bytes[start..end]),
                    .line_number = line_number,
                    .absolute_offset = absolute_offset + @as(u64, @intCast(start)),
                    .submatches = current,
                },
            }, true);
            remaining = remaining[submatch_end..];
            submatch_end = 0;
            start = end;
            line_number = if (first_line_number) |number| number + @as(u64, @intCast(line_index)) + 1 else null;
        }
        return @intCast(line_index);
    }

    fn writeBegin(self: *Json) !void {
        if (self.begin_printed or self.options.quiet) return;
        try self.writeRecord(.{ .type = "begin", .data = .{ .path = self.pathData() } }, true);
        self.begin_printed = true;
    }

    fn writeRecord(self: *Json, value: anytype, counted: bool) !void {
        self.record.clearRetainingCapacity();
        // This writer only allocates memory, so its WriteFailed means OOM;
        // the external writer's actual I/O failure is propagated separately.
        std.json.Stringify.value(value, .{}, &self.record.writer) catch return error.OutOfMemory;
        self.record.writer.writeByte('\n') catch return error.OutOfMemory;
        try self.writer.writeAll(self.record.written());
        if (counted) self.stats.bytes_printed += self.record.written().len;
    }
};

fn sourceLineCount(bytes: []const u8, terminator: u8) u64 {
    if (bytes.len == 0) return 0;
    const terminated = std.mem.count(u8, bytes, &.{terminator});
    return @as(u64, @intCast(terminated)) + @as(u64, if (bytes[bytes.len - 1] == terminator) 0 else 1);
}

fn parsedRecord(bytes: []const u8, index: usize) !std.json.Parsed(std.json.Value) {
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    var current: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (current == index) return std.json.parseFromSlice(std.json.Value, std.testing.allocator, line, .{});
        current += 1;
    }
    return error.MissingRecord;
}

fn recordCount(bytes: []const u8, kind: []const u8) !usize {
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    var count: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, line, .{});
        defer parsed.deinit();
        if (std.mem.eql(u8, parsed.value.object.get("type").?.string, kind)) count += 1;
    }
    return count;
}

const fixture = "alpha alpha\nmiddle\nbeta alpha\nlast\n";
const fixture_prefix = "{\"type\":\"begin\",\"data\":{\"path\":{\"text\":\"a.txt\"}}}\n" ++
    "{\"type\":\"match\",\"data\":{\"path\":{\"text\":\"a.txt\"},\"lines\":{\"text\":\"alpha alpha\\n\"},\"line_number\":1,\"absolute_offset\":0,\"submatches\":[{\"match\":{\"text\":\"alpha\"},\"start\":0,\"end\":5},{\"match\":{\"text\":\"alpha\"},\"start\":6,\"end\":11}]}}\n" ++
    "{\"type\":\"match\",\"data\":{\"path\":{\"text\":\"a.txt\"},\"lines\":{\"text\":\"beta alpha\\n\"},\"line_number\":3,\"absolute_offset\":19,\"submatches\":[{\"match\":{\"text\":\"alpha\"},\"start\":5,\"end\":10}]}}\n";

test "JSON basic reference fixture prints 455 bytes before end and aggregates statistics" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"alpha"}, .{});
    defer matcher.deinit();
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var json = Json.init(std.testing.allocator, &output.writer, "a.txt", .{ .matcher = &matcher });
    defer json.deinit();
    try std.testing.expect(try Json.emit(&json, .{ .kind = .match, .bytes = fixture[0..12], .line_number = 1 }));
    try std.testing.expect(try Json.emit(&json, .{ .kind = .match, .bytes = fixture[19..30], .line_number = 3, .byte_offset = 19 }));
    try std.testing.expectEqualStrings(fixture_prefix, output.written());
    try std.testing.expectEqual(@as(u64, 455), json.stats.bytes_printed);
    try json.finish(.{ .matched_lines = 2, .bytes_searched = fixture.len }, 123456);
    var ending = try parsedRecord(output.written(), 3);
    defer ending.deinit();
    const end_stats = ending.value.object.get("data").?.object.get("stats").?.object;
    try std.testing.expectEqual(@as(i64, 455), end_stats.get("bytes_printed").?.integer);
    try std.testing.expectEqual(@as(i64, 35), end_stats.get("bytes_searched").?.integer);
    try std.testing.expectEqual(@as(i64, 3), end_stats.get("matches").?.integer);
    try std.testing.expectEqual(@as(i64, 2), end_stats.get("matched_lines").?.integer);
    try std.testing.expectEqualStrings("0.000123s", end_stats.get("elapsed").?.object.get("human").?.string);
    var aggregate: JsonStats = .{};
    aggregate.add(json.stats);
    aggregate.add(.{ .elapsed_ns = 876544, .searches = 1, .bytes_searched = 7 });
    try Json.writeSummary(&output.writer, aggregate, 2_000_000);
    var summary = try parsedRecord(output.written(), 4);
    defer summary.deinit();
    const data = summary.value.object.get("data").?.object;
    const stats = data.get("stats").?.object;
    try std.testing.expectEqual(@as(i64, 2), stats.get("searches").?.integer);
    try std.testing.expectEqual(@as(i64, 1), stats.get("searches_with_match").?.integer);
    try std.testing.expectEqual(@as(i64, 42), stats.get("bytes_searched").?.integer);
    try std.testing.expectEqual(@as(i64, 455), stats.get("bytes_printed").?.integer);
    try std.testing.expectEqual(@as(i64, 1_000_000), stats.get("elapsed").?.object.get("nanos").?.integer);
    try std.testing.expectEqualStrings("0.002000s", data.get("elapsed_total").?.object.get("human").?.string);
}

test "JSON event matching preserves prefix anchors and emits unmatched selected lines" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"\\A[a-z]"}, .{});
    defer matcher.deinit();
    const input = "a\nb\n";
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var json = Json.init(std.testing.allocator, &output.writer, null, .{ .matcher = &matcher });
    defer json.deinit();
    _ = try Json.emit(&json, .{ .kind = .match, .bytes = input[0..2], .line_number = 1, .matching = .{ .buffer = input, .start = 0 } });
    _ = try Json.emit(&json, .{ .kind = .match, .bytes = input[2..], .line_number = 2, .byte_offset = 2, .matching = .{ .buffer = input, .start = 2 } });
    var first = try parsedRecord(output.written(), 1);
    defer first.deinit();
    try std.testing.expectEqual(@as(usize, 1), first.value.object.get("data").?.object.get("submatches").?.array.items.len);
    var second = try parsedRecord(output.written(), 2);
    defer second.deinit();
    const second_data = second.value.object.get("data").?.object;
    try std.testing.expectEqualStrings("b\n", second_data.get("lines").?.object.get("text").?.string);
    try std.testing.expectEqual(@as(i64, 2), second_data.get("absolute_offset").?.integer);
    try std.testing.expectEqual(@as(usize, 0), second_data.get("submatches").?.array.items.len);
    try std.testing.expectEqual(@as(u64, 2), json.stats.matched_lines);
    try std.testing.expectEqual(@as(u64, 1), json.stats.matches);
}

test "JSON event replacement keeps prefix capture offsets and local wire spans" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"\\A|(bar)$"}, .{});
    defer matcher.deinit();
    const input = "foo\nbar\nfollowing\n";
    var replacement = try Replacement.init(std.testing.allocator, "<$1>");
    defer replacement.deinit();
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var json = Json.init(std.testing.allocator, &output.writer, null, .{ .matcher = &matcher, .replacement = &replacement });
    defer json.deinit();
    _ = try Json.emit(&json, .{ .kind = .match, .bytes = input[4..8], .line_number = 2, .byte_offset = 4, .matching = .{ .buffer = input, .start = 4 } });
    var record = try parsedRecord(output.written(), 1);
    defer record.deinit();
    const submatches = record.value.object.get("data").?.object.get("submatches").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), submatches.len);
    const submatch = submatches[0].object;
    try std.testing.expectEqualStrings("bar", submatch.get("match").?.object.get("text").?.string);
    try std.testing.expectEqualStrings("<bar>", submatch.get("replacement").?.object.get("text").?.string);
    try std.testing.expectEqual(@as(i64, 0), submatch.get("start").?.integer);
    try std.testing.expectEqual(@as(i64, 3), submatch.get("end").?.integer);
}

test "JSON inverted contexts contain original matches without adding to selected matches" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"alpha"}, .{});
    defer matcher.deinit();
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var json = Json.init(std.testing.allocator, &output.writer, "a.txt", .{ .matcher = &matcher, .invert = true });
    defer json.deinit();
    _ = try Json.emit(&json, .{ .kind = .context, .bytes = fixture[0..12], .line_number = 1 });
    _ = try Json.emit(&json, .{ .kind = .match, .bytes = fixture[12..19], .line_number = 2, .byte_offset = 12 });
    _ = try Json.emit(&json, .{ .kind = .context, .bytes = fixture[19..30], .line_number = 3, .byte_offset = 19 });
    _ = try Json.emit(&json, .{ .kind = .match, .bytes = fixture[30..], .line_number = 4, .byte_offset = 30 });
    try json.finish(.{ .matched_lines = 2, .bytes_searched = fixture.len }, 0);
    try std.testing.expectEqual(@as(u64, 719), json.stats.bytes_printed);
    try std.testing.expectEqual(@as(u64, 0), json.stats.matches);
    try std.testing.expectEqual(@as(u64, 1), json.stats.searches_with_match);
    var context = try parsedRecord(output.written(), 1);
    defer context.deinit();
    try std.testing.expectEqual(@as(usize, 2), context.value.object.get("data").?.object.get("submatches").?.array.items.len);
    var selected = try parsedRecord(output.written(), 2);
    defer selected.deinit();
    try std.testing.expectEqual(@as(usize, 0), selected.value.object.get("data").?.object.get("submatches").?.array.items.len);
}

test "JSON multiline groups use full input once and keep adjacent groups separate" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"alpha\nmiddle|beta"}, .{ .multiline = true });
    defer matcher.deinit();
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var json = Json.init(std.testing.allocator, &output.writer, "a.txt", .{ .matcher = &matcher, .multiline = true, .full_input = fixture });
    defer json.deinit();
    _ = try Json.emit(&json, .{ .kind = .match, .bytes = fixture[0..12], .line_number = 1, .group = .{ .start = 0, .end = 19 } });
    _ = try Json.emit(&json, .{ .kind = .match, .bytes = fixture[12..19], .line_number = 2, .byte_offset = 12, .group = .{ .start = 0, .end = 19 } });
    _ = try Json.emit(&json, .{ .kind = .match, .bytes = fixture[19..30], .line_number = 3, .byte_offset = 19, .group = .{ .start = 19, .end = 30 } });
    try json.finish(.{ .matched_lines = 3, .bytes_searched = fixture.len }, 0);
    try std.testing.expectEqual(@as(u64, 424), json.stats.bytes_printed);
    try std.testing.expectEqual(@as(u64, 2), json.stats.matches);
    try std.testing.expectEqual(@as(usize, 2), try recordCount(output.written(), "match"));
    var first = try parsedRecord(output.written(), 1);
    defer first.deinit();
    const data = first.value.object.get("data").?.object;
    try std.testing.expectEqualStrings("alpha alpha\nmiddle\n", data.get("lines").?.object.get("text").?.string);
    const submatch = data.get("submatches").?.array.items[0].object;
    try std.testing.expectEqual(@as(i64, 6), submatch.get("start").?.integer);
    try std.testing.expectEqual(@as(i64, 18), submatch.get("end").?.integer);

    var adjacent_matcher = try Matcher.init(std.testing.allocator, &.{"alpha"}, .{ .multiline = true });
    defer adjacent_matcher.deinit();
    const input = "alpha\nalpha\n";
    var adjacent_output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer adjacent_output.deinit();
    var adjacent = Json.init(std.testing.allocator, &adjacent_output.writer, null, .{ .matcher = &adjacent_matcher, .multiline = true, .full_input = input });
    defer adjacent.deinit();
    _ = try Json.emit(&adjacent, .{ .kind = .match, .bytes = input[0..6], .line_number = 1, .group = .{ .start = 0, .end = 6 } });
    _ = try Json.emit(&adjacent, .{ .kind = .match, .bytes = input[6..], .line_number = 2, .byte_offset = 6, .group = .{ .start = 6, .end = 12 } });
    try adjacent.finish(.{ .matched_lines = 2, .bytes_searched = input.len }, 0);
    try std.testing.expectEqual(@as(usize, 2), try recordCount(adjacent_output.written(), "match"));
}

test "JSON one adjacent source group emits separate matching line records" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"alpha"}, .{ .multiline = true });
    defer matcher.deinit();
    const input = "head\nalpha\nalpha\n";
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var json = Json.init(std.testing.allocator, &output.writer, null, .{ .matcher = &matcher, .multiline = true, .full_input = input });
    defer json.deinit();
    _ = try Json.emit(&json, .{ .kind = .match, .bytes = input[5..11], .line_number = 2, .byte_offset = 5, .group = .{ .start = 5, .end = input.len } });
    _ = try Json.emit(&json, .{ .kind = .match, .bytes = input[11..], .line_number = 3, .byte_offset = 11, .group = .{ .start = 5, .end = input.len } });
    try json.finish(.{ .matched_lines = 1, .bytes_searched = input.len }, 0);
    try std.testing.expectEqual(@as(usize, 2), try recordCount(output.written(), "match"));
    try std.testing.expectEqual(@as(u64, 2), json.stats.matched_lines);
    try std.testing.expectEqual(@as(u64, 2), json.stats.matches);
    for ([_]usize{ 1, 2 }, [_]i64{ 2, 3 }, [_]i64{ 5, 11 }) |index, line_number, offset| {
        var record = try parsedRecord(output.written(), index);
        defer record.deinit();
        const data = record.value.object.get("data").?.object;
        try std.testing.expectEqualStrings("alpha\n", data.get("lines").?.object.get("text").?.string);
        try std.testing.expectEqual(line_number, data.get("line_number").?.integer);
        try std.testing.expectEqual(offset, data.get("absolute_offset").?.integer);
        const submatch = data.get("submatches").?.array.items[0].object;
        try std.testing.expectEqual(@as(i64, 0), submatch.get("start").?.integer);
        try std.testing.expectEqual(@as(i64, 5), submatch.get("end").?.integer);
    }
}

test "JSON crossing match plus adjacent match splits and rebases replacement records" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"aaa\nbbb|ccc"}, .{ .multiline = true });
    defer matcher.deinit();
    var replacement = try Replacement.init(std.testing.allocator, "X");
    defer replacement.deinit();
    const input = "aaa\nbbb\nccc\n";
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var json = Json.init(std.testing.allocator, &output.writer, null, .{ .matcher = &matcher, .multiline = true, .full_input = input, .replacement = &replacement });
    defer json.deinit();
    _ = try Json.emit(&json, .{ .kind = .match, .bytes = input[0..4], .line_number = 1, .group = .{ .start = 0, .end = input.len } });
    _ = try Json.emit(&json, .{ .kind = .match, .bytes = input[4..8], .line_number = 2, .byte_offset = 4, .group = .{ .start = 0, .end = input.len } });
    _ = try Json.emit(&json, .{ .kind = .match, .bytes = input[8..], .line_number = 3, .byte_offset = 8, .group = .{ .start = 0, .end = input.len } });
    try json.finish(.{ .matched_lines = 1, .bytes_searched = input.len }, 0);
    try std.testing.expectEqual(@as(usize, 2), try recordCount(output.written(), "match"));
    try std.testing.expectEqual(@as(u64, 3), json.stats.matched_lines);
    try std.testing.expectEqual(@as(u64, 2), json.stats.matches);
    var crossing = try parsedRecord(output.written(), 1);
    defer crossing.deinit();
    const first = crossing.value.object.get("data").?.object;
    try std.testing.expectEqualStrings("aaa\nbbb\n", first.get("lines").?.object.get("text").?.string);
    const first_match = first.get("submatches").?.array.items[0].object;
    try std.testing.expectEqualStrings("aaa\nbbb", first_match.get("match").?.object.get("text").?.string);
    try std.testing.expectEqualStrings("X", first_match.get("replacement").?.object.get("text").?.string);
    try std.testing.expectEqual(@as(i64, 7), first_match.get("end").?.integer);
    var adjacent = try parsedRecord(output.written(), 2);
    defer adjacent.deinit();
    const second = adjacent.value.object.get("data").?.object;
    try std.testing.expectEqualStrings("ccc\n", second.get("lines").?.object.get("text").?.string);
    try std.testing.expectEqual(@as(i64, 3), second.get("line_number").?.integer);
    try std.testing.expectEqual(@as(i64, 8), second.get("absolute_offset").?.integer);
    const second_match = second.get("submatches").?.array.items[0].object;
    try std.testing.expectEqualStrings("ccc", second_match.get("match").?.object.get("text").?.string);
    try std.testing.expectEqualStrings("X", second_match.get("replacement").?.object.get("text").?.string);
    try std.testing.expectEqual(@as(i64, 0), second_match.get("start").?.integer);
    try std.testing.expectEqual(@as(i64, 3), second_match.get("end").?.integer);
}

test "JSON empty-match source groups split at line boundaries including physical EOF" {
    var matcher = try Matcher.init(std.testing.allocator, &.{""}, .{ .multiline = true });
    defer matcher.deinit();
    const samples = [_]struct { input: []const u8, term: u8 = '\n', first: []const u8, second: []const u8, second_count: usize }{
        .{ .input = "ab\ncd\n", .first = "ab\n", .second = "cd\n", .second_count = 3 },
        .{ .input = "ab\ncd", .first = "ab\n", .second = "cd", .second_count = 2 },
        .{ .input = "ab\x00cd\x00", .term = 0, .first = "ab\x00", .second = "cd\x00", .second_count = 3 },
    };
    for (samples) |sample| {
        var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer output.deinit();
        var json = Json.init(std.testing.allocator, &output.writer, null, .{ .matcher = &matcher, .multiline = true, .full_input = sample.input, .terminator = sample.term });
        defer json.deinit();
        _ = try Json.emit(&json, .{ .kind = .match, .bytes = sample.first, .line_number = 1, .group = .{ .start = 0, .end = sample.input.len } });
        _ = try Json.emit(&json, .{ .kind = .match, .bytes = sample.second, .line_number = 2, .byte_offset = sample.first.len, .group = .{ .start = 0, .end = sample.input.len } });
        try json.finish(.{ .matched_lines = 1, .bytes_searched = sample.input.len }, 0);
        try std.testing.expectEqual(@as(usize, 2), try recordCount(output.written(), "match"));
        try std.testing.expectEqual(@as(u64, 2), json.stats.matched_lines);
        try std.testing.expectEqual(@as(u64, @intCast(3 + sample.second_count)), json.stats.matches);
        var first = try parsedRecord(output.written(), 1);
        defer first.deinit();
        const first_data = first.value.object.get("data").?.object;
        try std.testing.expectEqualStrings(sample.first, first_data.get("lines").?.object.get("text").?.string);
        try std.testing.expectEqual(@as(usize, 3), first_data.get("submatches").?.array.items.len);
        var second = try parsedRecord(output.written(), 2);
        defer second.deinit();
        const second_data = second.value.object.get("data").?.object;
        try std.testing.expectEqualStrings(sample.second, second_data.get("lines").?.object.get("text").?.string);
        try std.testing.expectEqual(@as(i64, 2), second_data.get("line_number").?.integer);
        try std.testing.expectEqual(@as(i64, 3), second_data.get("absolute_offset").?.integer);
        const submatches = second_data.get("submatches").?.array.items;
        try std.testing.expectEqual(sample.second_count, submatches.len);
        for (submatches, 0..) |submatch, index| {
            try std.testing.expectEqual(@as(i64, @intCast(index)), submatch.object.get("start").?.integer);
            try std.testing.expectEqual(@as(i64, @intCast(index)), submatch.object.get("end").?.integer);
        }
    }
}

test "JSON printer counts matching events inside after-context independently of search limits" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"alpha"}, .{});
    defer matcher.deinit();
    const input = "alpha beta\nalpha alpha\nno\n\nlast alpha";
    inline for (.{ false, true }) |quiet| {
        var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer output.deinit();
        var json = Json.init(std.testing.allocator, &output.writer, null, .{ .matcher = &matcher, .quiet = quiet });
        defer json.deinit();
        _ = try Json.emit(&json, .{ .kind = .match, .bytes = input[0..11], .line_number = 1 });
        _ = try Json.emit(&json, .{ .kind = .match, .bytes = input[11..23], .line_number = 2, .byte_offset = 11 });
        _ = try Json.emit(&json, .{ .kind = .context, .bytes = input[23..26], .line_number = 3, .byte_offset = 23 });
        try json.finish(.{ .matched_lines = 1, .matches = 1, .bytes_searched = 23 }, 0);
        try std.testing.expectEqual(@as(u64, 2), json.stats.matched_lines);
        try std.testing.expectEqual(@as(u64, 3), json.stats.matches);
        try std.testing.expectEqual(@as(u64, 23), json.stats.bytes_searched);
        if (quiet) {
            try std.testing.expectEqual(@as(usize, 0), output.written().len);
        } else {
            try std.testing.expectEqual(@as(usize, 2), try recordCount(output.written(), "match"));
            var end = try parsedRecord(output.written(), 4);
            defer end.deinit();
            try std.testing.expectEqual(@as(i64, 2), end.value.object.get("data").?.object.get("stats").?.object.get("matched_lines").?.integer);
        }
    }
}

test "JSON multiline captures retain full input and absolute anchors outside the reported group" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"(?m)^(alpha)$"}, .{ .multiline = true });
    defer matcher.deinit();
    const input = "head\nalpha\nsuffix\n";
    const capture = (try matcher.findCaptures(input, 5)).?;
    try std.testing.expectEqualStrings(input, capture.input);
    try std.testing.expectEqual(Span{ .start = 5, .end = 10 }, capture.span);
    try std.testing.expectEqualStrings("alpha", capture.group(1).?);
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var json = Json.init(std.testing.allocator, &output.writer, null, .{ .matcher = &matcher, .multiline = true, .full_input = input });
    defer json.deinit();
    _ = try Json.emit(&json, .{ .kind = .match, .bytes = input[5..11], .line_number = 2, .byte_offset = 5, .group = .{ .start = 5, .end = 11 } });
    try json.finish(.{ .matched_lines = 1, .bytes_searched = input.len }, 0);
    var record = try parsedRecord(output.written(), 1);
    defer record.deinit();
    const data = record.value.object.get("data").?.object;
    try std.testing.expectEqualStrings("alpha\n", data.get("lines").?.object.get("text").?.string);
    const submatch = data.get("submatches").?.array.items[0].object;
    try std.testing.expectEqualStrings("alpha", submatch.get("match").?.object.get("text").?.string);
    try std.testing.expectEqual(@as(i64, 0), submatch.get("start").?.integer);
    try std.testing.expectEqual(@as(i64, 5), submatch.get("end").?.integer);
    try std.testing.expectEqual(@as(i64, 5), data.get("absolute_offset").?.integer);
}

test "JSON after-context keeps the searcher's authoritative finish byte count" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"alpha"}, .{});
    defer matcher.deinit();
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var json = Json.init(std.testing.allocator, &output.writer, "a.txt", .{ .matcher = &matcher });
    defer json.deinit();
    _ = try Json.emit(&json, .{ .kind = .match, .bytes = fixture[0..12], .line_number = 1 });
    _ = try Json.emit(&json, .{ .kind = .context, .bytes = fixture[12..19], .line_number = 2, .byte_offset = 12 });
    try json.finish(.{ .matched_lines = 1, .bytes_searched = 12 }, 0);
    try std.testing.expectEqual(@as(u64, 12), json.stats.bytes_searched);
    try std.testing.expectEqual(@as(u64, 2), json.stats.matches);
    var context = try parsedRecord(output.written(), 2);
    defer context.deinit();
    try std.testing.expectEqual(@as(usize, 0), context.value.object.get("data").?.object.get("submatches").?.array.items.len);
    var ending = try parsedRecord(output.written(), 3);
    defer ending.deinit();
    try std.testing.expectEqual(@as(i64, 12), ending.value.object.get("data").?.object.get("stats").?.object.get("bytes_searched").?.integer);
}

test "JSON arbitrary bytes preserve independent line path and match encodings" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"alpha"}, .{});
    defer matcher.deinit();
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var json = Json.init(std.testing.allocator, &output.writer, "path-\xff.txt", .{ .matcher = &matcher });
    defer json.deinit();
    _ = try Json.emit(&json, .{ .kind = .match, .bytes = "pre\xff alpha\n", .line_number = 1 });
    var record = try parsedRecord(output.written(), 1);
    defer record.deinit();
    const data = record.value.object.get("data").?.object;
    try std.testing.expectEqualStrings("cGF0aC3/LnR4dA==", data.get("path").?.object.get("bytes").?.string);
    try std.testing.expectEqualStrings("cHJl/yBhbHBoYQo=", data.get("lines").?.object.get("bytes").?.string);
    const submatch = data.get("submatches").?.array.items[0].object;
    try std.testing.expectEqualStrings("alpha", submatch.get("match").?.object.get("text").?.string);
    try std.testing.expectEqual(@as(i64, 5), submatch.get("start").?.integer);
    try std.testing.expectEqual(@as(i64, 10), submatch.get("end").?.integer);
}

test "JSON replacement fields leave original lines and spans unchanged" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"(alpha)"}, .{});
    defer matcher.deinit();
    var replacement = try Replacement.init(std.testing.allocator, "<$1>");
    defer replacement.deinit();
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var json = Json.init(std.testing.allocator, &output.writer, "a.txt", .{ .matcher = &matcher, .replacement = &replacement });
    defer json.deinit();
    _ = try Json.emit(&json, .{ .kind = .match, .bytes = fixture[0..12], .line_number = 1 });
    _ = try Json.emit(&json, .{ .kind = .match, .bytes = fixture[19..30], .line_number = 3, .byte_offset = 19 });
    try json.finish(.{ .matched_lines = 2, .bytes_searched = fixture.len }, 0);
    try std.testing.expectEqual(@as(u64, 554), json.stats.bytes_printed);
    var record = try parsedRecord(output.written(), 1);
    defer record.deinit();
    const data = record.value.object.get("data").?.object;
    try std.testing.expectEqualStrings("alpha alpha\n", data.get("lines").?.object.get("text").?.string);
    const submatch = data.get("submatches").?.array.items[1].object;
    try std.testing.expectEqualStrings("alpha", submatch.get("match").?.object.get("text").?.string);
    try std.testing.expectEqualStrings("<alpha>", submatch.get("replacement").?.object.get("text").?.string);
    try std.testing.expectEqual(@as(i64, 6), submatch.get("start").?.integer);
    try std.testing.expectEqual(@as(i64, 11), submatch.get("end").?.integer);
}

test "JSON empty matches respect original terminators and null line numbers" {
    var matcher = try Matcher.init(std.testing.allocator, &.{""}, .{});
    defer matcher.deinit();
    const samples = [_]struct { bytes: []const u8, terminator: u8 = '\n', crlf: bool = false, count: u64 }{
        .{ .bytes = "ab\n", .count = 3 },
        .{ .bytes = "ab", .count = 2 },
        .{ .bytes = "\n", .count = 1 },
        .{ .bytes = "ab\r\n", .crlf = true, .count = 3 },
        .{ .bytes = "ab\x00", .terminator = 0, .count = 3 },
    };
    for (samples) |sample| {
        var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer output.deinit();
        var json = Json.init(std.testing.allocator, &output.writer, null, .{
            .matcher = &matcher,
            .terminator = sample.terminator,
            .crlf = sample.crlf,
            .line_number = false,
        });
        defer json.deinit();
        _ = try Json.emit(&json, .{ .kind = .match, .bytes = sample.bytes, .line_number = 1 });
        try json.finish(.{ .matched_lines = 1, .bytes_searched = sample.bytes.len }, 0);
        try std.testing.expectEqual(sample.count, json.stats.matches);
        var record = try parsedRecord(output.written(), 1);
        defer record.deinit();
        const data = record.value.object.get("data").?.object;
        try std.testing.expect(data.get("path").? == .null);
        try std.testing.expect(data.get("line_number").? == .null);
        try std.testing.expectEqualStrings(sample.bytes, data.get("lines").?.object.get("text").?.string);
        try std.testing.expectEqual(@as(usize, 3), try recordCount(output.written(), "begin") + try recordCount(output.written(), "match") + try recordCount(output.written(), "end"));
    }
    var end_matcher = try Matcher.init(std.testing.allocator, &.{"$"}, .{});
    defer end_matcher.deinit();
    var end_output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer end_output.deinit();
    var end_json = Json.init(std.testing.allocator, &end_output.writer, null, .{ .matcher = &end_matcher });
    defer end_json.deinit();
    _ = try Json.emit(&end_json, .{ .kind = .match, .bytes = "ab", .line_number = 1 });
    try end_json.finish(.{ .matched_lines = 1, .bytes_searched = 2 }, 0);
    try std.testing.expectEqual(@as(u64, 0), end_json.stats.matches);
}

test "JSON lazy zero-match lifecycle and quiet statistics need no printer allocation" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"alpha"}, .{});
    defer matcher.deinit();
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var buffer: [2048]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var empty = Json.init(failing.allocator(), &writer, "none.txt", .{ .matcher = &matcher });
    defer empty.deinit();
    try empty.finish(.{ .bytes_searched = 17 }, 0);
    try std.testing.expectEqual(@as(usize, 0), writer.buffered().len);
    try std.testing.expectEqual(@as(u64, 1), empty.stats.searches);
    try std.testing.expectEqual(@as(u64, 0), empty.stats.searches_with_match);
    try std.testing.expectError(error.AlreadyFinished, empty.finish(.{}, 0));
    var quiet = Json.init(failing.allocator(), &writer, null, .{ .matcher = &matcher, .quiet = true });
    defer quiet.deinit();
    _ = try Json.emit(&quiet, .{ .kind = .match, .bytes = fixture[0..12], .line_number = 1 });
    _ = try Json.emit(&quiet, .{ .kind = .match, .bytes = fixture[19..30], .line_number = 3, .byte_offset = 19 });
    try quiet.finish(.{ .matched_lines = 2, .bytes_searched = fixture.len }, 0);
    try std.testing.expectEqual(@as(usize, 0), writer.buffered().len);
    try std.testing.expectEqual(@as(u64, 3), quiet.stats.matches);
    try std.testing.expectEqual(@as(u64, 0), quiet.stats.bytes_printed);
    try Json.writeSummary(&writer, quiet.stats, 0);
    try std.testing.expectEqual(@as(usize, 1), try recordCount(writer.buffered(), "summary"));
    try std.testing.expectEqual(@as(usize, 0), failing.alloc_index);
}

test "JSON always-begin-end and binary notification preserve lifecycle" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"alpha"}, .{});
    defer matcher.deinit();
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var always = Json.init(std.testing.allocator, &output.writer, null, .{ .matcher = &matcher, .always_begin_end = true });
    defer always.deinit();
    try always.finish(.{}, 0);
    try std.testing.expectEqual(@as(usize, 1), try recordCount(output.written(), "begin"));
    try std.testing.expectEqual(@as(usize, 1), try recordCount(output.written(), "end"));
    try std.testing.expectEqual(@as(u64, "{\"type\":\"begin\",\"data\":{\"path\":null}}\n".len), always.stats.bytes_printed);
    var binary_output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer binary_output.deinit();
    var binary = Json.init(std.testing.allocator, &binary_output.writer, null, .{ .matcher = &matcher });
    defer binary.deinit();
    try std.testing.expect(try Json.emit(&binary, .{ .kind = .binary, .byte_offset = 7 }));
    _ = try Json.emit(&binary, .{ .kind = .match, .bytes = "alpha\n", .line_number = 1 });
    try binary.finish(.{ .matched_lines = 1, .bytes_searched = 7, .binary_offset = 7 }, 0);
    try std.testing.expectEqual(@as(usize, 1), try recordCount(binary_output.written(), "match"));
    var end = try parsedRecord(binary_output.written(), 2);
    defer end.deinit();
    try std.testing.expectEqual(@as(i64, 7), end.value.object.get("data").?.object.get("binary_offset").?.integer);
}

fn allocationTest(allocator: std.mem.Allocator) !void {
    var matcher = try Matcher.init(std.testing.allocator, &.{"\xff"}, .{ .fixed_strings = true, .unicode = false });
    defer matcher.deinit();
    var replacement = try Replacement.init(std.testing.allocator, "$0");
    defer replacement.deinit();
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var json = Json.init(allocator, &output.writer, "path-\xff.txt", .{ .matcher = &matcher, .replacement = &replacement });
    defer json.deinit();
    _ = try Json.emit(&json, .{ .kind = .match, .bytes = "pre\xff alpha\n", .line_number = 1 });
    try json.finish(.{ .matched_lines = 1, .bytes_searched = 11 }, 0);
    var record = try parsedRecord(output.written(), 1);
    defer record.deinit();
    const submatch = record.value.object.get("data").?.object.get("submatches").?.array.items[0].object;
    try std.testing.expectEqualStrings("/w==", submatch.get("match").?.object.get("bytes").?.string);
    try std.testing.expectEqualStrings("/w==", submatch.get("replacement").?.object.get("bytes").?.string);
}

test "JSON arbitrary-byte replacement and allocation failures clean up all buffers" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationTest, .{});
}

test "JSON callback bytes can be recycled immediately and external writes keep their error" {
    var matcher = try Matcher.init(std.testing.allocator, &.{"alpha"}, .{});
    defer matcher.deinit();
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var json = Json.init(std.testing.allocator, &output.writer, null, .{ .matcher = &matcher });
    defer json.deinit();
    var line = "alpha\n".*;
    _ = try Json.emit(&json, .{ .kind = .match, .bytes = &line, .line_number = 1 });
    @memset(&line, 'X');
    try json.finish(.{ .matched_lines = 1, .bytes_searched = line.len }, 0);
    var record = try parsedRecord(output.written(), 1);
    defer record.deinit();
    try std.testing.expectEqualStrings("alpha\n", record.value.object.get("data").?.object.get("lines").?.object.get("text").?.string);
    var no_space: [0]u8 = .{};
    var failed_writer = std.Io.Writer.fixed(&no_space);
    var failed = Json.init(std.testing.allocator, &failed_writer, null, .{ .matcher = &matcher });
    defer failed.deinit();
    try std.testing.expectError(error.WriteFailed, Json.emit(&failed, .{ .kind = .match, .bytes = "alpha\n", .line_number = 1 }));
}
