//! Fixed workers discover directories and search files through one bounded queue.
const std = @import("std");
const parallel = @import("parallel.zig");
const walk = @import("../walk.zig");
const traversal = @import("../filter/walker.zig");
const Matcher = @import("../matcher.zig").Matcher;
const Workspace = @import("workspace.zig").Workspace;
const Token = @import("types.zig").CancellationToken;
const LockedAllocator = @import("parallel_allocator.zig").LockedAllocator;

pub const Options = struct {
    parallel: parallel.Options = .{},
    walk: walk.Options = .{},
    queue_capacity: usize = 64,
    issues: ?walk.IssueSink = null,
};

pub const Report = struct {
    workers_started: usize = 0,
    /// File callbacks completed, including ordinary callback failures.
    completed: usize = 0,
    /// Fatal traversal issues and file callback failures; warnings are excluded.
    failed: usize = 0,
    discovered: usize = 0,
    any_match: bool = false,
    cancelled: bool = false,
    /// Highest sampled queue occupancy, bounded by queue_capacity.
    peak_queued: usize = 0,
};

pub fn workerCount(roots: []const []const u8, requested: usize) usize {
    if (roots.len == 0) return 0;
    if (roots.len == 1 and std.mem.eql(u8, roots[0], "-")) return 1;
    return if (requested == 0) @min(@as(usize, 12), std.Thread.getCpuCount() catch 1) else requested;
}

const Task = union(enum) {
    root: []const u8,
    directory: *traversal.DirectoryTask,
    file: struct { path: []u8, index: usize },

    fn deinit(self: *Task, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .root => {},
            .directory => |directory| {
                directory.deinit();
                allocator.destroy(directory);
            },
            .file => |file| allocator.free(file.path),
        }
    }
};
const Queue = std.Io.Queue(Task);
const Slot = struct {
    matcher: Matcher,
    workspace: Workspace,
    worker: parallel.Worker,
    completed: usize align(std.atomic.cache_line) = 0,
};

