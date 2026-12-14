//! Reuse one printer/replacement lane per bounded library worker. Worker lanes
//! aggregate statistics. Requested parallel output commits whole files as
//! ready; requested serial output writes through the serial printer.
const std = @import("std");
const zgrep = @import("zgrep");
const file_search = @import("file_search.zig");
const file_output = @import("file_output.zig");
const default_output_limit = 256 * 1024;

const Lane = struct {
    initialized: bool align(std.atomic.cache_line) = false,
    storage: std.ArrayList(u8) = .empty,
    replacer: ?zgrep.printer.Replacer = null,
    statistics: zgrep.printer.Statistics = .{},

    fn deinit(self: *Lane, allocator: std.mem.Allocator) void {
        self.storage.deinit(allocator);
        if (self.replacer) |*value| value.deinit();
    }
};

const Context = struct {
    config: file_search.Config,
    shared: *file_output.Shared,
    lanes: []Lane,
    any_error: std.atomic.Value(bool) = .init(false),
    diagnostic_mutex: std.Io.Mutex = .init,
    serial: bool = false,
    previous_output: bool = false,

    fn process(context: ?*anyopaque, worker: *zgrep.parallel.Worker, _: usize, path: []const u8) !zgrep.parallel.ProcessResult {
        const self: *Context = @ptrCast(@alignCast(context.?));
        const lane = &self.lanes[worker.id];
        if (self.serial) return self.processSerial(worker, lane, path);
        var output = file_output.Output.init(self.shared, worker.allocator, &lane.storage, default_output_limit);
        const result = self.search(worker, lane, path, &output.writer, false) catch |err| {
            output.finish() catch |write_err| {
                worker.cancellation.cancel();
                return write_err;
            };
            if (err == error.Canceled and worker.cancellation.isCanceled()) {
                return .{ .stats = .{ .stopped = true }, .matched = false };
            }
            const failure = output.failure orelse err;
            if (failure == error.WriteFailed) worker.cancellation.cancel();
            return failure;
        };
        output.finish() catch |err| {
            worker.cancellation.cancel();
            return err;
        };
        lane.statistics.add(result.statistics);
        return .{ .stats = result.search, .matched = result.matched };
    }

    fn processSerial(self: *Context, worker: *zgrep.parallel.Worker, lane: *Lane, path: []const u8) !zgrep.parallel.ProcessResult {
        const options = self.config.options;
        const inter_file_break = self.previous_output and (options.search.before_context > 0 or options.search.after_context > 0);
        const result = self.search(worker, lane, path, self.shared.writer, inter_file_break) catch |err| {
            if (err == error.WriteFailed) {
                self.shared.mutex.lockUncancelable(self.shared.io);
                self.shared.failed = true;
                self.shared.mutex.unlock(self.shared.io);
                worker.cancellation.cancel();
            }
            if (err == error.Canceled and worker.cancellation.isCanceled()) return .{ .stats = .{ .stopped = true }, .matched = false };
            return err;
        };
        lane.statistics.add(result.statistics);
        self.previous_output = self.previous_output or result.emitted;
        return .{ .stats = result.search, .matched = result.matched };
    }

    fn search(self: *Context, worker: *zgrep.parallel.Worker, lane: *Lane, path: []const u8, writer: *std.Io.Writer, inter_file_break: bool) !file_search.Result {
        const options = self.config.options;
        if (options.mode == .files) {
            if (!options.quiet) {
                const display_path = if (self.config.strip_cwd_prefix and std.mem.startsWith(u8, path, "./")) path[2..] else path;
                try writer.writeAll(display_path);
                try writer.writeByte(if (options.null_filename) 0 else '\n');
            }
            return .{ .search = .{}, .matched = true, .emitted = !options.quiet };
        }
        if (!lane.initialized) {
            lane.replacer = try file_search.initReplacer(worker.allocator, options);
            lane.initialized = true;
        }
        return file_search.run(.{
            .allocator = worker.allocator,
            .io = worker.io,
            .matcher = worker.matcher,
            .workspace = worker.workspace,
            .replacer = if (lane.replacer) |*value| value else null,
            // In the serial CLI no other worker can cancel the local token
            // during this file's internal callbacks. Explicit parent tokens
            // still use the worker token; I/O cancellation remains in the I/O.
            .cancellation = if (self.serial and options.search.cancellation == null) null else worker.cancellation,
        }, self.config, path, writer, inter_file_break);
    }

    fn issue(context: ?*anyopaque, value: zgrep.walk.Issue) !bool {
        const self: *Context = @ptrCast(@alignCast(context.?));
        // Output failures are handled by main, which knows the underlying
        // stdout error and preserves the accepted BrokenPipe exit behavior.
        if (value.err == error.WriteFailed) {
            self.shared.mutex.lockUncancelable(self.shared.io);
            const output_failed = self.shared.failed;
            self.shared.mutex.unlock(self.shared.io);
            if (output_failed) return true;
        }
        if (value.fatal) self.any_error.store(true, .monotonic);
        if (!self.config.options.no_messages) {
            self.diagnostic_mutex.lockUncancelable(self.shared.io);
            defer self.diagnostic_mutex.unlock(self.shared.io);
            try file_search.diagnosticLine(self.shared.io, value.path, value.err, value.line);
        }
        return true;
    }
};

