const std = @import("std");
const parallel = @import("parallel.zig");
const discovery = @import("discovery.zig");

const Fixture = struct {
    directory: std.testing.TmpDir,
    root: [:0]u8,

    fn init(allocator: std.mem.Allocator) !Fixture {
        var directory = std.testing.tmpDir(.{ .iterate = true });
        errdefer directory.cleanup();
        const root = try directory.dir.realPathFileAlloc(std.testing.io, ".", allocator);
        return .{ .directory = directory, .root = root };
    }
    fn deinit(self: *Fixture, allocator: std.mem.Allocator) void {
        allocator.free(self.root);
        self.directory.cleanup();
    }
    fn file(self: *Fixture, path: []const u8, bytes: []const u8) !void {
        if (std.fs.path.dirname(path)) |parent| try self.directory.dir.createDirPath(std.testing.io, parent);
        try self.directory.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = bytes });
    }
};

test "dynamic discovery searches before later roots and cancels without collecting them" {
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit(allocator);
    try fixture.file("first", "hit\n");
    const first = try std.fs.path.join(allocator, &.{ fixture.root, "first" });
    defer allocator.free(first);
    const missing = try std.fs.path.join(allocator, &.{ fixture.root, "missing" });
    defer allocator.free(missing);
    const report = try discovery.searchRoots(allocator, std.testing.io, &.{"hit"}, &.{ first, missing }, .{ .parallel = .{ .workers = 1, .stop_on_match = true }, .queue_capacity = 0 }, null);
    try std.testing.expect(report.any_match and report.cancelled);
    try std.testing.expectEqual(@as(usize, 1), report.completed);
    try std.testing.expectEqual(@as(usize, 1), report.discovered);
    try std.testing.expectEqual(@as(usize, 0), report.failed);
    try std.testing.expectEqual(@as(usize, 0), report.peak_queued);
}

test "dynamic directory and file tasks preserve independent sibling ignore scopes" {
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit(allocator);
    try fixture.file("left/.ignore", "drop\n");
    try fixture.file("right/.ignore", "keep\n");
    try fixture.file(".ignore", "*.tmp\npruned/\n");
    for ([_][]const u8{ "left/keep", "left/drop", "right/keep", "right/drop", "right/hidden.tmp", "pruned/keep", ".hidden" }) |path| try fixture.file(path, "hit\n");
    for ([_]usize{ 0, 1, 64 }) |capacity| {
        const report = try discovery.searchRoots(allocator, std.testing.io, &.{"hit"}, &.{fixture.root}, .{ .parallel = .{ .workers = 4 }, .queue_capacity = capacity }, null);
        try std.testing.expect(report.any_match and !report.cancelled);
        try std.testing.expectEqual(@as(usize, 2), report.completed);
        try std.testing.expectEqual(@as(usize, 2), report.discovered);
        try std.testing.expectEqual(@as(usize, 0), report.failed);
        try std.testing.expect(report.peak_queued <= capacity);
    }
}

test "identity exclusion applies to dynamic worker files and keeps explicit file jobs" {
    const identity = @import("fsz_identity");
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit(allocator);
    try fixture.file("out", "hit\n");
    try fixture.file("input", "hit\n");
    try fixture.directory.dir.hardLink("out", fixture.directory.dir, "hard", std.testing.io, .{});
    const target = try identity.fromPath(fixture.directory.dir, std.testing.io, "out");
    const explicit = try std.fs.path.join(allocator, &.{ fixture.root, "out" });
    defer allocator.free(explicit);
    for ([_]usize{ 1, 4 }) |workers| {
        const report = try discovery.searchRoots(allocator, std.testing.io, &.{"hit"}, &.{fixture.root}, .{ .parallel = .{ .workers = workers }, .walk = .{ .no_ignore = true, .exclude_file = target }, .queue_capacity = 1 }, null);
        try std.testing.expectEqual(@as(usize, 1), report.completed);
        try std.testing.expectEqual(@as(usize, 1), report.discovered);
        try std.testing.expectEqual(@as(usize, 0), report.failed);
        try std.testing.expect(report.any_match);
        const roots = try discovery.searchRoots(allocator, std.testing.io, &.{"hit"}, &.{ explicit, fixture.root }, .{ .parallel = .{ .workers = workers }, .walk = .{ .exclude_file = target } }, null);
        try std.testing.expectEqual(@as(usize, 2), roots.completed);
        try std.testing.expectEqual(@as(usize, 0), roots.failed);
    }
}

