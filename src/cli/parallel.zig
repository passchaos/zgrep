//! Reuse one printer/replacement lane per bounded library worker. Results
//! retain input order for aggregation; output commits whole files as ready.
const std = @import("std");
const zgrep = @import("zgrep");
const file_search = @import("file_search.zig");
const file_output = @import("file_output.zig");
const default_output_limit = 256 * 1024;

const Lane = struct {
    initialized: bool = false,
    storage: std.ArrayList(u8) = .empty,
    replacer: ?zgrep.printer.Replacer = null,

    fn deinit(self: *Lane, allocator: std.mem.Allocator) void {
        self.storage.deinit(allocator);
        if (self.replacer) |*value| value.deinit();
    }
};

const Context = struct {
    config: file_search.Config,
    shared: *file_output.Shared,
    lanes: []Lane,
    results: []file_search.Result,

    fn process(context: ?*anyopaque, worker: *zgrep.parallel.Worker, index: usize, path: []const u8) !zgrep.parallel.ProcessResult {
        const self: *Context = @ptrCast(@alignCast(context.?));
        const lane = &self.lanes[worker.id];
        if (!lane.initialized) {
            lane.replacer = try file_search.initReplacer(worker.allocator, self.config.options);
            lane.initialized = true;
        }
        var output = file_output.Output.init(self.shared, worker.allocator, &lane.storage, default_output_limit);
        const result = file_search.run(.{
            .allocator = worker.allocator,
            .io = worker.io,
            .matcher = worker.matcher,
            .workspace = worker.workspace,
            .replacer = if (lane.replacer) |*value| value else null,
            .cancellation = worker.cancellation,
        }, self.config, path, &output.writer, false) catch |err| {
            output.finish() catch |write_err| {
                worker.cancellation.cancel();
                return write_err;
            };
            if (err == error.Canceled and worker.cancellation.isCanceled()) {
                self.results[index] = .{ .search = .{ .stopped = true }, .matched = false, .emitted = false };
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
        self.results[index] = result;
        return .{ .stats = result.search, .matched = result.matched };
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
    const results = try allocator.alloc(file_search.Result, paths.len);
    @memset(results, .{ .search = .{}, .matched = false, .emitted = false });
    defer allocator.free(results);
    const file_separator = try separator(allocator, config);
    errdefer if (file_separator) |bytes| allocator.free(bytes);
    var shared = file_output.Shared{ .io = io, .writer = writer, .separator = file_separator };
    var context = Context{ .config = config, .shared = &shared, .lanes = lanes, .results = results };
    const options = config.options;
    var report = try zgrep.parallel.searchPaths(allocator, io, options.patterns.items, paths, .{
        .match = options.match,
        .search = options.search,
        .input = config.input,
        .workers = workers,
        .stop_on_match = options.quiet and !options.statistics and options.mode != .json,
        // std.process.Init.gpa is documented as threadsafe. All buffers in
        // this CLI stay owned by that allocator until the batch has joined.
        .allocator_thread_safe = true,
    }, .{ .context = &context, .process = Context.process });
    defer report.deinit();
    var result = Result{ .any_match = report.any_match or (shared.failed and shared.printed), .output_failed = shared.failed };
    for (report.results, paths, results) |job, path, value| switch (job) {
        .searched => result.statistics.add(value.statistics),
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