pub const Result = struct {
    statistics: zgrep.printer.Statistics = .{},
    any_match: bool = false,
    any_error: bool = false,
    footer_separator: ?[]const u8 = null,
    output_failed: bool = false,
};

pub fn run(allocator: std.mem.Allocator, io: std.Io, config: file_search.Config, paths: []const []const u8, writer: *std.Io.Writer, workers: usize) !Result {
    const count = zgrep.parallel.workerCount(paths, workers);
    const lanes = try allocator.alloc(Lane, count);
    @memset(lanes, .{});
    defer {
        for (lanes) |*lane| lane.deinit(allocator);
        allocator.free(lanes);
    }
    const file_separator = try separator(allocator, config);
    errdefer if (file_separator) |bytes| allocator.free(bytes);
    var shared = file_output.Shared{ .io = io, .writer = writer, .separator = file_separator };
    var context = Context{ .config = config, .shared = &shared, .lanes = lanes };
    const options = config.options;
    var report = try zgrep.parallel.searchPaths(allocator, io, options.patterns.items, paths, workerOptions(config, workers), .{ .context = &context, .process = Context.process });
    defer report.deinit();
    var result = Result{ .any_match = report.any_match or (shared.failed and shared.printed), .output_failed = shared.failed };
    for (lanes) |lane| result.statistics.add(lane.statistics);
    for (report.results, paths) |job, path| switch (job) {
        .searched => {},
        .failed => |err| {
            if (err == error.WriteFailed and shared.failed) continue;
            result.any_error = true;
            if (!options.no_messages) try file_search.diagnostic(io, path, err);
        },
        .skipped => {},
    };
    if (options.statistics and options.mode != .json and shared.printed) result.footer_separator = shared.separator;
    if (result.footer_separator == null) {
        if (file_separator) |bytes| allocator.free(bytes);
    }
    return result;
}

/// Discover directory roots while bounded workers consume their files. No
/// array grows with the number of discovered paths or completed searches.
pub fn runRoots(allocator: std.mem.Allocator, io: std.Io, config: file_search.Config, roots: []const []const u8, writer: *std.Io.Writer, workers: usize) !Result {
    const count = zgrep.parallel.rootWorkerCount(roots, workers);
    const serial = serialRootOutput(workers);
    const lanes = try allocator.alloc(Lane, count);
    @memset(lanes, .{});
    defer {
        for (lanes) |*lane| lane.deinit(allocator);
        allocator.free(lanes);
    }
    // Requested serial output keeps inter-file breaks inside each printer.
    // Stdin can limit execution to one worker while output remains parallel.
    const file_separator = if (serial) null else try separator(allocator, config);
    errdefer if (file_separator) |bytes| allocator.free(bytes);
    var shared = file_output.Shared{ .io = io, .writer = writer, .separator = file_separator };
    var context = Context{ .config = config, .shared = &shared, .lanes = lanes, .serial = serial };
    const options = config.options;
    var walk = options.walk;
    walk.sort = options.sort_path;
    // Listing files neither compiles patterns nor initializes replacements.
    const patterns: []const []const u8 = if (options.mode == .files) &.{} else options.patterns.items;
    const report = try zgrep.parallel.searchRoots(allocator, io, patterns, roots, .{
        .parallel = workerOptions(config, workers),
        .walk = walk,
        .issues = .{ .context = &context, .emit = Context.issue },
    }, .{ .context = &context, .process = Context.process });
    var result = Result{
        // Serial output may fail midway through the first file. Only files
        // whose callbacks completed contribute to the serial match status.
        .any_match = report.any_match or (!serial and shared.failed and shared.printed),
        .any_error = context.any_error.load(.monotonic),
        .output_failed = shared.failed,
    };
    for (lanes) |lane| result.statistics.add(lane.statistics);
    if (options.statistics and options.mode != .json and shared.printed) result.footer_separator = shared.separator;
    if (result.footer_separator == null) {
        if (file_separator) |bytes| allocator.free(bytes);
    }
    return result;
}

