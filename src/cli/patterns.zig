//! Ordered CLI pattern sources. File storage stays alive while Options borrows
//! its pattern slices; failed loads leave the original Options unchanged.
//! Reuse std.Io.Reader for streaming lines and std.unicode for UTF-8 validation.
const std = @import("std");
const Options = @import("options.zig").Options;

pub const Failure = struct {
    path: ?[]const u8 = null,
    line: ?usize = null,
};

pub const Loaded = struct {
    allocator: std.mem.Allocator,
    storage: std.ArrayList([]u8) = .empty,
    stdin_consumed: bool = false,

    pub fn deinit(self: *Loaded) void {
        for (self.storage.items) |bytes| self.allocator.free(bytes);
        self.storage.deinit(self.allocator);
        self.* = undefined;
    }
};

/// Expand sources in argument order, preserving the first occurrence of each
/// pattern. A consumed stdin cannot later be used as a source or search path.
pub fn load(options: *Options, io: std.Io, failure: *Failure) !Loaded {
    failure.* = .{};
    var loaded = Loaded{ .allocator = options.allocator };
    errdefer loaded.deinit();
    if (options.mode == .files) return loaded;
    if (options.pattern_sources.items.len == 0) return error.MissingPattern;
    if (options.pattern_sources.items.len == 1 and options.patterns.items.len == 1) {
        switch (options.pattern_sources.items[0]) {
            .pattern => |pattern| {
                // Options already borrows this sole argument. Keep its array
                // and slices, but also validate directly constructed sources.
                if (!std.unicode.utf8ValidateSlice(pattern)) return error.InvalidPatternUtf8;
                if (std.mem.eql(u8, options.patterns.items[0], pattern)) return loaded;
            },
            .file => {},
        }
    }
    var collected: std.ArrayList([]const u8) = .empty;
    errdefer collected.deinit(options.allocator);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(options.allocator);
    for (options.pattern_sources.items) |source| switch (source) {
        .pattern => |pattern| {
            failure.* = .{};
            if (!std.unicode.utf8ValidateSlice(pattern)) return error.InvalidPatternUtf8;
            try appendUnique(options.allocator, &collected, &seen, pattern);
        },
        .file => |path| {
            const stdin = std.mem.eql(u8, path, "-");
            failure.* = .{ .path = if (stdin) "<stdin>" else path };
            if (stdin) {
                if (loaded.stdin_consumed) return error.StdinAlreadyConsumed;
                loaded.stdin_consumed = true;
            }
            const file = if (stdin) std.Io.File.stdin() else try std.Io.Dir.cwd().openFile(io, path, .{});
            defer if (!stdin) file.close(io);
            var buffer: [8 * 1024]u8 = undefined;
            var reader = file.readerStreaming(io, &buffer);
            const bytes = readValidated(options.allocator, &reader.interface, failure) catch |err| {
                if (err == error.ReadFailed) if (reader.err) |cause| return cause;
                return err;
            };
            // Transfer before exposing any borrowed slice to the collector.
            loaded.storage.append(options.allocator, bytes) catch |err| {
                options.allocator.free(bytes);
                return err;
            };
            var start: usize = 0;
            while (start < bytes.len) {
                const end = std.mem.indexOfScalarPos(u8, bytes, start, '\n') orelse bytes.len;
                const pattern_end = if (end < bytes.len and end > start and bytes[end - 1] == '\r') end - 1 else end;
                try appendUnique(options.allocator, &collected, &seen, bytes[start..pattern_end]);
                start = if (end < bytes.len) end + 1 else end;
            }
        },
    };
    failure.* = .{};
    if (loaded.stdin_consumed) for (options.paths.items) |path| {
        if (std.mem.eql(u8, path, "-")) return error.StdinSearchConflict;
    };
    options.patterns.deinit(options.allocator);
    options.patterns = collected;
    return loaded;
}