test "dynamic files in one directory run on separate reusable workers" {
    const Context = struct {
        entered: std.atomic.Value(usize) = .init(0),
        second: std.Io.Semaphore = .{},
        workers: std.atomic.Value(usize) = .init(0),
        active: std.atomic.Value(usize) = .init(0),

        fn process(context: ?*anyopaque, worker: *parallel.Worker, _: usize, path: []const u8) !parallel.ProcessResult {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            _ = self.active.fetchAdd(1, .monotonic);
            defer _ = self.active.fetchSub(1, .monotonic);
            _ = self.workers.fetchOr(@as(usize, 1) << @intCast(worker.id), .monotonic);
            if (self.entered.fetchAdd(1, .acq_rel) == 0) try self.second.wait(worker.io) else self.second.post(worker.io);
            const stats = try worker.searchPath(path, null);
            return .{ .stats = stats, .matched = stats.matches > 0 };
        }
    };
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit(allocator);
    try fixture.file("one", "hit\n");
    try fixture.file("two", "hit\n");
    var context: Context = .{};
    const report = try discovery.searchRoots(allocator, std.testing.io, &.{"hit"}, &.{fixture.root}, .{ .parallel = .{ .workers = 2 }, .queue_capacity = 1 }, .{ .context = &context, .process = Context.process });
    try std.testing.expectEqual(@as(usize, 2), report.completed);
    try std.testing.expectEqual(@as(usize, 2), report.workers_started);
    try std.testing.expectEqual(@as(usize, 2), @popCount(context.workers.load(.acquire)));
    try std.testing.expectEqual(@as(usize, 0), context.active.load(.acquire));
}

test "dynamic startup failure processes every descendant on the caller" {
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit(allocator);
    for (0..8) |index| {
        var buffer: [64]u8 = undefined;
        try fixture.file(try std.fmt.bufPrint(&buffer, "dir-{d}/file", .{index}), "hit\n");
    }
    var threaded = std.Io.Threaded.init(std.heap.page_allocator, .{ .concurrent_limit = .limited(0) });
    defer threaded.deinit();
    const report = try discovery.searchRoots(allocator, threaded.io(), &.{"hit"}, &.{fixture.root}, .{ .parallel = .{ .workers = 4 }, .queue_capacity = 1 }, null);
    try std.testing.expectEqual(@as(usize, 1), report.workers_started);
    try std.testing.expectEqual(@as(usize, 8), report.completed);
    try std.testing.expectEqual(@as(usize, 8), report.discovered);
    try std.testing.expectEqual(@as(usize, 0), report.failed);
}

test "dynamic directory jobs enter independent scopes concurrently" {
    const Context = struct {
        entered: std.atomic.Value(usize) = .init(0),
        second: std.Io.Semaphore = .{},
        fn issue(context: ?*anyopaque, value: @import("../walk.zig").Issue) !bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            try std.testing.expect(!value.fatal and value.err == error.InvalidPattern);
            if (self.entered.fetchAdd(1, .acq_rel) == 0) try self.second.wait(std.testing.io) else self.second.post(std.testing.io);
            return true;
        }
    };
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit(allocator);
    for ([_][]const u8{ "left/.ignore", "right/.ignore" }) |path| try fixture.file(path, "[z-a]\n");
    try fixture.file("left/file", "hit\n");
    try fixture.file("right/file", "hit\n");
    var context: Context = .{};
    const report = try discovery.searchRoots(allocator, std.testing.io, &.{"hit"}, &.{fixture.root}, .{ .parallel = .{ .workers = 2 }, .queue_capacity = 0, .issues = .{ .context = &context, .emit = Context.issue } }, null);
    try std.testing.expectEqual(@as(usize, 2), report.completed);
    try std.testing.expectEqual(@as(usize, 2), context.entered.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), report.failed);
}

