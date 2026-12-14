const std = @import("std");
const zgrep = @import("zgrep");
const Options = @import("options.zig").Options;
const Printer = @import("printer.zig").Printer;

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
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const allocator = arena.allocator();
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, allocator);
    defer args.deinit();
    _ = args.next();
    var options = Options.init(allocator);
    defer options.deinit();
    try options.parse(&args);
    var output_buffer: [64 * 1024]u8 = undefined;
    var output = std.Io.File.stdout().writerStreaming(init.io, &output_buffer);
    const writer = &output.interface;
    if (options.help) {
        try writer.writeAll("Usage: zgrep [OPTIONS] PATTERN [PATH ...]\n\n-F fixed strings, -i ignore case, -S smart case, -w words, -x whole lines\n-n line numbers, -b byte offsets, --column, -o only matches\n-c count lines, --count-matches, -q quiet, -l files with matches\n-A/-B/-C NUM context, -m NUM max count, -v invert\n-e PATTERN, -f FILE, -g GLOB, --hidden, --no-ignore, --files\n-t TYPE, -T TYPE, --type-add DEF, --type-clear TYPE, --type-list\n--ignore-file FILE, --no-ignore-vcs, --no-ignore-parent, --iglob GLOB\n-E ENCODING (auto/none or a WHATWG label), --no-encoding resets auto\n-a search binary as text, --crlf, --null-data, -U multiline\n");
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
    var matcher = try zgrep.Matcher.init(init.gpa, options.patterns.items, options.match);
    defer matcher.deinit();
    var workspace = zgrep.SearchWorkspace.init(init.gpa);
    defer workspace.deinit();
    var any_match = false;
    var previous_output = false;
    for (files.paths.items) |path| {
        var search_options = options.search;
        if (options.binary_explicit == null and search_options.binary != .text) {
            var explicit = std.mem.eql(u8, path, "-");
            for (options.paths.items) |root| {
                if (std.mem.eql(u8, root, path)) explicit = true;
            }
            search_options.binary = if (explicit) .convert else .quit;
        }
        const searcher = zgrep.Searcher.init(init.gpa, search_options);
        var printer: Printer = .{ .writer = writer, .options = &options, .path = if (std.mem.eql(u8, path, "-")) "<stdin>" else path, .filename = filename, .matcher = &matcher, .binary_policy = search_options.binary };
        printer.inter_file_break = previous_output and (options.search.before_context > 0 or options.search.after_context > 0);
        const sink: ?zgrep.Sink = if (options.mode == .lines) .{ .context = &printer, .emit = Printer.emit } else null;
        var stats: zgrep.Stats = undefined;
        if (search_options.multiline) {
            // Multiline only-matching needs the full borrowed input for replay.
            var input = zgrep.Input.load(init.gpa, init.io, path, input_options) catch |err| {
                any_error = true;
                if (!options.no_messages) try diagnostic(init.io, path, err);
                continue;
            };
            defer input.deinit(init.gpa);
            var decoded = try zgrep.encoding.decodeWithOptions(init.gpa, input.bytes, .{ .encoding = search_options.encoding, .bom_sniffing = search_options.bom_sniffing });
            defer decoded.deinit(init.gpa);
            printer.input = decoded.bytes;
            stats = try searcher.searchDecodedSlice(&matcher, decoded.bytes, sink);
        } else {
            stats = searcher.searchPathWithWorkspace(init.io, &matcher, path, input_options, &workspace, sink) catch |err| {
                any_error = true;
                if (!options.no_messages) try diagnostic(init.io, path, err);
                continue;
            };
        }
        const binary_quit = search_options.binary == .quit and stats.binary_offset != null;
        const official_count = if (options.mode == .lines) printer.match_count else if (binary_quit) @as(u64, 0) else stats.match_groups;
        const matched = if (options.search.max_count == 0) false else if (options.mode == .files_without) official_count == 0 else official_count > 0;
        if (options.mode == .lines) try printer.finishBinary(stats.binary_offset);
        any_match = any_match or matched;
        switch (options.mode) {
            .count, .count_matches => if (!binary_quit and stats.matched_lines > 0) {
                if (filename) {
                    try writer.writeAll(printer.path);
                    try writer.writeByte(if (options.null_filename) 0 else ':');
                }
                try writer.print("{d}", .{if (options.mode == .count) stats.match_groups else stats.matches});
                try printer.lineTerminator();
            },
            .files_with, .files_without => if (!binary_quit and matched) {
                try writer.writeAll(printer.path);
                if (options.null_filename) try writer.writeByte(0) else try printer.lineTerminator();
            },
            .quiet => if (matched) {
                try writer.flush();
                return 0;
            },
            else => {},
        }
        previous_output = previous_output or printer.emitted;
    }
    try writer.flush();
    return if (any_error) 2 else if (any_match) 0 else 1;
}

fn diagnostic(io: std.Io, path: []const u8, err: anyerror) !void {
    return diagnosticLine(io, path, err, null);
}
fn diagnosticLine(io: std.Io, path: []const u8, err: anyerror, line: ?usize) !void {
    var buffer: [4096]u8 = undefined;
    const message = if (line) |number| std.fmt.bufPrint(&buffer, "zgrep: {s}:{d}: {s}\n", .{ path, number, @errorName(err) }) catch "zgrep: I/O error\n" else std.fmt.bufPrint(&buffer, "zgrep: {s}: {s}\n", .{ path, @errorName(err) }) catch "zgrep: I/O error\n";
    try std.Io.File.stderr().writeStreamingAll(io, message);
}
