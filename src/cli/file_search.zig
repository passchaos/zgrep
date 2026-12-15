//! One file's search and output lifecycle, shared by serial and parallel CLI.
const std = @import("std");
const zgrep = @import("zgrep");
const Options = @import("options.zig").Options;
const Printer = zgrep.printer.Standard;

pub const Resources = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    matcher: *zgrep.Matcher,
    workspace: *zgrep.SearchWorkspace,
    replacer: ?*zgrep.printer.Replacer = null,
    cancellation: ?*const zgrep.CancellationToken = null,
};

pub const Config = struct {
    options: *const Options,
    input: zgrep.input.Options,
    filename: bool,
    /// Implicit cwd searches print paths without the leading './'.
    strip_cwd_prefix: bool = false,
};

pub const Result = struct {
    search: zgrep.Stats,
    statistics: zgrep.printer.Statistics = .{},
    matched: bool,
    emitted: bool,
};

pub fn displayPath(config: Config, path: []const u8) []const u8 {
    return if (std.mem.eql(u8, path, "-")) "<stdin>" else if (config.strip_cwd_prefix and std.mem.startsWith(u8, path, "./")) path[2..] else path;
}

pub fn run(resources: Resources, config: Config, path: []const u8, writer: *std.Io.Writer, inter_file_break: bool) !Result {
    const options = config.options;
    const matcher = resources.matcher;
    var search_options = options.search;
    search_options.cancellation = resources.cancellation orelse options.search.cancellation;
    search_options.multiline = matcher.multilineWithMatcher(search_options.terminator);
    if (options.binary_explicit == null and search_options.binary != .text) {
        var explicit = std.mem.eql(u8, path, "-");
        for (options.paths.items) |root| {
            if (std.mem.eql(u8, root, path)) explicit = true;
        }
        search_options.binary = if (explicit) .convert else .quit;
    }
    const searcher = zgrep.Searcher.init(resources.allocator, search_options);
    const started = std.Io.Clock.awake.now(resources.io);
    const display_path = displayPath(config, path);
    var counting = zgrep.printer.Counting.init(writer);
    var printer = Printer{
        .writer = if (options.statistics) &counting.writer else writer,
        .options = .{
            .search = search_options,
            .line_number = options.line_number,
            .byte_offset = options.byte_offset,
            .column = options.column,
            .only_matching = options.only_matching,
            .null_filename = options.null_filename,
            .statistics = options.statistics,
            .context_separator = options.context_separator,
        },
        .path = display_path,
        .filename = config.filename,
        .matcher = matcher,
        .replacer = resources.replacer,
        .binary_policy = search_options.binary,
        .inter_file_break = inter_file_break,
    };
    // Summary printers rediscover matches in the complete event context.
    // Keep assertion-free line counters on their fused search path.
    const fixed_line_count = !options.statistics and resources.replacer == null and matcher.canCountFixedInLine();
    const summary_count = !options.quiet and
        (options.mode == .count_matches or (options.mode == .count and (options.only_matching or search_options.multiline))) and
        (search_options.multiline or (!matcher.canReuseLineMatch() and !fixed_line_count));
    const use_json = summary_count or options.mode == .json or (options.statistics and (options.mode != .lines or options.quiet));
    var json = zgrep.printer.Json.init(resources.allocator, writer, display_path, .{
        .matcher = matcher,
        .line_number = options.json_line_number,
        .invert = search_options.invert,
        .terminator = search_options.terminator,
        .crlf = search_options.crlf,
        .multiline = search_options.multiline,
        .replacement = if (resources.replacer) |value| &value.replacement else null,
        .quiet = options.quiet or options.mode != .json,
    });
    defer json.deinit();
    const sink: ?zgrep.Sink = if (use_json)
        .{ .context = &json, .emit = if (options.mode == .json and !options.quiet) zgrep.printer.Json.emit else emitSummary }
    else if (options.mode == .lines and !options.quiet)
        .{ .context = &printer, .emit = Printer.emit }
    else
        null;
    const stats = if (search_options.multiline) blk: {
        var input = try zgrep.Input.loadWithCancellation(resources.allocator, resources.io, path, config.input, search_options.cancellation);
        defer input.deinit(resources.allocator);
        var decoded = try zgrep.encoding.decodeWithOptions(resources.allocator, input.bytes, .{ .encoding = search_options.encoding, .bom_sniffing = search_options.bom_sniffing });
        defer decoded.deinit(resources.allocator);
        printer.input = decoded.bytes;
        json.options.full_input = decoded.bytes;
        break :blk try searcher.searchDecodedSlice(matcher, decoded.bytes, sink);
    } else try searcher.searchPathWithWorkspace(resources.io, matcher, path, config.input, resources.workspace, sink);
    const elapsed = elapsedNs(started, resources.io);
    const binary_quit = search_options.binary == .quit and stats.binary_offset != null;
    const official_count = if (options.mode == .json and !options.quiet) json.selected_events else if (options.mode == .lines and !use_json and !options.quiet) printer.match_count else if (binary_quit) @as(u64, 0) else stats.match_groups;
    const matched = if (options.search.max_count == 0) false else if (options.mode == .files_without) official_count == 0 else official_count > 0;
    var statistics: zgrep.printer.Statistics = .{};
    if (use_json) {
        try json.finish(stats, elapsed);
        statistics = json.stats;
    } else if (options.mode == .lines and !options.quiet) {
        try printer.finishBinary(stats.binary_offset);
        if (options.statistics) statistics = .{
            .elapsed_ns = elapsed,
            .searches = 1,
            .searches_with_match = if (printer.match_count > 0) 1 else 0,
            .bytes_searched = stats.bytes_searched,
            .bytes_printed = counting.count,
            .matched_lines = printer.matched_lines,
            .matches = printer.matches,
        };
    }
    if (!options.quiet) switch (options.mode) {
        .count, .count_matches => if (!binary_quit and stats.matched_lines > 0) {
            if (config.filename) {
                try writer.writeAll(display_path);
                try writer.writeByte(if (options.null_filename) 0 else ':');
            }
            try writer.print("{d}", .{if (options.mode == .count and !options.only_matching and !search_options.multiline) stats.match_groups else if (summary_count) json.stats.matches else stats.matches});
            try printer.lineTerminator();
        },
        .files_with, .files_without => if (!binary_quit and matched) {
            try writer.writeAll(display_path);
            if (options.null_filename) try writer.writeByte(0) else try printer.lineTerminator();
        },
        else => {},
    };
    return .{ .search = stats, .statistics = statistics, .matched = matched, .emitted = printer.emitted or json.begin_printed };
}