fn serialRootOutput(workers: usize) bool {
    const requested = if (workers == 0) @min(@as(usize, 12), std.Thread.getCpuCount() catch 1) else workers;
    return requested <= 1;
}

fn workerOptions(config: file_search.Config, workers: usize) zgrep.parallel.Options {
    const options = config.options;
    return .{
        .match = options.match,
        .search = options.search,
        .input = config.input,
        .workers = workers,
        .stop_on_match = options.quiet and (options.mode == .files or (!options.statistics and options.mode != .json)),
        // std.process.Init.gpa is documented as threadsafe. All buffers in
        // this CLI stay owned by that allocator until the batch has joined.
        .allocator_thread_safe = true,
    };
}

fn separator(allocator: std.mem.Allocator, config: file_search.Config) !?[]u8 {
    const options = config.options;
    if (options.mode != .lines or (options.search.before_context == 0 and options.search.after_context == 0)) return null;
    const bytes = options.context_separator orelse return null;
    // termcolor BufferWriter appends LF even for CRLF/NUL search records.
    return try std.fmt.allocPrint(allocator, "{s}\n", .{bytes});
}

test "parallel context output excludes external separators and returns owned footer bytes" {
    const allocator = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var owned: [3][:0]u8 = undefined;
    var paths: [3][]const u8 = undefined;
    var count: usize = 0;
    defer for (owned[0..count]) |path| allocator.free(path);
    for (&owned, &paths, 0..) |*path, *borrowed, index| {
        var buffer: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&buffer, "file-{d}", .{index});
        try temporary.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = "needle\nno\n" });
        path.* = try temporary.dir.realPathFileAlloc(std.testing.io, name, allocator);
        borrowed.* = path.*;
        count += 1;
    }
    var options = @import("options.zig").Options.init(allocator);
    defer options.deinit();
    try options.addPattern("needle");
    options.statistics = true;
    options.context_separator = "@@";
    options.search.before_context = 1;
    options.search.after_context = 1;
    options.search.count_matches = true;
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const result = try run(allocator, std.testing.io, .{ .options = &options, .input = .{}, .filename = true }, &paths, &output.writer, 4);
    defer if (result.footer_separator) |bytes| allocator.free(bytes);
    try std.testing.expect(result.any_match and !result.any_error);
    try std.testing.expectEqual(@as(u64, 3), result.statistics.searches);
    try std.testing.expectEqual(@as(u64, 3), result.statistics.matches);
    try std.testing.expectEqual(@as(u64, output.written().len - 6), result.statistics.bytes_printed);
    try std.testing.expectEqualStrings("@@\n", result.footer_separator.?);
    try output.writer.writeAll(result.footer_separator.?);
    try file_search.writeStatistics(&output.writer, result.statistics, 0);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "@@\n\n3 matches\n") != null);
}