const Shared = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    queue: *Queue,
    context: *const traversal.Context,
    slots: []Slot,
    cancellation: *Token,
    processor: ?parallel.Processor,
    issues: ?walk.IssueSink,
    stop_on_match: bool,
    serial: bool = false,
    // The producer sentinel prevents completion while explicit roots are added.
    pending: std.atomic.Value(usize) align(std.atomic.cache_line) = .init(1),
    next_index: std.atomic.Value(usize) align(std.atomic.cache_line) = .init(0),
    failed: std.atomic.Value(usize) = .init(0),
    matched: std.atomic.Value(bool) align(std.atomic.cache_line) = .init(false),
    peak: std.atomic.Value(usize) = .init(0),
    error_mutex: std.Io.Mutex = .init,
    stdin_mutex: std.Io.Mutex = .init,
    terminal_error: ?anyerror = null,

    fn stop(self: *Shared, err: ?anyerror) void {
        if (err) |failure| {
            self.error_mutex.lockUncancelable(self.io);
            defer self.error_mutex.unlock(self.io);
            if (self.terminal_error == null) self.terminal_error = failure;
        }
        self.cancellation.cancel();
        self.queue.close(self.io);
    }

    fn finishTask(self: *Shared) void {
        if (self.pending.fetchSub(1, .acq_rel) == 1) self.queue.close(self.io);
    }

    fn sampleQueue(self: *Shared) void {
        self.queue.type_erased.mutex.lockUncancelable(self.io);
        const count = @divExact(self.queue.type_erased.len, @sizeOf(Task));
        self.queue.type_erased.mutex.unlock(self.io);
        if (count > self.peak.load(.monotonic)) _ = self.peak.fetchMax(count, .monotonic);
    }

    /// Always consumes the task. Full queues use local work, so workers never
    /// all wait for capacity in the same queue from which they must consume.
    fn submit(self: *Shared, value: Task, worker: *parallel.Worker) !void {
        var task = value;
        if (self.cancellation.isCanceled()) {
            task.deinit(self.allocator);
            self.queue.close(self.io);
            return;
        }
        _ = self.pending.fetchAdd(1, .monotonic);
        // Preserve root order and immediate callbacks when only the caller
        // could start, including an explicit one-worker search.
        if (self.serial) {
            self.process(task, worker);
            return;
        }
        const accepted = self.queue.put(self.io, &.{task}, 0) catch |err| {
            task.deinit(self.allocator);
            self.finishTask();
            if (err == error.Closed) return;
            self.stop(err);
            return err;
        };
        if (accepted == 1) {
            self.sampleQueue();
        } else self.process(task, worker);
    }

    fn issue(self: *Shared, value: walk.Issue) !bool {
        if (value.fatal) _ = self.failed.fetchAdd(1, .monotonic);
        if (self.issues) |sink| {
            const keep = sink.emit(sink.context, value) catch |err| {
                self.stop(err);
                return err;
            };
            if (!keep) self.stop(null);
        }
        return !self.cancellation.isCanceled();
    }

    const Visit = struct {
        shared: *Shared,
        worker: *parallel.Worker,

        fn file(context: ?*anyopaque, path: []const u8) !bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (self.shared.cancellation.isCanceled()) return false;
            if (self.shared.serial) {
                const index = self.shared.next_index.fetchAdd(1, .monotonic);
                self.shared.processFile(self.worker, path, index) catch |err| self.shared.stop(err);
                return !self.shared.cancellation.isCanceled();
            }
            const owned = try self.shared.allocator.dupe(u8, path);
            const index = self.shared.next_index.fetchAdd(1, .monotonic);
            try self.shared.submit(.{ .file = .{ .path = owned, .index = index } }, self.worker);
            return !self.shared.cancellation.isCanceled();
        }

        fn directory(context: ?*anyopaque, task: traversal.DirectoryTask) !void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            var owned = task;
            const boxed = self.shared.allocator.create(traversal.DirectoryTask) catch |err| {
                owned.deinit();
                return err;
            };
            boxed.* = owned;
            try self.shared.submit(.{ .directory = boxed }, self.worker);
        }

        fn ownedFile(context: ?*anyopaque, path: []u8) !bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (self.shared.cancellation.isCanceled()) {
                self.shared.allocator.free(path);
                return false;
            }
            const index = self.shared.next_index.fetchAdd(1, .monotonic);
            try self.shared.submit(.{ .file = .{ .path = path, .index = index } }, self.worker);
            return !self.shared.cancellation.isCanceled();
        }

        fn issue(context: ?*anyopaque, value: walk.Issue) !bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            return self.shared.issue(value);
        }
    };

    fn process(self: *Shared, value: Task, worker: *parallel.Worker) void {
        var task = value;
        defer task.deinit(self.allocator);
        defer self.finishTask();
        if (self.cancellation.isCanceled()) return;
        self.processInner(&task, worker) catch |err| self.stop(err);
    }

    fn processInner(self: *Shared, task: *Task, worker: *parallel.Worker) !void {
        if (task.* != .file) try std.Io.checkCancel(self.io);
        var visit = Visit{ .shared = self, .worker = worker };
        var list = walk.FileList{ .allocator = self.allocator, .cancellation = self.cancellation, .sink = .{ .context = &visit, .file = Visit.file, .issue = Visit.issue } };
        defer list.deinit();
        const delegate: ?traversal.Delegate = if (self.serial) null else .{ .context = &visit, .submit = Visit.directory, .file = Visit.ownedFile };
        switch (task.*) {
            .root => |root| try self.context.runRoot(&list, root, delegate),
            .directory => |directory| try self.context.runDirectory(&list, directory, delegate),
            .file => |file| try self.processFile(worker, file.path, file.index),
        }
    }

    fn processFile(self: *Shared, worker: *parallel.Worker, path: []const u8, index: usize) !void {
        try std.Io.checkCancel(self.io);
        const stdin = std.mem.eql(u8, path, "-") and !self.serial;
        if (stdin) try self.stdin_mutex.lock(self.io);
        defer if (stdin) self.stdin_mutex.unlock(self.io);
        const result = if (self.processor) |processor|
            processor.process(processor.context, worker, index, path)
        else
            defaultProcess(worker, path);
        const completed = result catch |err| {
            if (err == error.Canceled) return err;
            self.slots[worker.id].completed += 1;
            _ = try self.issue(.{ .path = path, .err = err });
            return;
        };
        self.slots[worker.id].completed += 1;
        if (completed.matched) {
            if (!self.matched.load(.monotonic)) self.matched.store(true, .release);
            if (self.stop_on_match) self.stop(null);
        }
    }

    fn run(self: *Shared, worker: *parallel.Worker) std.Io.Cancelable!void {
        while (!self.cancellation.isCanceled()) {
            const task = self.queue.getOne(self.io) catch |err| {
                if (err == error.Closed) return;
                self.stop(err);
                return error.Canceled;
            };
            self.process(task, worker);
        }
        // An externally supplied token has no queue notification hook. The
        // first active worker observing it wakes every idle queue consumer.
        self.queue.close(self.io);
    }

    fn drain(self: *Shared) void {
        self.queue.close(self.io);
        while (true) {
            var task = self.queue.getOneUncancelable(self.io) catch break;
            task.deinit(self.allocator);
            self.finishTask();
        }
    }

    fn initialIssue(context: ?*anyopaque, value: walk.Issue) !bool {
        const self: *Shared = @ptrCast(@alignCast(context.?));
        return self.issue(value);
    }
    fn unusedFile(_: ?*anyopaque, _: []const u8) !bool {
        unreachable;
    }
};