fn appendUnique(allocator: std.mem.Allocator, collected: *std.ArrayList([]const u8), seen: *std.StringHashMapUnmanaged(void), pattern: []const u8) !void {
    const entry = try seen.getOrPut(allocator, pattern);
    if (!entry.found_existing) try collected.append(allocator, pattern);
}

/// Validate each complete line before requesting the next. This reports an
/// invalid first line even if the producer keeps the stream open indefinitely.
fn readValidated(allocator: std.mem.Allocator, reader: *std.Io.Reader, failure: *Failure) ![]u8 {
    var storage: std.Io.Writer.Allocating = .init(allocator);
    defer storage.deinit();
    var line: usize = 1;
    while (true) : (line += 1) {
        failure.line = line;
        const start = storage.written().len;
        const ended = blk: {
            _ = reader.streamDelimiter(&storage.writer, '\n') catch |err| switch (err) {
                error.EndOfStream => break :blk false,
                error.WriteFailed => return error.OutOfMemory,
                else => return err,
            };
            break :blk true;
        };
        const bytes = storage.written();
        const end = if (ended and bytes.len > start and bytes[bytes.len - 1] == '\r') bytes.len - 1 else bytes.len;
        if (!std.unicode.utf8ValidateSlice(bytes[start..end])) return error.InvalidPatternUtf8;
        if (!ended) break;
        reader.toss(1);
        storage.writer.writeByte('\n') catch return error.OutOfMemory;
    }
    return storage.toOwnedSlice();
}

test "single pattern load keeps borrowed array and slices without allocating" {
    for ([_][]const u8{ "", "alpha", "猫" }) |text| {
        for ([_]bool{ false, true }) |distinct_source| {
            var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
            var options: Options = .init(failing.allocator());
            defer options.deinit();
            var argument: [16]u8 = undefined;
            var source_argument: [16]u8 = undefined;
            @memcpy(argument[0..text.len], text);
            @memcpy(source_argument[0..text.len], text);
            try options.addPattern(argument[0..text.len]);
            if (distinct_source) options.pattern_sources.items[0] = .{ .pattern = source_argument[0..text.len] };
            const original = options.patterns;
            const allocations = failing.alloc_index;
            const resizes = failing.resize_index;
            const allocated_bytes = failing.allocated_bytes;
            const freed_bytes = failing.freed_bytes;
            failing.fail_index = allocations;
            failing.resize_fail_index = resizes;
            var failure: Failure = .{ .path = "stale", .line = 7 };
            {
                var loaded = try load(&options, std.testing.io, &failure);
                defer loaded.deinit();
                try std.testing.expectEqual(@as(usize, 0), loaded.storage.items.len);
                try std.testing.expectEqual(@as(usize, 0), loaded.storage.capacity);
                try std.testing.expect(!loaded.stdin_consumed);
            }
            try std.testing.expect(!failing.has_induced_failure);
            try std.testing.expectEqual(allocations, failing.alloc_index);
            try std.testing.expectEqual(resizes, failing.resize_index);
            try std.testing.expectEqual(allocated_bytes, failing.allocated_bytes);
            try std.testing.expectEqual(freed_bytes, failing.freed_bytes);
            try std.testing.expect(options.patterns.items.ptr == original.items.ptr);
            try std.testing.expectEqual(original.capacity, options.patterns.capacity);
            try std.testing.expectEqual(@as(usize, 1), options.patterns.items.len);
            try std.testing.expect(options.patterns.items[0].ptr == argument[0..text.len].ptr);
            try std.testing.expectEqualStrings(text, options.patterns.items[0]);
            try std.testing.expectEqual(@as(?[]const u8, null), failure.path);
            try std.testing.expectEqual(@as(?usize, null), failure.line);
            if (text.len > 0) {
                argument[0] = 'x';
                try std.testing.expectEqual(@as(u8, 'x'), options.patterns.items[0][0]);
            }
        }
    }
}

