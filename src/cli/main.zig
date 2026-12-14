const std = @import("std");
const zgrep = @import("zgrep");
const Options = @import("options.zig").Options;
const file_search = @import("file_search.zig");
const parallel = @import("parallel.zig");
const diagnostic = file_search.diagnostic;
const diagnosticLine = file_search.diagnosticLine;

pub fn main(init: std.process.Init) void {
    const status = run(init) catch |err| blk: {
        var buffer: [1024]u8 = undefined;
        const message = std.fmt.bufPrint(&buffer, "zgrep: {s}\n", .{@errorName(err)}) catch "zgrep: error\n";
        std.Io.File.stderr().writeStreamingAll(init.io, message) catch {};
        break :blk @as(u8, 2);
    };
    std.process.exit(status);
}

fn run(init: std.process.Init) !u8 {
    const started = std.Io.Clock.awake.now(init.io);
    // Match termcolor's default block buffer for serial pipe completion.
    var output_buffer: [8 * 1024]u8 = undefined;
    var output = std.Io.File.stdout().writerStreaming(init.io, &output_buffer);
    return runWithOutput(init, &output, started) catch |err| {
        if (output.err) |cause| if (cause == error.BrokenPipe) return 0;
        return err;
    };
}

fn runWithOutput(init: std.process.Init, output: *std.Io.File.Writer, started: std.Io.Timestamp) !u8 {
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const allocator = arena.allocator();
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, allocator);
    defer args.deinit();
    _ = args.next();
    var options = Options.init(allocator);
    defer options.deinit();
    try options.parse(&args);
    const writer = &output.interface;
    if (options.help) {
        try writer.writeAll("Usage: zgrep [OPTIONS] PATTERN [PATH ...]\n\n-F fixed strings, -i ignore case, -S smart case, -w words, -x whole lines\n-n line numbers, -b byte offsets, --column, -o only matches\n-c count lines, --count-matches, -q quiet, -l files with matches\n--json structured output, --stats search statistics, -r/--replace TEXT\n-j NUM threads (0 auto), --sort path/none\n-A/-B/-C NUM context, -m NUM max count, -v invert\n-e PATTERN, -f FILE, -g GLOB, --hidden, --no-ignore, --files\n-t TYPE, -T TYPE, --type-add DEF, --type-clear TYPE, --type-list\n--ignore-file FILE, --no-ignore-vcs, --no-ignore-parent, --iglob GLOB\n-E ENCODING (auto/none or a WHATWG label), --no-encoding resets auto\n-a search binary as text, --crlf, --null-data, -U multiline\n");
        try writer.flush();
        return 0;
    }
    if (options.version) {
        try writer.writeAll("zgrep 0.1.0 (Zig 0.16)\n");
        try writer.flush();
        return 0;
    }
    var file_types: ?zgrep.Types = null;
    defer if (file_types) |*matcher| matcher.deinit();
    if (options.type_list or options.type_changes.items.len > 0) {
        file_types = try zgrep.Types.init(init.gpa);
        const matcher = &file_types.?;
        for (options.type_changes.items) |change| switch (change) {
            .add => |definition| try matcher.add(definition),
            .clear => |name| try matcher.clear(name),
            .select => |name| try matcher.select(name, false),
            .negate => |name| try matcher.select(name, true),
        };
        try matcher.validateSelections();
        if (options.type_list) {
            try matcher.writeList(writer);
            try writer.flush();
            return 0;
        }
        options.walk.types = matcher;
    }
    options.walk.environment = init.environ_map;
    for (options.pattern_files.items) |path| {
        const data = try std.Io.Dir.cwd().readFileAlloc(init.io, path, allocator, .unlimited);
        if (data.len != 0) {
            var lines = std.mem.splitScalar(u8, data, '\n');
            while (lines.next()) |line| {
                if (line.len == 0 and lines.index == null and data[data.len - 1] == '\n') break;
                try options.patterns.append(allocator, std.mem.trimEnd(u8, line, "\r"));
            }
        }
    }
    if (options.mode != .files and options.patterns.items.len == 0 and options.pattern_files.items.len == 0) return error.MissingPattern;
    if (options.mode != .files and options.search.max_count == 0) return 1;
    if (options.paths.items.len == 0) {
        const stdin_tty = try std.Io.File.stdin().isTty(init.io);
        try options.paths.append(allocator, if (stdin_tty or options.mode == .files) "." else "-");
    }
    var filename = options.filename orelse (options.paths.items.len > 1);
    if (options.filename == null) {
        for (options.paths.items) |path| {
            if (std.mem.eql(u8, path, "-")) continue;
            const stat = std.Io.Dir.cwd().statFile(init.io, path, .{}) catch continue;
            if (stat.kind == .directory) filename = true;
        }
    }
    var files = try zgrep.walk.collect(allocator, init.io, options.paths.items, options.walk);
    defer files.deinit();
    var input_options = options.input;
    if (input_options.mmap == .auto) {
        var map_files = options.paths.items.len <= 10;
        for (options.paths.items) |path| {
            if (std.mem.eql(u8, path, "-")) continue;
            const stat = std.Io.Dir.cwd().statFile(init.io, path, .{}) catch {
                map_files = false;
                continue;
            };
            if (stat.kind != .file) map_files = false;
        }
        input_options.mmap = if (map_files) .always else .never;
    }
    var any_error = false;
    for (files.issues.items) |issue| {
        if (issue.fatal) any_error = true;
    }
    if (!options.no_messages) {
        for (files.issues.items) |issue| try diagnosticLine(init.io, issue.path, issue.err, issue.line);
    }
    if (options.mode == .files) {
        for (files.paths.items) |path| {
            try writer.writeAll(path);
            try writer.writeByte(if (options.null_filename) 0 else '\n');
        }
        try writer.flush();
        return if (any_error) 2 else if (files.paths.items.len == 0) 1 else 0;
    }
    var aggregate: zgrep.printer.Statistics = .{};
    var any_match = false;
    var footer_separator: ?[]const u8 = null;
    defer if (footer_separator) |bytes| init.gpa.free(bytes);
    const config = file_search.Config{ .options = &options, .input = input_options, .filename = filename };
    if (options.threads == 0) {
        if (init.environ_map.get("RIPGREP_THREADS")) |value| options.threads = std.fmt.parseInt(usize, value, 10) catch return error.InvalidThreadCount;
    }
    const requested = if (options.sort_path) 1 else options.threads;
    if (zgrep.parallel.workerCount(files.paths.items, requested) > 1) {
        const result = try parallel.run(init.gpa, init.io, config, files.paths.items, writer, requested);
        aggregate = result.statistics;
        any_match = result.any_match;
        any_error = any_error or result.any_error;
        footer_separator = result.footer_separator;
        if (result.output_failed) {
            if (output.err) |cause| if (cause == error.BrokenPipe) return exitStatus(options.quiet, any_match, any_error);
            return error.WriteFailed;
        }
    } else {
        var matcher = try zgrep.Matcher.init(init.gpa, options.patterns.items, options.match);
        defer matcher.deinit();
        var workspace = zgrep.SearchWorkspace.init(init.gpa);
        defer workspace.deinit();
        var replacer = try file_search.initReplacer(init.gpa, &options);
        defer if (replacer) |*value| value.deinit();
        const resources = file_search.Resources{
            .allocator = init.gpa,
            .io = init.io,
            .matcher = &matcher,
            .workspace = &workspace,
            .replacer = if (replacer) |*value| value else null,
        };
        var previous_output = false;
        for (files.paths.items) |path| {
            const result = file_search.run(resources, config, path, writer, previous_output and (options.search.before_context > 0 or options.search.after_context > 0)) catch |err| {
                if (output.err) |cause| if (cause == error.BrokenPipe) return exitStatus(options.quiet, any_match, any_error);
                if (output.err != null) return err;
                any_error = true;
                if (!options.no_messages) try diagnostic(init.io, path, err);
                continue;
            };
            aggregate.add(result.statistics);
            any_match = any_match or result.matched;
            previous_output = previous_output or result.emitted;
            if (options.quiet and result.matched and !options.statistics and options.mode != .json) {
                try writer.flush();
                return 0;
            }
        }
    }
    // Finish file output before statistics, whose errors the reference ignores.
    // This keeps a closed pipe during search distinct from a footer-only error.
    writer.flush() catch |err| {
        if (output.err) |cause| if (cause == error.BrokenPipe) return exitStatus(options.quiet, any_match, any_error);
        return err;
    };
    const status = exitStatus(options.quiet, any_match, any_error);
    if (options.mode == .json) {
        zgrep.printer.Json.writeSummary(writer, aggregate, file_search.elapsedNs(started, init.io)) catch {};
        writer.flush() catch {};
    } else if (options.statistics) {
        if (footer_separator) |separator| writer.writeAll(separator) catch {};
        file_search.writeStatistics(writer, aggregate, file_search.elapsedNs(started, init.io)) catch {};
        writer.flush() catch {};
    }
    return status;
}

fn exitStatus(quiet: bool, matched: bool, failed: bool) u8 {
    return if (quiet and matched) 0 else if (failed) 2 else if (matched) 0 else 1;
}

test {
    _ = @import("file_output.zig");
    _ = @import("options.zig");
    _ = @import("parallel.zig");
}
