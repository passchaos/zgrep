const std = @import("std");
const zgrep = @import("zgrep");
const Options = @import("options.zig").Options;
const patterns = @import("patterns.zig");
const file_search = @import("file_search.zig");
const parallel = @import("parallel.zig");
const stdout_identity = @import("stdout_identity.zig");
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
    var pattern_failure: patterns.Failure = .{};
    var loaded_patterns = patterns.load(&options, init.io, &pattern_failure) catch |err| {
        const message: ?[]const u8 = switch (err) {
            error.StdinAlreadyConsumed => "zgrep: stdin has already been consumed\n",
            error.StdinSearchConflict => "zgrep: attempted to read patterns or input file paths from stdin while also searching stdin\n",
            else => null,
        };
        if (message) |bytes| {
            try std.Io.File.stderr().writeStreamingAll(init.io, bytes);
        } else if (pattern_failure.path) |path| {
            try diagnosticLine(init.io, path, err, pattern_failure.line);
        } else return err;
        return 2;
    };
    defer loaded_patterns.deinit();
    if (options.mode != .files and (options.search.max_count == 0 or (options.patterns.items.len == 0 and !options.search.invert))) return 1;
    var implicit_cwd = false;
    if (options.paths.items.len == 0) {
        implicit_cwd = options.mode == .files or loaded_patterns.stdin_consumed or !(try isReadableStdin(init.io));
        try options.paths.append(allocator, if (implicit_cwd) "." else "-");
    }
    if (options.mode != .files) options.walk.exclude_file = try stdout_identity.get(output.file, init.io);
    var filename = options.filename orelse (options.paths.items.len > 1);
    var directory_root = false;
    for (options.paths.items) |path| {
        if (std.mem.eql(u8, path, "-")) continue;
        const stat = std.Io.Dir.cwd().statFile(init.io, path, .{}) catch continue;
        if (stat.kind == .directory) {
            directory_root = true;
            if (options.filename == null) filename = true;
        }
    }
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
    if (options.threads == 0) {
        if (init.environ_map.get("RIPGREP_THREADS")) |value| options.threads = std.fmt.parseInt(usize, value, 10) catch return error.InvalidThreadCount;
    }
    const requested = if (options.sort_path) 1 else options.threads;
    const config = file_search.Config{ .options = &options, .input = input_options, .filename = filename, .strip_cwd_prefix = implicit_cwd };
    if (directory_root) {
        const result = try parallel.runRoots(init.gpa, init.io, config, options.paths.items, writer, requested);
        defer if (result.footer_separator) |bytes| init.gpa.free(bytes);
        if (result.output_failed) {
            if (output.err) |cause| if (cause == error.BrokenPipe) return exitStatus(options.quiet, result.any_match, result.any_error);
            return error.WriteFailed;
        }
        return finishOutput(init.io, &options, output, started, result.statistics, result.any_match, result.any_error, result.footer_separator);
    }
    var files = try zgrep.walk.collect(allocator, init.io, options.paths.items, options.walk);
    defer files.deinit();
    var any_error = false;
    for (files.issues.items) |issue| {
        if (issue.fatal) any_error = true;
    }
    if (!options.no_messages) {
        for (files.issues.items) |issue| try diagnosticLine(init.io, issue.path, issue.err, issue.line);
    }
    if (options.mode == .files) {
        if (!options.quiet) for (files.paths.items) |path| {
            const display_path = file_search.displayPath(config, path);
            try writer.writeAll(display_path);
            try writer.writeByte(if (options.null_filename) 0 else '\n');
        };
        try writer.flush();
        return exitStatus(options.quiet, files.paths.items.len > 0, any_error);
    }
    var aggregate: zgrep.printer.Statistics = .{};
    var any_match = false;
    var footer_separator: ?[]const u8 = null;
    defer if (footer_separator) |bytes| init.gpa.free(bytes);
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
    return finishOutput(init.io, &options, output, started, aggregate, any_match, any_error, footer_separator);
}