test "single pattern load rejects directly constructed invalid UTF8 without allocating" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var options: Options = .init(failing.allocator());
    defer options.deinit();
    const invalid = "\xff";
    try options.patterns.append(options.allocator, invalid);
    try options.pattern_sources.append(options.allocator, .{ .pattern = invalid });
    const original = options.patterns;
    const allocations = failing.alloc_index;
    failing.fail_index = allocations;
    failing.resize_fail_index = failing.resize_index;
    var failure: Failure = .{ .path = "stale", .line = 7 };
    try std.testing.expectError(error.InvalidPatternUtf8, load(&options, std.testing.io, &failure));
    try std.testing.expect(!failing.has_induced_failure);
    try std.testing.expectEqual(allocations, failing.alloc_index);
    try std.testing.expect(options.patterns.items.ptr == original.items.ptr);
    try std.testing.expectEqual(original.capacity, options.patterns.capacity);
    try std.testing.expectEqualStrings(invalid, options.patterns.items[0]);
    try std.testing.expectEqual(@as(?[]const u8, null), failure.path);
    try std.testing.expectEqual(@as(?usize, null), failure.line);
}

test "single pattern load with different borrowed argument retains collection rollback" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var options: Options = .init(failing.allocator());
    defer options.deinit();
    try options.addPattern("original");
    const replacement: []const u8 = "replacement";
    options.pattern_sources.items[0] = .{ .pattern = replacement };
    const original = options.patterns;
    failing.fail_index = failing.alloc_index;
    var failure: Failure = .{};
    try std.testing.expectError(error.OutOfMemory, load(&options, std.testing.io, &failure));
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expect(options.patterns.items.ptr == original.items.ptr);
    try std.testing.expectEqual(original.capacity, options.patterns.capacity);
    try std.testing.expectEqualStrings("original", options.patterns.items[0]);
    failing.fail_index = std.math.maxInt(usize);
    var loaded = try load(&options, std.testing.io, &failure);
    defer loaded.deinit();
    try std.testing.expectEqual(@as(usize, 1), options.patterns.items.len);
    try std.testing.expectEqualStrings(replacement, options.patterns.items[0]);
    try std.testing.expect(options.patterns.items[0].ptr == replacement.ptr);
    try std.testing.expectEqual(@as(usize, 0), loaded.storage.items.len);
}

test "pattern reader retains raw bytes and reports exact invalid line" {
    for ([_][]const u8{ "", "\n", "foo\r\r\n\nbar\r", "\xef\xbb\xbffoo\n猫\n" }) |data| {
        var reader: std.Io.Reader = .fixed(data);
        var failure: Failure = .{};
        const bytes = try readValidated(std.testing.allocator, &reader, &failure);
        defer std.testing.allocator.free(bytes);
        try std.testing.expectEqualStrings(data, bytes);
    }
    var reader: std.Io.Reader = .fixed("first\nsecond\n\xff\nlast");
    var failure: Failure = .{};
    try std.testing.expectError(error.InvalidPatternUtf8, readValidated(std.testing.allocator, &reader, &failure));
    try std.testing.expectEqual(@as(?usize, 3), failure.line);
}

test "pattern reader rejects invalid complete line before reading more" {
    const Stream = struct {
        reader: std.Io.Reader,
        reads: usize = 0,
        fn read(r: *std.Io.Reader, _: *std.Io.Writer, _: std.Io.Limit) std.Io.Reader.StreamError!usize {
            const self: *@This() = @fieldParentPtr("reader", r);
            self.reads += 1;
            return error.ReadFailed;
        }
        const vtable: std.Io.Reader.VTable = .{ .stream = read };
    };
    var invalid = [_]u8{ 0xff, '\n' };
    var stream = Stream{ .reader = .{ .buffer = &invalid, .seek = 0, .end = invalid.len, .vtable = &Stream.vtable } };
    var failure: Failure = .{};
    try std.testing.expectError(error.InvalidPatternUtf8, readValidated(std.testing.allocator, &stream.reader, &failure));
    try std.testing.expectEqual(@as(usize, 0), stream.reads);
    try std.testing.expectEqual(@as(?usize, 1), failure.line);
    var valid = [_]u8{ 'o', 'k', '\n' };
    stream.reader.buffer = &valid;
    stream.reader.seek = 0;
    stream.reader.end = valid.len;
    try std.testing.expectError(error.ReadFailed, readValidated(std.testing.allocator, &stream.reader, &failure));
    try std.testing.expectEqual(@as(usize, 1), stream.reads);
    try std.testing.expectEqual(@as(?usize, 2), failure.line);
}