test "dynamic directory CLI preserves context statistics and lists filtered files" {
    const allocator = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{ .iterate = true });
    defer temporary.cleanup();
    try temporary.dir.createDirPath(std.testing.io, "nested");
    const first = "a before\nneedle a\na after\na gap\na gap\nneedle again\na tail\n";
    const second = "b before\nneedle b\nb after\n";
    const relative_paths = [_][]const u8{ "a.txt", "nested/b.txt", "miss.txt", "empty.txt" };
    const contents = [_][]const u8{ first, second, "miss\n", "" };
    for (relative_paths, contents) |path, bytes| try temporary.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = bytes });
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = ".ignore", .data = "ignored.txt\n" });
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "ignored.txt", .data = "needle ignored\n" });
    const root = try temporary.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    var owned_paths: [relative_paths.len][]u8 = undefined;
    var initialized: usize = 0;
    defer for (owned_paths[0..initialized]) |path| allocator.free(path);
    for (relative_paths, &owned_paths) |relative, *path| {
        path.* = try std.fs.path.join(allocator, &.{ root, relative });
        initialized += 1;
    }
    const first_block = try std.fmt.allocPrint(allocator, "{s}-a before\n{s}:needle a\n{s}-a after\n@@\n{s}-a gap\n{s}:needle again\n{s}-a tail\n", .{ owned_paths[0], owned_paths[0], owned_paths[0], owned_paths[0], owned_paths[0], owned_paths[0] });
    defer allocator.free(first_block);
    const second_block = try std.fmt.allocPrint(allocator, "{s}-b before\n{s}:needle b\n{s}-b after\n", .{ owned_paths[1], owned_paths[1], owned_paths[1] });
    defer allocator.free(second_block);
    var options = @import("options.zig").Options.init(allocator);
    defer options.deinit();
    try options.addPattern("needle");
    options.statistics = true;
    options.context_separator = "@@";
    options.search.before_context = 1;
    options.search.after_context = 1;
    options.search.count_matches = true;
    options.search.line_number = true;
    for ([_]usize{ 1, 4 }) |workers| {
        var output: std.Io.Writer.Allocating = .init(allocator);
        defer output.deinit();
        const result = try runRoots(allocator, std.testing.io, .{ .options = &options, .input = .{}, .filename = true }, &.{root}, &output.writer, workers);
        defer if (result.footer_separator) |bytes| allocator.free(bytes);
        try std.testing.expect(result.any_match and !result.any_error and !result.output_failed);
        try std.testing.expectEqual(@as(u64, 4), result.statistics.searches);
        try std.testing.expectEqual(@as(u64, 2), result.statistics.searches_with_match);
        try std.testing.expectEqual(@as(u64, 3), result.statistics.matches);
        try std.testing.expectEqual(@as(u64, 3), result.statistics.matched_lines);
        try std.testing.expectEqual(@as(u64, first.len + second.len + contents[2].len), result.statistics.bytes_searched);
        if (workers == 1) {
            try std.testing.expectEqual(@as(u64, output.written().len), result.statistics.bytes_printed);
            try std.testing.expect(result.footer_separator == null);
        } else {
            try std.testing.expectEqual(@as(u64, output.written().len - 3), result.statistics.bytes_printed);
            try std.testing.expectEqualStrings("@@\n", result.footer_separator.?);
        }
        const first_then_second = try std.fmt.allocPrint(allocator, "{s}@@\n{s}", .{ first_block, second_block });
        defer allocator.free(first_then_second);
        const second_then_first = try std.fmt.allocPrint(allocator, "{s}@@\n{s}", .{ second_block, first_block });
        defer allocator.free(second_then_first);
        try std.testing.expect(std.mem.eql(u8, output.written(), first_then_second) or std.mem.eql(u8, output.written(), second_then_first));
    }

    // Quiet JSON still completes every file, so its summary uses all lanes.
    options.mode = .json;
    options.quiet = true;
    var json_output: std.Io.Writer.Allocating = .init(allocator);
    defer json_output.deinit();
    const json_result = try runRoots(allocator, std.testing.io, .{ .options = &options, .input = .{}, .filename = true }, &.{root}, &json_output.writer, 4);
    try std.testing.expect(json_result.any_match and !json_result.any_error);
    try std.testing.expectEqual(@as(u64, 4), json_result.statistics.searches);
    try std.testing.expectEqual(@as(u64, 3), json_result.statistics.matches);
    try std.testing.expectEqualStrings("", json_output.written());
    try std.testing.expect(json_result.footer_separator == null);

    options.mode = .files;
    options.quiet = false;
    options.null_filename = true;
    options.replacement = "${";
    options.patterns.clearRetainingCapacity();
    try options.addPattern("[");
    var files_output: std.Io.Writer.Allocating = .init(allocator);
    defer files_output.deinit();
    const files_result = try runRoots(allocator, std.testing.io, .{ .options = &options, .input = .{}, .filename = true }, &.{root}, &files_output.writer, 4);
    try std.testing.expect(files_result.any_match and !files_result.any_error);
    try std.testing.expectEqual(@as(u64, 0), files_result.statistics.searches);
    try std.testing.expect(files_result.footer_separator == null);
    var found = [_]bool{false} ** relative_paths.len;
    var listed = std.mem.splitScalar(u8, files_output.written(), 0);
    var count: usize = 0;
    while (listed.next()) |path| {
        if (path.len == 0) {
            try std.testing.expect(listed.index == null);
            continue;
        }
        var known = false;
        for (owned_paths, &found) |expected, *seen| {
            if (!std.mem.eql(u8, path, expected)) continue;
            try std.testing.expect(!seen.*);
            seen.* = true;
            known = true;
        }
        try std.testing.expect(known);
        count += 1;
    }
    try std.testing.expectEqual(relative_paths.len, count);
    for (found) |seen| try std.testing.expect(seen);

    // Quiet file discovery can stop at its first path and emits no stdout.
    options.quiet = true;
    options.no_messages = true;
    const missing = try std.fs.path.join(allocator, &.{ root, "missing" });
    defer allocator.free(missing);
    var quiet_output: std.Io.Writer.Allocating = .init(allocator);
    defer quiet_output.deinit();
    const quiet_result = try runRoots(allocator, std.testing.io, .{ .options = &options, .input = .{}, .filename = true }, &.{ root, missing }, &quiet_output.writer, 1);
    try std.testing.expect(quiet_result.any_match);
    try std.testing.expectEqualStrings("", quiet_output.written());
    try temporary.dir.createDirPath(std.testing.io, "no-files");
    const empty_root = try std.fs.path.join(allocator, &.{ root, "no-files" });
    defer allocator.free(empty_root);
    const absent_result = try runRoots(allocator, std.testing.io, .{ .options = &options, .input = .{}, .filename = true }, &.{ empty_root, missing }, &quiet_output.writer, 1);
    try std.testing.expect(!absent_result.any_match and absent_result.any_error);
    try std.testing.expectEqualStrings("", quiet_output.written());
}

