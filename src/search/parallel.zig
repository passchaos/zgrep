//! Bounded parallel file search with one reusable matcher/workspace per worker.
const std = @import("std");
const matcher_mod = @import("../matcher.zig");
const searcher = @import("../searcher.zig");
const input = @import("../input.zig");
const types = @import("types.zig");
const Workspace = @import("workspace.zig").Workspace;
const LockedAllocator = @import("parallel_allocator.zig").LockedAllocator;
pub const RootOptions = @import("discovery.zig").Options;
pub const RootReport = @import("discovery.zig").Report;
pub const searchRoots = @import("discovery.zig").searchRoots;
pub const rootWorkerCount = @import("discovery.zig").workerCount;

pub const Options = struct {
    match: matcher_mod.Options = .{},
    search: searcher.Options = .{},
    input: input.Options = .{},
    /// Zero selects up to twelve logical CPUs, limited by the path count.
    workers: usize = 0,
    stop_on_match: bool = false,
    cancellation: ?*types.CancellationToken = null,
    /// Otherwise all Worker.allocator operations are serialized for this batch.
    allocator_thread_safe: bool = false,
};

pub const Worker = struct {
    id: usize,
    allocator: std.mem.Allocator,
    io: std.Io,
    matcher: *matcher_mod.Matcher,
    workspace: *Workspace,
    search_options: searcher.Options,
    input_options: input.Options,
    cancellation: *types.CancellationToken,

    /// Borrowed worker state and allocator are valid only during searchPaths.
    /// Processors may reuse this worker's resources across its path callbacks.
    pub fn searchPath(self: *Worker, path: []const u8, sink: ?searcher.Sink) !searcher.Stats {
        try std.Io.checkCancel(self.io);
        if (self.cancellation.isCanceled()) return .{ .stopped = true };
        var options = self.search_options;
        options.cancellation = self.cancellation;
        return searcher.Searcher.init(self.allocator, options).searchPathWithWorkspace(self.io, self.matcher, path, self.input_options, self.workspace, sink);
    }
};

pub const ProcessResult = struct {
    stats: searcher.Stats,
    matched: bool,
};

pub const Processor = struct {
    context: ?*anyopaque,
    /// Callbacks run concurrently, each on an exclusive Worker. Shared context
    /// synchronization and the meaning of matched belong to the processor.
    process: *const fn (?*anyopaque, *Worker, usize, []const u8) anyerror!ProcessResult,
};

pub const JobResult = union(enum) {
    skipped,
    searched: ProcessResult,
    failed: anyerror,
};

pub const Report = struct {
    allocator: std.mem.Allocator,
    /// Results retain input order. Skipped means no processor was run for it.
    results: []JobResult,
    workers_started: usize = 0,
    /// Number of searched or failed jobs, including nonmatching files.
    completed: usize = 0,
    cancelled: bool = false,
    any_match: bool = false,

    pub fn deinit(self: *Report) void {
        self.allocator.free(self.results);
        self.* = undefined;
    }
};

/// Same selection used by searchPaths; callers may allocate worker lanes with
/// this bound. A batch containing stdin is entirely serial.
pub fn workerCount(paths: []const []const u8, requested: usize) usize {
    if (paths.len == 0) return 0;
    for (paths) |path| if (std.mem.eql(u8, path, "-")) return 1;
    const count = if (requested == 0) @min(@as(usize, 12), std.Thread.getCpuCount() catch 1) else requested;
    return @min(paths.len, @max(@as(usize, 1), count));
}

const Slot = struct {
    matcher: matcher_mod.Matcher,
    workspace: Workspace,
    worker: Worker,
};

const Shared = struct {
    paths: []const []const u8,
    results: []JobResult,
    next: std.atomic.Value(usize) = .init(0),
    io_cancelled: std.atomic.Value(bool) = .init(false),
    cancellation: *types.CancellationToken,
    stop_on_match: bool,
    processor: ?Processor,

    fn run(self: *Shared, worker: *Worker) std.Io.Cancelable!void {
        while (!self.cancellation.isCanceled()) {
            std.Io.checkCancel(worker.io) catch |err| {
                self.io_cancelled.store(true, .release);
                self.cancellation.cancel();
                return err;
            };
            const index = self.next.fetchAdd(1, .monotonic);
            if (index >= self.paths.len) return;
            // Cancellation may have raced with claiming this index. Leave its
            // initialized skipped result if no callback has begun.
            if (self.cancellation.isCanceled()) return;
            const result = if (self.processor) |processor|
                processor.process(processor.context, worker, index, self.paths[index])
            else
                defaultProcess(worker, self.paths[index]);
            const completed = result catch |err| {
                if (err == error.Canceled) {
                    self.io_cancelled.store(true, .release);
                    self.cancellation.cancel();
                    return error.Canceled;
                }
                self.results[index] = .{ .failed = err };
                continue;
            };
            self.results[index] = .{ .searched = completed };
            if (self.stop_on_match and completed.matched) self.cancellation.cancel();
        }
    }
};