fn finishOutput(io: std.Io, options: *const Options, output: *std.Io.File.Writer, started: std.Io.Timestamp, aggregate: zgrep.printer.Statistics, any_match: bool, any_error: bool, footer_separator: ?[]const u8) !u8 {
    const writer = &output.interface;
    // Finish file output before statistics, whose errors the reference ignores.
    // This keeps a closed pipe during search distinct from a footer-only error.
    writer.flush() catch |err| {
        if (output.err) |cause| if (cause == error.BrokenPipe) return exitStatus(options.quiet, any_match, any_error);
        return err;
    };
    const status = exitStatus(options.quiet, any_match, any_error);
    if (options.mode == .files) return status;
    if (options.mode == .json) {
        zgrep.printer.Json.writeSummary(writer, aggregate, file_search.elapsedNs(started, io)) catch {};
        writer.flush() catch {};
    } else if (options.statistics) {
        if (footer_separator) |separator| writer.writeAll(separator) catch {};
        file_search.writeStatistics(writer, aggregate, file_search.elapsedNs(started, io)) catch {};
        writer.flush() catch {};
    }
    return status;
}

fn exitStatus(quiet: bool, matched: bool, failed: bool) u8 {
    return if (quiet and matched) 0 else if (failed) 2 else if (matched) 0 else 1;
}

fn isReadableStdin(io: std.Io) std.Io.Cancelable!bool {
    const stdin = std.Io.File.stdin();
    const tty = try stdin.isTty(io);
    if (tty) return false;
    const stat = stdin.stat(io) catch |err| {
        if (err == error.Canceled) return error.Canceled;
        return false;
    };
    return readableStdinKind(tty, stat.kind);
}

fn readableStdinKind(tty: bool, kind: ?std.Io.File.Kind) bool {
    if (tty) return false;
    return switch (kind orelse return false) {
        .file, .named_pipe, .unix_domain_socket => true,
        else => false,
    };
}

test "implicit stdin accepts streams and files while devices choose cwd" {
    for (std.enums.values(std.Io.File.Kind)) |kind| {
        const expected = kind == .file or kind == .named_pipe or kind == .unix_domain_socket;
        try std.testing.expectEqual(expected, readableStdinKind(false, kind));
        try std.testing.expect(!readableStdinKind(true, kind));
    }
    // Metadata failures use the same conservative cwd fallback as devices.
    try std.testing.expect(!readableStdinKind(false, null));
    try std.testing.expect(!readableStdinKind(true, null));
}

test "implicit stdin probes preserve cancellation and ignore metadata failures" {
    const Probe = struct {
        fn tty(_: ?*anyopaque, _: std.Io.File) std.Io.Cancelable!bool {
            return false;
        }
        fn canceledTty(_: ?*anyopaque, _: std.Io.File) std.Io.Cancelable!bool {
            return error.Canceled;
        }
        fn canceledStat(_: ?*anyopaque, _: std.Io.File) std.Io.File.StatError!std.Io.File.Stat {
            return error.Canceled;
        }
        fn failedStat(_: ?*anyopaque, _: std.Io.File) std.Io.File.StatError!std.Io.File.Stat {
            return error.AccessDenied;
        }
    };
    var vtable = std.testing.io.vtable.*;
    const io = std.Io{ .userdata = std.testing.io.userdata, .vtable = &vtable };
    vtable.fileIsTty = Probe.canceledTty;
    try std.testing.expectError(error.Canceled, isReadableStdin(io));
    vtable.fileIsTty = Probe.tty;
    vtable.fileStat = Probe.canceledStat;
    try std.testing.expectError(error.Canceled, isReadableStdin(io));
    vtable.fileStat = Probe.failedStat;
    try std.testing.expect(!(try isReadableStdin(io)));
}

test {
    _ = @import("file_search.zig");
    _ = @import("file_output.zig");
    _ = @import("options.zig");
    _ = @import("patterns.zig");
    _ = @import("parallel.zig");
    _ = @import("stdout_identity.zig");
}