test "dynamic directory CLI defers stdout failures to main" {
    const allocator = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{ .iterate = true });
    defer temporary.cleanup();
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "match.txt", .data = "needle\n" });
    const root = try temporary.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    var options = @import("options.zig").Options.init(allocator);
    defer options.deinit();
    try options.addPattern("needle");
    for ([_]usize{ 1, 4 }) |workers| {
        var failing: std.Io.Writer = .failing;
        const result = try runRoots(allocator, std.testing.io, .{ .options = &options, .input = .{}, .filename = true }, &.{root}, &failing, workers);
        try std.testing.expect(result.output_failed and !result.any_error);
        // Even this small file must reach stdout directly with one worker;
        // a failed first write leaves no completed serial match to report.
        try std.testing.expectEqual(workers != 1, result.any_match);
        try std.testing.expect(result.footer_separator == null);
    }
}

test "dynamic directory CLI serial blank matches preserve each context break" {
    const allocator = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{ .iterate = true });
    defer temporary.cleanup();
    try temporary.dir.createDirPath(std.testing.io, "context");
    try temporary.dir.createDirPath(std.testing.io, "blank");
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "context/a.txt", .data = "x\n\n" });
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "blank/a.txt", .data = "\n" });
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "blank/b.txt", .data = "\n" });
    const context_root = try temporary.dir.realPathFileAlloc(std.testing.io, "context", allocator);
    defer allocator.free(context_root);
    const blank = try temporary.dir.realPathFileAlloc(std.testing.io, "blank", allocator);
    defer allocator.free(blank);
    var options = @import("options.zig").Options.init(allocator);
    defer options.deinit();
    try options.addPattern("^$");
    options.match.multiline = true;
    options.search.multiline = true;
    options.search.before_context = 1;
    options.search.after_context = 1;
    options.only_matching = true;
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const result = try runRoots(allocator, std.testing.io, .{ .options = &options, .input = .{}, .filename = true }, &.{ context_root, blank }, &output.writer, 1);
    const expected = try std.fmt.allocPrint(allocator, "{s}/a.txt-x\n--\n--\n", .{context_root});
    defer allocator.free(expected);
    try std.testing.expect(result.any_match and !result.any_error and !result.output_failed);
    try std.testing.expectEqualStrings(expected, output.written());
    try std.testing.expect(result.footer_separator == null);
}