pub fn initReplacer(allocator: std.mem.Allocator, options: *const Options) !?zgrep.printer.Replacer {
    const template = options.replacement orelse return null;
    var replacer = try zgrep.printer.Replacer.init(allocator, template);
    replacer.terminator = options.search.terminator;
    replacer.crlf = options.search.crlf;
    return replacer;
}

test "summary count rediscovers multiline source context and excludes CRLF raw duplicates" {
    for ([_]struct { input: []const u8, patterns: []const []const u8, word: bool = false, expected: []const u8 }{
        .{ .input = "a\r\nb", .patterns = &.{"(?:\\p{Co})*$"}, .expected = "1\r\n" },
        .{ .input = "a\r\nb\r\n", .patterns = &.{"(?:\\p{Co})*$"}, .expected = "2\r\n" },
        .{ .input = "a\n \n", .patterns = &.{ "(?-u:(?-u:^\\s))", "(?u:\\x61\\zfoo\\z)" }, .word = true, .expected = "1\r\n" },
    }) |example| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "input", .data = example.input });
        const path = try tmp.dir.realPathFileAlloc(std.testing.io, "input", std.testing.allocator);
        defer std.testing.allocator.free(path);
        var options = Options.init(std.testing.allocator);
        defer options.deinit();
        options.mode = .count_matches;
        options.match = .{ .multiline = true, .crlf = true, .word = example.word };
        options.search = .{ .multiline = true, .crlf = true, .count_matches = true, .binary = .text, .bom_sniffing = false };
        for (example.patterns) |pattern| try options.addPattern(pattern);
        var matcher = try zgrep.Matcher.init(std.testing.allocator, example.patterns, options.match);
        defer matcher.deinit();
        var workspace = zgrep.SearchWorkspace.init(std.testing.allocator);
        defer workspace.deinit();
        var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer output.deinit();
        const result = try run(.{ .allocator = std.testing.allocator, .io = std.testing.io, .matcher = &matcher, .workspace = &workspace }, .{ .options = &options, .input = .{ .mmap = .never }, .filename = false }, path, &output.writer, false);
        try std.testing.expect(result.matched);
        try std.testing.expectEqualStrings(example.expected, output.written());
    }
}