test "pattern sources expand in order with first duplicate and exact CRLF semantics" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "patterns", .data = "abc\n\nfoo\r\r\n\xef\xbb\xbfbar\nlast\r" });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "patterns", std.testing.allocator);
    defer std.testing.allocator.free(path);
    var options: Options = .init(std.testing.allocator);
    defer options.deinit();
    try options.addPattern("before");
    try options.addPatternFile(path);
    try options.addPattern("abc");
    try options.addPattern("after");
    var failure: Failure = .{};
    var loaded = try load(&options, std.testing.io, &failure);
    defer loaded.deinit();
    const expected = [_][]const u8{ "before", "abc", "", "foo\r", "\xef\xbb\xbfbar", "last\r", "after" };
    try std.testing.expectEqual(expected.len, options.patterns.items.len);
    for (expected, options.patterns.items) |want, actual| try std.testing.expectEqualStrings(want, actual);
    try std.testing.expect(!loaded.stdin_consumed);
    try std.testing.expectEqual(@as(usize, 1), loaded.storage.items.len);
}

test "pattern sources failed load preserves borrowed arguments and files mode skips input" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "valid", .data = "file-pattern\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "invalid", .data = "first\n\xff\n" });
    const valid = try tmp.dir.realPathFileAlloc(std.testing.io, "valid", std.testing.allocator);
    defer std.testing.allocator.free(valid);
    const invalid = try tmp.dir.realPathFileAlloc(std.testing.io, "invalid", std.testing.allocator);
    defer std.testing.allocator.free(invalid);
    var options: Options = .init(std.testing.allocator);
    defer options.deinit();
    try options.addPattern("original");
    try options.addPatternFile(valid);
    try options.addPatternFile(invalid);
    var failure: Failure = .{};
    try std.testing.expectError(error.InvalidPatternUtf8, load(&options, std.testing.io, &failure));
    try std.testing.expectEqualStrings(invalid, failure.path.?);
    try std.testing.expectEqual(@as(?usize, 2), failure.line);
    try std.testing.expectEqual(@as(usize, 1), options.patterns.items.len);
    try std.testing.expectEqualStrings("original", options.patterns.items[0]);
    options.mode = .files;
    try options.addPatternFile("missing-file");
    try options.addPatternFile("-");
    try options.addPatternFile("-");
    var loaded = try load(&options, std.testing.io, &failure);
    defer loaded.deinit();
    try std.testing.expectEqual(@as(usize, 0), loaded.storage.items.len);
    try std.testing.expect(!loaded.stdin_consumed);
}

test "pattern sources release storage at every allocation failure" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "patterns", .data = "abc\nabc\n\n猫\nlast\r" });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "patterns", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const Exercise = struct {
        fn run(allocator: std.mem.Allocator, filename: []const u8) !void {
            var options: Options = .init(allocator);
            defer options.deinit();
            try options.addPattern("before");
            try options.addPatternFile(filename);
            try options.addPattern("abc");
            try options.addPattern("after");
            var failure: Failure = .{};
            var loaded = load(&options, std.testing.io, &failure) catch |err| {
                try std.testing.expectEqual(@as(usize, 3), options.patterns.items.len);
                try std.testing.expectEqualStrings("before", options.patterns.items[0]);
                return err;
            };
            defer loaded.deinit();
            try std.testing.expectEqual(@as(usize, 6), options.patterns.items.len);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Exercise.run, .{path});
}