fn defaultProcess(worker: *parallel.Worker, path: []const u8) !parallel.ProcessResult {
    const stats = try worker.searchPath(path, null);
    return .{ .stats = stats, .matched = stats.match_groups > 0 and !(worker.search_options.binary == .quit and stats.binary_offset != null) };
}

/// All paths, patterns, walk configuration and issue/processor contexts are
/// borrowed through return. Callbacks receive exclusive reusable worker state;
/// indices are unique discovery order, with no retained per-path result array.
pub fn searchRoots(allocator: std.mem.Allocator, io: std.Io, patterns: []const []const u8, roots: []const []const u8, options: Options, processor: ?parallel.Processor) !Report {
    try std.Io.checkCancel(io);
    var local_cancellation: Token = .{ .parent = options.parallel.search.cancellation };
    const cancellation = options.parallel.cancellation orelse &local_cancellation;
    if (roots.len == 0 or cancellation.isCanceled()) return .{ .cancelled = cancellation.isCanceled() };
    var locked = LockedAllocator{ .child = allocator, .io = io };
    const worker_allocator = if (options.parallel.allocator_thread_safe) allocator else locked.allocator();
    const buffer = try worker_allocator.alloc(Task, options.queue_capacity);
    defer worker_allocator.free(buffer);
    var queue = Queue.init(buffer);
    const slots = try worker_allocator.alloc(Slot, workerCount(roots, options.parallel.workers));
    var initialized: usize = 0;
    defer {
        for (slots[0..initialized]) |*slot| {
            slot.workspace.deinit();
            slot.matcher.deinit();
        }
        worker_allocator.free(slots);
    }
    var search_options = options.parallel.search;
    search_options.cancellation = cancellation;
    for (slots, 0..) |*slot, index| {
        try std.Io.checkCancel(io);
        slot.matcher = try Matcher.init(worker_allocator, patterns, options.parallel.match);
        slot.workspace = Workspace.init(worker_allocator);
        slot.completed = 0;
        slot.worker = .{ .id = index, .allocator = worker_allocator, .io = io, .matcher = &slot.matcher, .workspace = &slot.workspace, .search_options = search_options, .input_options = options.parallel.input, .cancellation = cancellation };
        initialized += 1;
    }
    var context: traversal.Context = undefined;
    var shared = Shared{ .allocator = worker_allocator, .io = io, .queue = &queue, .context = &context, .slots = slots, .cancellation = cancellation, .processor = processor, .issues = options.issues, .stop_on_match = options.parallel.stop_on_match };
    var initial = walk.FileList{ .allocator = worker_allocator, .cancellation = cancellation, .sink = .{ .context = &shared, .file = Shared.unusedFile, .issue = Shared.initialIssue } };
    defer initial.deinit();
    context = try traversal.Context.init(worker_allocator, io, options.walk, &initial);
    defer context.deinit();
    defer shared.drain();
    var group: std.Io.Group = .init;
    defer group.cancel(io);
    var started: usize = 1;
    for (slots[1..]) |*slot| {
        if (cancellation.isCanceled()) break;
        group.concurrent(io, Shared.run, .{ &shared, &slot.worker }) catch break;
        started += 1;
    }
    shared.serial = started == 1;
    for (roots) |root| {
        if (cancellation.isCanceled()) break;
        shared.submit(.{ .root = root }, &slots[0].worker) catch break;
    }
    shared.finishTask();
    try shared.run(&slots[0].worker);
    group.await(io) catch |err| {
        shared.stop(err);
        return err;
    };
    if (shared.terminal_error) |err| return err;
    try std.Io.checkCancel(io);
    var completed: usize = 0;
    for (slots) |slot| completed += slot.completed;
    return .{ .workers_started = started, .completed = completed, .failed = shared.failed.load(.acquire), .discovered = shared.next_index.load(.acquire), .any_match = shared.matched.load(.acquire), .cancelled = cancellation.isCanceled(), .peak_queued = shared.peak.load(.acquire) };
}

test {
    _ = @import("discovery_tests.zig");
}