test "dynamic external token and I/O cancellation join idle and active workers" {
    const Context = struct {
        root: []const u8,
        token: @import("types.zig").CancellationToken = .init,
        started: std.Io.Semaphore = .{},
        unblock: std.Io.Semaphore = .{},
        active: std.atomic.Value(usize) = .init(0),
        fn process(context: ?*anyopaque, worker: *parallel.Worker, _: usize, _: []const u8) !parallel.ProcessResult {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            _ = self.active.fetchAdd(1, .monotonic);
            defer _ = self.active.fetchSub(1, .monotonic);
            self.started.post(worker.io);
            try self.unblock.wait(worker.io);
            return .{ .stats = .{ .stopped = true }, .matched = false };
        }
        fn run(self: *@This(), io: std.Io) !discovery.Report {
            return discovery.searchRoots(std.testing.allocator, io, &.{"hit"}, &.{self.root}, .{ .parallel = .{ .workers = 4, .cancellation = &self.token } }, .{ .context = self, .process = process });
        }
    };
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit(allocator);
    try fixture.file("file", "hit\n");
    var context = Context{ .root = fixture.root };
    var future = try std.Io.concurrent(std.testing.io, Context.run, .{ &context, std.testing.io });
    defer _ = future.cancel(std.testing.io) catch {};
    try context.started.wait(std.testing.io);
    context.token.cancel();
    context.unblock.post(std.testing.io);
    const report = try future.await(std.testing.io);
    try std.testing.expect(report.cancelled);
    try std.testing.expectEqual(@as(usize, 0), context.active.load(.acquire));
    var external = Context{ .root = fixture.root };
    var external_future = try std.Io.concurrent(std.testing.io, Context.run, .{ &external, std.testing.io });
    defer _ = external_future.cancel(std.testing.io) catch {};
    try external.started.wait(std.testing.io);
    try std.testing.expectError(error.Canceled, external_future.cancel(std.testing.io));
    try std.testing.expectEqual(@as(usize, 0), external.active.load(.acquire));
}

const Budget = struct {
    child: std.mem.Allocator,
    limit: usize,
    live: usize = 0,
    peak: usize = 0,

    fn allocator(self: *Budget) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = allocate, .free = free, .resize = resize, .remap = remap } };
    }
    fn allocate(pointer: *anyopaque, length: usize, alignment: std.mem.Alignment, address: usize) ?[*]u8 {
        const self: *Budget = @ptrCast(@alignCast(pointer));
        if (length > self.limit - self.live) return null;
        const memory = self.child.rawAlloc(length, alignment, address) orelse return null;
        self.live += length;
        self.peak = @max(self.peak, self.live);
        return memory;
    }
    fn free(pointer: *anyopaque, memory: []u8, alignment: std.mem.Alignment, address: usize) void {
        const self: *Budget = @ptrCast(@alignCast(pointer));
        self.child.rawFree(memory, alignment, address);
        self.live -= memory.len;
    }
    fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
        return false;
    }
    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }
};

test "dynamic discovery searches sixteen thousand files within one MiB of live allocations" {
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit(allocator);
    for (0..128) |branch| for (0..128) |file| {
        var buffer: [64]u8 = undefined;
        try fixture.file(try std.fmt.bufPrint(&buffer, "branch-{d:0>3}/file-{d:0>3}", .{ branch, file }), "hit\n");
    };
    var budget = Budget{ .child = allocator, .limit = 1024 * 1024 };
    for ([_]usize{ 1, 4 }) |workers| {
        const report = try discovery.searchRoots(budget.allocator(), std.testing.io, &.{"hit"}, &.{fixture.root}, .{ .parallel = .{ .workers = workers }, .walk = .{ .no_ignore = true, .sort = true }, .queue_capacity = 8 }, null);
        try std.testing.expectEqual(@as(usize, 16384), report.completed);
        try std.testing.expectEqual(@as(usize, 16384), report.discovered);
        try std.testing.expectEqual(@as(usize, 0), report.failed);
        try std.testing.expect(report.peak_queued <= 8);
        try std.testing.expect(budget.peak <= budget.limit);
        try std.testing.expectEqual(@as(usize, 0), budget.live);
    }
    try std.testing.expectError(error.OutOfMemory, @import("../walk.zig").collect(budget.allocator(), std.testing.io, &.{fixture.root}, .{ .no_ignore = true }));
    try std.testing.expectEqual(@as(usize, 0), budget.live);
}

