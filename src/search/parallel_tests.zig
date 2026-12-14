const std = @import("std");
const parallel = @import("parallel.zig");
const types = @import("types.zig");
const Matcher = @import("../matcher.zig").Matcher;
const Workspace = @import("workspace.zig").Workspace;
const LockedAllocator = @import("parallel_allocator.zig").LockedAllocator;

const Fixture = struct {
    temporary: std.testing.TmpDir,
    paths: [12][]const u8 = undefined,
    owned_paths: [12][:0]u8 = undefined,
    count: usize = 0,

    fn init(allocator: std.mem.Allocator) !Fixture {
        var self: Fixture = .{ .temporary = std.testing.tmpDir(.{}) };
        errdefer self.deinit(allocator);
        for (0..self.paths.len) |index| {
            var buffer: [32]u8 = undefined;
            const name = try std.fmt.bufPrint(&buffer, "file-{d}.txt", .{index});
            const data = if (index % 3 == 0) "hit hit\nmiss\n" else "miss\n";
            try self.temporary.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = data });
            self.owned_paths[index] = try self.temporary.dir.realPathFileAlloc(std.testing.io, name, allocator);
            self.paths[index] = self.owned_paths[index];
            self.count += 1;
        }
        return self;
    }

    fn deinit(self: *Fixture, allocator: std.mem.Allocator) void {
        for (self.owned_paths[0..self.count]) |path| allocator.free(path);
        self.temporary.cleanup();
    }
};

fn expectComplete(report: parallel.Report, count: usize) !void {
    try std.testing.expectEqual(count, report.completed);
    try std.testing.expect(!report.cancelled);
    for (report.results) |result| try std.testing.expect(result == .searched);
}

test "parallel batches inherit search cancellation without cancelling the parent on a match" {
    var parent: types.CancellationToken = .init;
    parent.cancel();
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });
    var stopped = try parallel.searchPaths(failing.allocator(), std.testing.io, &.{"hit"}, &.{"this-path-must-not-be-opened"}, .{ .search = .{ .cancellation = &parent } }, null);
    defer stopped.deinit();
    try std.testing.expect(stopped.cancelled);
    try std.testing.expectEqual(@as(usize, 0), stopped.workers_started);
    try std.testing.expect(stopped.results[0] == .skipped);
    parent = .init;
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit(std.testing.allocator);
    var matched = try parallel.searchPaths(std.testing.allocator, std.testing.io, &.{"hit"}, &fixture.paths, .{ .workers = 1, .stop_on_match = true, .search = .{ .cancellation = &parent } }, null);
    defer matched.deinit();
    try std.testing.expect(matched.cancelled and matched.any_match);
    try std.testing.expect(!parent.isCanceled());
}

test "parallel file counts agree for one and four requested workers" {
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit(allocator);
    var serial = try parallel.searchPaths(allocator, std.testing.io, &.{"hit"}, &fixture.paths, .{ .workers = 1, .search = .{ .count_matches = true } }, null);
    defer serial.deinit();
    var concurrent = try parallel.searchPaths(allocator, std.testing.io, &.{"hit"}, &fixture.paths, .{ .workers = 4, .search = .{ .count_matches = true } }, null);
    defer concurrent.deinit();
    try expectComplete(serial, fixture.paths.len);
    try expectComplete(concurrent, fixture.paths.len);
    try std.testing.expectEqual(@as(usize, 1), serial.workers_started);
    try std.testing.expect(concurrent.workers_started >= 1 and concurrent.workers_started <= 4);
    try std.testing.expect(serial.any_match and concurrent.any_match);
    for (serial.results, concurrent.results, 0..) |expected, actual, index| {
        try std.testing.expectEqualDeep(expected, actual);
        try std.testing.expectEqual(index % 3 == 0, actual.searched.matched);
        try std.testing.expectEqual(@as(u64, if (index % 3 == 0) 2 else 0), actual.searched.stats.matches);
    }
}