test "fixed line count agrees with summary rediscovery for word byte Unicode and CRLF" {
    for ([_]struct { input: []const u8, pattern: []const u8, word: bool = false, whole_line: bool = false, crlf: bool = false, expected: []const u8 }{
        .{ .input = "needle7 needle7 xneedle7\nneedle7\n", .pattern = "(?-u:needle7)", .word = true, .expected = "3\n" },
        .{ .input = "needle7 猫 xneedle7 猫x\n猫 needle7\n", .pattern = "(?-u:needle7|(?u:猫))", .word = true, .expected = "4\n" },
        .{ .input = "é\n", .pattern = "(?-u:\\xA9)", .expected = "1\n" },
        .{ .input = "foo\r\nfoo xx\r\nfoo\r", .pattern = "(?-u:foo)", .whole_line = true, .crlf = true, .expected = "2\r\n" },
        .{ .input = " \xff \r\n", .pattern = "(?-u:\\xFF)", .word = true, .crlf = true, .expected = "1\r\n" },
    }) |example| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "input", .data = example.input });
        const path = try tmp.dir.realPathFileAlloc(std.testing.io, "input", std.testing.allocator);
        defer std.testing.allocator.free(path);
        var options = Options.init(std.testing.allocator);
        defer options.deinit();
        options.mode = .count_matches;
        options.match = .{ .word = example.word, .whole_line = example.whole_line, .crlf = example.crlf };
        options.search = .{ .count_matches = true, .crlf = example.crlf, .binary = .text, .bom_sniffing = false };
        try options.addPattern(example.pattern);
        var matcher = try zgrep.Matcher.init(std.testing.allocator, &.{example.pattern}, options.match);
        defer matcher.deinit();
        try std.testing.expect(matcher.canCountFixedInLine());
        var workspace = zgrep.SearchWorkspace.init(std.testing.allocator);
        defer workspace.deinit();
        var fast = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer fast.deinit();
        var summary = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer summary.deinit();
        const resources: Resources = .{ .allocator = std.testing.allocator, .io = std.testing.io, .matcher = &matcher, .workspace = &workspace };
        const config: Config = .{ .options = &options, .input = .{ .mmap = .never }, .filename = false };
        const counted = try run(resources, config, path, &fast.writer, false);
        options.statistics = true;
        const rediscovered = try run(resources, config, path, &summary.writer, false);
        try std.testing.expectEqualStrings(example.expected, fast.written());
        try std.testing.expectEqualStrings(summary.written(), fast.written());
        try std.testing.expectEqual(counted.matched, rediscovered.matched);
        try std.testing.expectEqual(counted.search.matches, rediscovered.statistics.matches);
    }
}

pub fn elapsedNs(started: std.Io.Timestamp, io: std.Io) u64 {
    return @intCast(@max(0, started.durationTo(std.Io.Clock.awake.now(io)).nanoseconds));
}

fn emitSummary(context: ?*anyopaque, event: zgrep.Event) !bool {
    const json: *zgrep.printer.Json = @ptrCast(@alignCast(context.?));
    const events = json.selected_events;
    const matches = json.stats.matches;
    const keep_going = try zgrep.printer.Json.emit(context, event);
    if (json.selected_events > events and json.stats.matches == matches) json.stats.matches += 1;
    return keep_going;
}

pub fn writeStatistics(writer: *std.Io.Writer, stats: zgrep.printer.Statistics, total_ns: u64) !void {
    try writer.print("\n{d} matches\n{d} matched lines\n{d} files contained matches\n{d} files searched\n{d} bytes printed\n{d} bytes searched\n{d:.6} seconds spent searching\n{d:.6} seconds total\n", .{
        stats.matches,
        stats.matched_lines,
        stats.searches_with_match,
        stats.searches,
        stats.bytes_printed,
        stats.bytes_searched,
        @as(f64, @floatFromInt(stats.elapsed_ns)) / 1_000_000_000,
        @as(f64, @floatFromInt(total_ns)) / 1_000_000_000,
    });
}

pub fn diagnostic(io: std.Io, path: []const u8, err: anyerror) !void {
    return diagnosticLine(io, path, err, null);
}

pub fn diagnosticLine(io: std.Io, path: []const u8, err: anyerror, line: ?usize) !void {
    var buffer: [4096]u8 = undefined;
    const message = if (line) |number| std.fmt.bufPrint(&buffer, "zgrep: {s}:{d}: {s}\n", .{ path, number, @errorName(err) }) catch "zgrep: I/O error\n" else std.fmt.bufPrint(&buffer, "zgrep: {s}: {s}\n", .{ path, @errorName(err) }) catch "zgrep: I/O error\n";
    try std.Io.File.stderr().writeStreamingAll(io, message);
}