test "dynamic callback failures and missing roots are reported without losing files" {
    const Context = struct {
        issues: std.atomic.Value(usize) = .init(0),
        callbacks: std.atomic.Value(usize) = .init(0),
        fn process(context: ?*anyopaque, _: *parallel.Worker, _: usize, path: []const u8) !parallel.ProcessResult {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            _ = self.callbacks.fetchAdd(1, .monotonic);
            if (std.mem.endsWith(u8, path, "/bad")) return error.AccessDenied;
            return .{ .stats = .{}, .matched = true };
        }
        fn issue(context: ?*anyopaque, value: @import("../walk.zig").Issue) !bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            try std.testing.expect(value.fatal);
            try std.testing.expect(value.err == error.FileNotFound or value.err == error.AccessDenied);
            _ = self.issues.fetchAdd(1, .monotonic);
            return true;
        }
    };
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit(allocator);
    try fixture.file("good", "hit\n");
    try fixture.file("bad", "hit\n");
    const missing = try std.fs.path.join(allocator, &.{ fixture.root, "missing" });
    defer allocator.free(missing);
    var context: Context = .{};
    const report = try discovery.searchRoots(allocator, std.testing.io, &.{"hit"}, &.{ missing, fixture.root }, .{ .parallel = .{ .workers = 4 }, .issues = .{ .context = &context, .emit = Context.issue }, .queue_capacity = 1 }, .{ .context = &context, .process = Context.process });
    try std.testing.expect(report.any_match);
    try std.testing.expectEqual(@as(usize, 2), report.failed);
    try std.testing.expectEqual(@as(usize, 2), report.completed);
    try std.testing.expectEqual(@as(usize, 2), context.issues.load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), context.callbacks.load(.acquire));
}

test "dynamic pre-cancellation does not allocate or validate ignored configuration" {
    var token: @import("types.zig").CancellationToken = .init;
    token.cancel();
    var fixed = std.heap.FixedBufferAllocator.init(&.{});
    const report = try discovery.searchRoots(fixed.allocator(), std.testing.io, &.{"["}, &.{"missing"}, .{ .parallel = .{ .cancellation = &token }, .walk = .{ .globs = &.{"["} } }, null);
    try std.testing.expect(report.cancelled);
    try std.testing.expectEqual(@as(usize, 0), report.workers_started);
}

fn allocationScenario(allocator: std.mem.Allocator, io: std.Io, root: []const u8) !void {
    const Propagate = struct {
        fn issue(_: ?*anyopaque, value: @import("../walk.zig").Issue) !bool {
            if (value.err == error.OutOfMemory) return error.OutOfMemory;
            return true;
        }
    };
    const report = try discovery.searchRoots(allocator, io, &.{"hit"}, &.{root}, .{ .parallel = .{ .workers = 1 }, .queue_capacity = 1, .issues = .{ .context = null, .emit = Propagate.issue } }, null);
    try std.testing.expectEqual(@as(usize, 2), report.completed);
    try std.testing.expectEqual(@as(usize, 0), report.failed);
}

test "dynamic initialization and directory snapshots release every failed allocation" {
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit(allocator);
    try fixture.file(".ignore", "ignored\n");
    try fixture.file("ignored", "hit\n");
    try fixture.file("nested/.ignore", "discard\n");
    try fixture.file("nested/one", "hit\n");
    try fixture.file("nested/discard", "hit\n");
    try fixture.file("two", "hit\n");
    var threaded = std.Io.Threaded.init(std.heap.page_allocator, .{ .concurrent_limit = .limited(0) });
    defer threaded.deinit();
    try std.testing.checkAllAllocationFailures(allocator, allocationScenario, .{ threaded.io(), fixture.root });
    try std.testing.checkAllAllocationFailures(allocator, snapshotScenario, .{fixture.root});
}

fn snapshotScenario(allocator: std.mem.Allocator, root: []const u8) !void {
    const traversal = @import("../filter/walker.zig");
    var list = @import("../walk.zig").FileList{ .allocator = allocator };
    defer list.deinit();
    var context = try traversal.Context.init(allocator, std.testing.io, .{ .follow = true }, &list);
    defer context.deinit();
    const Submit = struct {
        context: *const traversal.Context,
        list: *@import("../walk.zig").FileList,
        fn directory(pointer: ?*anyopaque, value: traversal.DirectoryTask) !void {
            const self: *@This() = @ptrCast(@alignCast(pointer.?));
            var task = value;
            defer task.deinit();
            try self.context.runDirectory(self.list, &task, .{ .context = self, .submit = directory });
        }
    };
    var submit = Submit{ .context = &context, .list = &list };
    try context.runRoot(&list, root, .{ .context = &submit, .submit = Submit.directory });
    try std.testing.expectEqual(@as(usize, 2), list.paths.items.len);
}