const Trace = struct {
    visits: [12]std.atomic.Value(usize) = @splat(.init(0)),
    calls: [4]usize = @splat(0),
    matchers: [4]?*Matcher = @splat(null),
    workspaces: [4]?*Workspace = @splat(null),
    buffers: [4]?[*]u8 = @splat(null),

    fn process(context: ?*anyopaque, worker: *parallel.Worker, index: usize, path: []const u8) !parallel.ProcessResult {
        const self: *Trace = @ptrCast(@alignCast(context.?));
        try std.testing.expectEqual(@as(usize, 0), self.visits[index].fetchAdd(1, .monotonic));
        try std.testing.expect(worker.search_options.cancellation.? == worker.cancellation);
        const stats = try worker.searchPath(path, null);
        const id = worker.id;
        if (self.calls[id] == 0) {
            self.matchers[id] = worker.matcher;
            self.workspaces[id] = worker.workspace;
            self.buffers[id] = worker.workspace.buffer.ptr;
        } else {
            try std.testing.expect(self.matchers[id].? == worker.matcher);
            try std.testing.expect(self.workspaces[id].? == worker.workspace);
            try std.testing.expect(self.buffers[id].? == worker.workspace.buffer.ptr);
        }
        self.calls[id] += 1;
        return .{ .stats = stats, .matched = stats.match_groups > 0 };
    }
};

test "parallel callbacks claim each index once and reuse exclusive worker resources" {
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit(allocator);
    var trace: Trace = .{};
    var report = try parallel.searchPaths(allocator, std.testing.io, &.{"hit"}, &fixture.paths, .{ .workers = 4 }, .{ .context = &trace, .process = Trace.process });
    defer report.deinit();
    try expectComplete(report, fixture.paths.len);
    var reused = false;
    for (&trace.visits) |*visits| try std.testing.expectEqual(@as(usize, 1), visits.load(.monotonic));
    for (trace.calls) |calls| reused = reused or calls > 1;
    try std.testing.expect(reused);
    for (trace.matchers, 0..) |left, index| {
        if (left) |pointer| for (trace.matchers[index + 1 ..]) |right| {
            if (right) |other| try std.testing.expect(pointer != other);
        };
    }
}

test "parallel file failures are recorded and other files still complete" {
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit(allocator);
    const missing = try fixture.temporary.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(missing);
    const bad_path = try std.fmt.allocPrint(allocator, "{s}/missing.txt", .{missing});
    defer allocator.free(bad_path);
    var report = try parallel.searchPaths(allocator, std.testing.io, &.{"hit"}, &.{ fixture.paths[0], bad_path, fixture.paths[1] }, .{ .workers = 4 }, null);
    defer report.deinit();
    try std.testing.expectEqual(@as(usize, 3), report.completed);
    try std.testing.expect(report.any_match and !report.cancelled);
    try std.testing.expect(report.results[0] == .searched);
    try std.testing.expect(report.results[1] == .failed);
    try std.testing.expect(report.results[2] == .searched);
    try std.testing.expect(report.results[0].searched.matched);
    try std.testing.expect(!report.results[2].searched.matched);
}

test "stop on match cancels remaining indices and preserves the matching result" {
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit(allocator);
    var cancellation: types.CancellationToken = .init;
    var report = try parallel.searchPaths(allocator, std.testing.io, &.{"hit"}, &fixture.paths, .{ .workers = 1, .stop_on_match = true, .cancellation = &cancellation }, null);
    defer report.deinit();
    try std.testing.expectEqual(@as(usize, 1), report.completed);
    try std.testing.expect(report.any_match and report.cancelled and cancellation.isCanceled());
    try std.testing.expect(report.results[0] == .searched and report.results[0].searched.matched);
    for (report.results[1..]) |result| try std.testing.expect(result == .skipped);

    const all_matching: [12][]const u8 = @splat(fixture.paths[0]);
    var concurrent = try parallel.searchPaths(allocator, std.testing.io, &.{"hit"}, &all_matching, .{ .workers = 4, .stop_on_match = true }, null);
    defer concurrent.deinit();
    try std.testing.expect(concurrent.cancelled and concurrent.any_match);
    try std.testing.expect(concurrent.completed >= 1 and concurrent.completed <= concurrent.workers_started);
    try std.testing.expect(concurrent.completed < all_matching.len);
}