fn defaultProcess(worker: *Worker, path: []const u8) !ProcessResult {
    const stats = try worker.searchPath(path, null);
    return .{
        .stats = stats,
        .matched = stats.match_groups > 0 and !(worker.search_options.binary == .quit and stats.binary_offset != null),
    };
}

/// Paths and patterns are borrowed until return. Worker resources are initialized
/// serially, then each task atomically claims unique result indices. A failed
/// Group.concurrent stops further spawning; the caller and successful tasks
/// still process every uncancelled job. I/O cancellation joins and propagates.
pub fn searchPaths(allocator: std.mem.Allocator, io: std.Io, patterns: []const []const u8, paths: []const []const u8, options: Options, processor: ?Processor) !Report {
    try std.Io.checkCancel(io);
    const results = try allocator.alloc(JobResult, paths.len);
    errdefer allocator.free(results);
    @memset(results, .skipped);
    var report: Report = .{ .allocator = allocator, .results = results };
    // An explicit batch token overrides the search-level token. Otherwise a
    // local child observes that token without cancelling its parent on match.
    var local_cancellation: types.CancellationToken = .{ .parent = options.search.cancellation };
    const cancellation = options.cancellation orelse &local_cancellation;
    if (paths.len == 0 or cancellation.isCanceled()) {
        report.cancelled = cancellation.isCanceled();
        return report;
    }

    var locked: LockedAllocator = .{ .child = allocator, .io = io };
    const worker_allocator = if (options.allocator_thread_safe) allocator else locked.allocator();
    const slots = try worker_allocator.alloc(Slot, workerCount(paths, options.workers));
    var initialized: usize = 0;
    defer {
        for (slots[0..initialized]) |*slot| {
            slot.workspace.deinit();
            slot.matcher.deinit();
        }
        worker_allocator.free(slots);
    }
    var active_search_options = options.search;
    active_search_options.cancellation = cancellation;
    for (slots, 0..) |*slot, index| {
        try std.Io.checkCancel(io);
        if (cancellation.isCanceled()) {
            report.cancelled = true;
            return report;
        }
        slot.matcher = try matcher_mod.Matcher.init(worker_allocator, patterns, options.match);
        slot.workspace = Workspace.init(worker_allocator);
        slot.worker = .{
            .id = index,
            .allocator = worker_allocator,
            .io = io,
            .matcher = &slot.matcher,
            .workspace = &slot.workspace,
            .search_options = active_search_options,
            .input_options = options.input,
            .cancellation = cancellation,
        };
        initialized += 1;
    }
    try std.Io.checkCancel(io);
    if (cancellation.isCanceled()) {
        report.cancelled = true;
        return report;
    }

    var shared: Shared = .{ .paths = paths, .results = results, .cancellation = cancellation, .stop_on_match = options.stop_on_match, .processor = processor };
    var group: std.Io.Group = .init;
    // This defer runs before slot cleanup on success and every error path.
    defer group.cancel(io);
    report.workers_started = 1;
    for (slots[1..]) |*slot| {
        if (cancellation.isCanceled()) break;
        group.concurrent(io, Shared.run, .{ &shared, &slot.worker }) catch break;
        report.workers_started += 1;
    }
    try shared.run(&slots[0].worker);
    group.await(io) catch |err| {
        cancellation.cancel();
        return err;
    };
    if (shared.io_cancelled.load(.acquire)) return error.Canceled;
    try std.Io.checkCancel(io);
    report.cancelled = cancellation.isCanceled();
    for (results) |result| switch (result) {
        .skipped => {},
        .failed => report.completed += 1,
        .searched => |searched| {
            report.completed += 1;
            report.any_match = report.any_match or searched.matched;
        },
    };
    return report;
}

test {
    _ = @import("parallel_tests.zig");
    _ = @import("discovery.zig");
}