fn boxedScenario(allocator: std.mem.Allocator, io: std.Io, root: []const u8) !void {
    const NoRead = struct {
        fn process(_: ?*anyopaque, _: *parallel.Worker, _: usize, _: []const u8) !parallel.ProcessResult {
            return .{ .stats = .{}, .matched = true };
        }
    };
    const report = try discovery.searchRoots(allocator, io, &.{"hit"}, &.{root}, .{ .parallel = .{ .workers = 2 }, .walk = .{ .no_ignore = true }, .queue_capacity = 1 }, .{ .context = null, .process = NoRead.process });
    try std.testing.expectEqual(@as(usize, 2), report.workers_started);
    try std.testing.expectEqual(@as(usize, 4), report.completed);
}

test "dynamic boxed directory jobs release every injected allocation failure" {
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit(allocator);
    for (0..4) |index| {
        var buffer: [64]u8 = undefined;
        try fixture.file(try std.fmt.bufPrint(&buffer, "dir-{d}/file", .{index}), "hit\n");
    }
    var threaded = std.Io.Threaded.init(std.heap.page_allocator, .{ .concurrent_limit = .limited(1) });
    defer threaded.deinit();
    try std.testing.checkAllAllocationFailures(allocator, boxedScenario, .{ threaded.io(), fixture.root });
}

test "dynamic processor Canceled joins workers and releases queued snapshots" {
    const Cancel = struct {
        fn process(_: ?*anyopaque, _: *parallel.Worker, _: usize, _: []const u8) anyerror!parallel.ProcessResult {
            return error.Canceled;
        }
    };
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit(allocator);
    for (0..16) |index| {
        var buffer: [64]u8 = undefined;
        try fixture.file(try std.fmt.bufPrint(&buffer, "dir-{d}/file", .{index}), "hit\n");
    }
    try std.testing.expectError(error.Canceled, discovery.searchRoots(allocator, std.testing.io, &.{"hit"}, &.{fixture.root}, .{ .parallel = .{ .workers = 4 }, .queue_capacity = 2 }, .{ .context = null, .process = Cancel.process }));
}

test "dynamic mixed stdin callbacks are exclusive while ordinary files proceed" {
    const Context = struct {
        stdin_active: std.atomic.Value(usize) = .init(0),
        stdin_calls: std.atomic.Value(usize) = .init(0),
        ordinary: std.Io.Semaphore = .{},
        fn process(context: ?*anyopaque, worker: *parallel.Worker, _: usize, path: []const u8) !parallel.ProcessResult {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (std.mem.eql(u8, path, "-")) {
                const previous = self.stdin_active.fetchAdd(1, .acq_rel);
                defer _ = self.stdin_active.fetchSub(1, .acq_rel);
                try std.testing.expectEqual(@as(usize, 0), previous);
                if (self.stdin_calls.fetchAdd(1, .acq_rel) == 0) try self.ordinary.wait(worker.io);
            } else self.ordinary.post(worker.io);
            return .{ .stats = .{ .matches = 1 }, .matched = true };
        }
    };
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit(allocator);
    try fixture.file("file", "hit\n");
    const path = try std.fs.path.join(allocator, &.{ fixture.root, "file" });
    defer allocator.free(path);
    var context: Context = .{};
    const report = try discovery.searchRoots(allocator, std.testing.io, &.{"hit"}, &.{ "-", "-", path }, .{ .parallel = .{ .workers = 4 }, .queue_capacity = 1 }, .{ .context = &context, .process = Context.process });
    try std.testing.expectEqual(@as(usize, 4), report.workers_started);
    try std.testing.expectEqual(@as(usize, 3), report.completed);
    try std.testing.expectEqual(@as(usize, 0), report.failed);
    try std.testing.expectEqual(@as(usize, 2), context.stdin_calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), context.stdin_active.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), discovery.workerCount(&.{"-"}, 4));
}