test "already canceled batches do not initialize or claim workers" {
    var cancellation: types.CancellationToken = .init;
    cancellation.cancel();
    var report = try parallel.searchPaths(std.testing.allocator, std.testing.io, &.{"hit"}, &.{ "one", "two" }, .{ .workers = 4, .cancellation = &cancellation }, null);
    defer report.deinit();
    try std.testing.expectEqual(@as(usize, 0), report.workers_started);
    try std.testing.expectEqual(@as(usize, 0), report.completed);
    try std.testing.expect(report.cancelled and !report.any_match);
    for (report.results) |result| try std.testing.expect(result == .skipped);
}

test "processor cooperative cancellation stops later jobs without an I/O error" {
    const Cancel = struct {
        fn process(_: ?*anyopaque, worker: *parallel.Worker, _: usize, path: []const u8) !parallel.ProcessResult {
            worker.cancellation.cancel();
            const stats = try worker.searchPath(path, null);
            try std.testing.expect(stats.stopped);
            return .{ .stats = stats, .matched = false };
        }
    };
    var report = try parallel.searchPaths(std.testing.allocator, std.testing.io, &.{"hit"}, &.{ "missing-first", "missing-second" }, .{ .workers = 1 }, .{ .context = null, .process = Cancel.process });
    defer report.deinit();
    try std.testing.expect(report.cancelled and !report.any_match);
    try std.testing.expectEqual(@as(usize, 1), report.completed);
    try std.testing.expect(report.results[0] == .searched);
    try std.testing.expect(report.results[1] == .skipped);
}

test "default processor filters binary Quit results even after an earlier match" {
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit(allocator);
    const data = try allocator.alloc(u8, 80008);
    defer allocator.free(data);
    @memcpy(data[0..4], "hit\n");
    var index: usize = 4;
    while (index < 80004) : (index += 2) @memcpy(data[index..][0..2], "x\n");
    @memcpy(data[80004..], "no\x00\n");
    try fixture.temporary.dir.writeFile(std.testing.io, .{ .sub_path = "binary", .data = data });
    const binary_path = try fixture.temporary.dir.realPathFileAlloc(std.testing.io, "binary", allocator);
    defer allocator.free(binary_path);
    var report = try parallel.searchPaths(allocator, std.testing.io, &.{"hit"}, &.{ binary_path, fixture.paths[1] }, .{ .workers = 1, .stop_on_match = true, .search = .{ .binary = .quit } }, null);
    defer report.deinit();
    try expectComplete(report, 2);
    try std.testing.expect(!report.any_match);
    try std.testing.expect(report.results[0].searched.stats.match_groups > 0);
    try std.testing.expect(report.results[0].searched.stats.binary_offset != null);
    try std.testing.expect(!report.results[0].searched.matched);
}

test "concurrent startup failure falls back to the caller without lost jobs" {
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit(allocator);
    var threaded = std.Io.Threaded.init(std.heap.page_allocator, .{ .concurrent_limit = .limited(0) });
    defer threaded.deinit();
    var report = try parallel.searchPaths(allocator, threaded.io(), &.{"hit"}, &fixture.paths, .{ .workers = 4 }, null);
    defer report.deinit();
    try expectComplete(report, fixture.paths.len);
    try std.testing.expectEqual(@as(usize, 1), report.workers_started);
    try std.testing.expect(report.any_match);
}

test "worker selection bounds auto mode and makes every stdin batch serial" {
    try std.testing.expectEqual(@as(usize, 0), parallel.workerCount(&.{}, 4));
    try std.testing.expectEqual(@as(usize, 2), parallel.workerCount(&.{ "a", "b" }, 100));
    try std.testing.expectEqual(@as(usize, 1), parallel.workerCount(&.{ "a", "-", "b" }, 4));
    const many: [20][]const u8 = @splat("file");
    const automatic = parallel.workerCount(&many, 0);
    try std.testing.expect(automatic >= 1 and automatic <= 12);
    const Count = struct {
        fn process(_: ?*anyopaque, worker: *parallel.Worker, _: usize, _: []const u8) !parallel.ProcessResult {
            try std.testing.expectEqual(@as(usize, 0), worker.id);
            return .{ .stats = .{}, .matched = false };
        }
    };
    var report = try parallel.searchPaths(std.testing.allocator, std.testing.io, &.{"hit"}, &.{ "a", "-", "b" }, .{ .workers = 4 }, .{ .context = null, .process = Count.process });
    defer report.deinit();
    try expectComplete(report, 3);
    try std.testing.expectEqual(@as(usize, 1), report.workers_started);
}