test "dynamic directory CLI serial write failure retains completed file matches" {
    const PrefixWriter = struct {
        writer: std.Io.Writer = .{ .buffer = &.{}, .end = 0, .vtable = &.{ .drain = drain } },
        accepted: usize = 0,
        limit: usize,

        fn drain(writer: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
            const self: *@This() = @fieldParentPtr("writer", writer);
            if (self.accepted == self.limit) return error.WriteFailed;
            if (data.len == 0) return 0;
            var length: usize = 0;
            for (data[0 .. data.len - 1]) |bytes| length += bytes.len;
            length += data[data.len - 1].len * splat;
            const accepted = @min(length, self.limit - self.accepted);
            self.accepted += accepted;
            return accepted;
        }
    };
    const allocator = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{ .iterate = true });
    defer temporary.cleanup();
    try temporary.dir.createDirPath(std.testing.io, "later");
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "first.txt", .data = "needle\n" });
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "later/last.txt", .data = "needle\n" });
    const first = try temporary.dir.realPathFileAlloc(std.testing.io, "first.txt", allocator);
    defer allocator.free(first);
    const later = try temporary.dir.realPathFileAlloc(std.testing.io, "later", allocator);
    defer allocator.free(later);
    var options = @import("options.zig").Options.init(allocator);
    defer options.deinit();
    try options.addPattern("needle");
    options.statistics = true;
    options.search.count_matches = true;
    var output = PrefixWriter{ .limit = "needle\n".len + 1 };
    const result = try runRoots(allocator, std.testing.io, .{ .options = &options, .input = .{}, .filename = false }, &.{ first, later }, &output.writer, 1);
    try std.testing.expect(result.output_failed and result.any_match and !result.any_error);
    try std.testing.expectEqual(@as(u64, 1), result.statistics.searches);
    try std.testing.expectEqual(@as(u64, 1), result.statistics.matches);
    try std.testing.expectEqual(@as(u64, "needle\n".len), result.statistics.bytes_printed);
    try std.testing.expectEqual(output.limit, output.accepted);
    try std.testing.expect(result.footer_separator == null);
}