test "a nonthreadsafe fixed buffer allocator can serve all workers safely" {
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit(allocator);
    const storage = try allocator.alloc(u8, 1024 * 1024);
    defer allocator.free(storage);
    var fixed = std.heap.FixedBufferAllocator.init(storage);
    var report = try parallel.searchPaths(fixed.allocator(), std.testing.io, &.{"hit"}, &fixture.paths, .{ .workers = 4 }, null);
    defer report.deinit();
    try expectComplete(report, fixture.paths.len);
    try std.testing.expect(report.any_match);
}

test "allocator wrapper forwards aligned allocation resizing and deallocation" {
    var locked: LockedAllocator = .{ .child = std.testing.allocator, .io = std.testing.io };
    const allocator = locked.allocator();
    var memory = try allocator.alloc(u64, 8);
    defer allocator.free(memory);
    for (memory, 0..) |*value, index| value.* = index;
    memory = try allocator.realloc(memory, 64);
    for (memory[0..8], 0..) |value, index| try std.testing.expectEqual(@as(u64, index), value);
    memory = try allocator.realloc(memory, 4);
    for (memory, 0..) |value, index| try std.testing.expectEqual(@as(u64, index), value);
}

fn initializationScenario(allocator: std.mem.Allocator, io: std.Io) !void {
    const NoInput = struct {
        fn process(_: ?*anyopaque, _: *parallel.Worker, _: usize, _: []const u8) !parallel.ProcessResult {
            return .{ .stats = .{}, .matched = false };
        }
    };
    var report = try parallel.searchPaths(allocator, io, &.{"(?P<name>needle)"}, &.{ "one", "two", "three", "four" }, .{ .workers = 4 }, .{ .context = null, .process = NoInput.process });
    defer report.deinit();
    try expectComplete(report, 4);
}

test "every parallel initialization allocation failure releases prior workers" {
    var threaded = std.Io.Threaded.init(std.heap.page_allocator, .{ .concurrent_limit = .limited(0) });
    defer threaded.deinit();
    try std.testing.checkAllAllocationFailures(std.testing.allocator, initializationScenario, .{threaded.io()});
}

test "processor Canceled is propagated after joining every worker" {
    const Cancel = struct {
        fn process(_: ?*anyopaque, _: *parallel.Worker, _: usize, _: []const u8) anyerror!parallel.ProcessResult {
            return error.Canceled;
        }
    };
    try std.testing.expectError(error.Canceled, parallel.searchPaths(std.testing.allocator, std.testing.io, &.{"hit"}, &.{ "one", "two", "three", "four" }, .{ .workers = 4 }, .{ .context = null, .process = Cancel.process }));
}

test "external I/O cancellation joins running processors and frees the batch" {
    const Context = struct {
        started: std.Io.Semaphore = .{},
        blocked: std.Io.Semaphore = .{},
        active: std.atomic.Value(usize) = .init(0),

        fn process(context: ?*anyopaque, worker: *parallel.Worker, _: usize, _: []const u8) anyerror!parallel.ProcessResult {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            _ = self.active.fetchAdd(1, .monotonic);
            defer _ = self.active.fetchSub(1, .monotonic);
            self.started.post(worker.io);
            try self.blocked.wait(worker.io);
            return .{ .stats = .{}, .matched = false };
        }

        fn run(self: *@This(), io: std.Io) !void {
            var report = try parallel.searchPaths(std.testing.allocator, io, &.{"hit"}, &.{ "one", "two", "three", "four" }, .{ .workers = 4 }, .{ .context = self, .process = process });
            defer report.deinit();
            return error.ExpectedCancellation;
        }
    };
    const io = std.testing.io;
    var context: Context = .{};
    var future = io.concurrent(Context.run, .{ &context, io }) catch return error.SkipZigTest;
    defer _ = future.cancel(io) catch {};
    try context.started.wait(io);
    try std.testing.expectError(error.Canceled, future.cancel(io));
    try std.testing.expectEqual(@as(usize, 0), context.active.load(.monotonic));
}