test "dynamic directory CLI mixed stdin follows requested output mode" {
    const ScriptStdin = struct {
        var remaining: []const u8 = "";

        fn operate(userdata: ?*anyopaque, operation: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
            if (operation == .file_read_streaming) {
                const read = operation.file_read_streaming;
                if (read.file.handle == std.Io.File.stdin().handle) {
                    if (remaining.len == 0) return .{ .file_read_streaming = error.EndOfStream };
                    var accepted: usize = 0;
                    for (read.data) |destination| {
                        const count = @min(destination.len, remaining.len);
                        @memcpy(destination[0..count], remaining[0..count]);
                        remaining = remaining[count..];
                        accepted += count;
                        if (remaining.len == 0) break;
                    }
                    return .{ .file_read_streaming = accepted };
                }
            }
            return std.testing.io.vtable.operate(userdata, operation);
        }
    };
    const allocator = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{ .iterate = true });
    defer temporary.cleanup();
    const input = "STDIN pre\nSTDIN needle\nSTDIN post\n";
    const file_contents = "pre\nneedle\npost\n";
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "match.txt", .data = file_contents });
    const root = try temporary.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    const path = try std.fs.path.join(allocator, &.{ root, "match.txt" });
    defer allocator.free(path);
    var options = @import("options.zig").Options.init(allocator);
    defer options.deinit();
    try options.addPattern("needle");
    options.statistics = true;
    options.search.before_context = 1;
    options.search.after_context = 1;
    options.search.count_matches = true;
    options.search.line_number = true;
    var vtable = std.testing.io.vtable.*;
    vtable.operate = ScriptStdin.operate;
    const io = std.Io{ .userdata = std.testing.io.userdata, .vtable = &vtable };
    const expected = try std.fmt.allocPrint(allocator, "<stdin>-STDIN pre\n<stdin>:STDIN needle\n<stdin>-STDIN post\n--\n{s}-pre\n{s}:needle\n{s}-post\n", .{ path, path, path });
    defer allocator.free(expected);
    const reverse_expected = try std.fmt.allocPrint(allocator, "{s}-pre\n{s}:needle\n{s}-post\n--\n<stdin>-STDIN pre\n<stdin>:STDIN needle\n<stdin>-STDIN post\n", .{ path, path, path });
    defer allocator.free(reverse_expected);
    defer ScriptStdin.remaining = "";
    for ([_]usize{ 1, 2, 4, 0 }) |workers| {
        ScriptStdin.remaining = input;
        var output: std.Io.Writer.Allocating = .init(allocator);
        defer output.deinit();
        const roots = [_][]const u8{ "-", root };
        const expected_workers = if (workers == 0) @min(@as(usize, 12), std.Thread.getCpuCount() catch 1) else workers;
        try std.testing.expectEqual(expected_workers, zgrep.parallel.rootWorkerCount(&roots, workers));
        const result = try runRoots(allocator, io, .{ .options = &options, .input = .{}, .filename = true }, &roots, &output.writer, workers);
        defer if (result.footer_separator) |bytes| allocator.free(bytes);
        try std.testing.expect(result.any_match and !result.any_error and !result.output_failed);
        try std.testing.expect(std.mem.eql(u8, expected, output.written()) or std.mem.eql(u8, reverse_expected, output.written()));
        try std.testing.expectEqualStrings("", ScriptStdin.remaining);
        try std.testing.expectEqual(@as(u64, 2), result.statistics.searches);
        try std.testing.expectEqual(@as(u64, 2), result.statistics.matches);
        try std.testing.expectEqual(@as(u64, input.len + file_contents.len), result.statistics.bytes_searched);
        const serial = workers == 1 or (workers == 0 and (std.Thread.getCpuCount() catch 1) <= 1);
        try std.testing.expectEqual(@as(u64, expected.len - @as(usize, if (serial) 0 else 3)), result.statistics.bytes_printed);
        if (serial) try std.testing.expect(result.footer_separator == null) else try std.testing.expectEqualStrings("--\n", result.footer_separator.?);
    }
}

test "dynamic directory CLI serial search preserves explicit parent cancellation" {
    const CancelRead = struct {
        var parent: ?*zgrep.CancellationToken = null;
        fn operate(userdata: ?*anyopaque, operation: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
            const result = try std.testing.io.vtable.operate(userdata, operation);
            if (operation == .file_read_streaming) if (parent) |token| token.cancel();
            return result;
        }
    };
    const allocator = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{ .iterate = true });
    defer temporary.cleanup();
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "file", .data = "needle\n" });
    const root = try temporary.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    var parent: zgrep.CancellationToken = .init;
    var options = @import("options.zig").Options.init(allocator);
    defer options.deinit();
    try options.addPattern("needle");
    options.walk.no_ignore = true;
    options.search.cancellation = &parent;
    var vtable = std.testing.io.vtable.*;
    vtable.operate = CancelRead.operate;
    const io = std.Io{ .userdata = std.testing.io.userdata, .vtable = &vtable };
    CancelRead.parent = &parent;
    defer CancelRead.parent = null;
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const result = try runRoots(allocator, io, .{ .options = &options, .input = .{}, .filename = true }, &.{root}, &output.writer, 1);
    try std.testing.expect(parent.isCanceled());
    try std.testing.expect(!result.any_match and !result.any_error);
    try std.testing.expectEqualStrings("", output.written());
}
