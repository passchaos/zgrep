//! Recursive discovery. Explicit roots bypass filters; positive command-line
//! globs override ignore and hidden rules for the entry they actually match.
const std = @import("std");
const Ignore = @import("ignore.zig").Ignore;
const glob = @import("glob.zig");

pub const Options = struct {
    hidden: bool = false,
    no_ignore: bool = false,
    follow: bool = false,
    globs: []const []const u8 = &.{},
    max_depth: ?usize = null,
};

pub const Issue = struct {
    path: []const u8,
    err: anyerror,
};

pub const FileList = struct {
    allocator: std.mem.Allocator,
    paths: std.ArrayList([]const u8) = .empty,
    issues: std.ArrayList(Issue) = .empty,

    pub fn deinit(self: *FileList) void {
        for (self.paths.items) |path| self.allocator.free(path);
        for (self.issues.items) |issue| self.allocator.free(issue.path);
        self.paths.deinit(self.allocator);
        self.issues.deinit(self.allocator);
        self.* = undefined;
    }

    fn addPath(self: *FileList, path: []const u8) !void {
        const owned = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned);
        try self.paths.append(self.allocator, owned);
    }

    fn addIssue(self: *FileList, path: []const u8, err: anyerror) !void {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        const owned = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned);
        try self.issues.append(self.allocator, .{ .path = owned, .err = err });
    }
};

/// Filesystem failures are accumulated in `issues`; allocation and invalid
/// command-line glob errors are returned. A bad root does not discard files
/// collected from other roots. File content access remains the searcher's job.
pub fn collect(allocator: std.mem.Allocator, io: std.Io, roots: []const []const u8, options: Options) !FileList {
    var list: FileList = .{ .allocator = allocator };
    errdefer list.deinit();
    var ignore = Ignore.init(allocator);
    defer ignore.deinit();
    for (options.globs) |pattern| try glob.validate(if (std.mem.startsWith(u8, pattern, "!")) pattern[1..] else pattern);
    // Command-line globs are rooted at the process cwd, independently of
    // each search root. Ignore-file rules retain their own walk-relative base.
    const override_base: ?[:0]u8 = if (options.globs.len == 0) null else std.Io.Dir.cwd().realPathFileAlloc(io, ".", allocator) catch |err| blk: {
        try list.addIssue(".", err);
        break :blk null;
    };
    defer if (override_base) |base| allocator.free(base);
    var walker: Walker = .{
        .list = &list,
        .io = io,
        .ignore = &ignore,
        .options = options,
        .override_base = if (override_base) |base| base else "",
    };
    defer walker.ancestors.deinit(allocator);
    for (roots) |root| {
        if (std.mem.eql(u8, root, "-")) {
            try list.addPath(root);
            continue;
        }
        // Explicit symlink roots are followed even without --follow, like rg.
        const stat = std.Io.Dir.cwd().statFile(io, root, .{}) catch |err| {
            try list.addIssue(root, err);
            continue;
        };
        if (stat.kind == .directory) {
            const dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch |err| {
                try list.addIssue(root, err);
                continue;
            };
            defer dir.close(io);
            try walker.visit(dir, root, "", 0);
        } else if (stat.kind == .file) {
            try list.addPath(root);
        }
    }
    std.mem.sort([]const u8, list.paths.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    return list;
}

const Walker = struct {
    list: *FileList,
    io: std.Io,
    ignore: *Ignore,
    options: Options,
    override_base: []const u8,
    ancestors: std.ArrayList([:0]u8) = .empty,

    fn visit(self: *Walker, dir: std.Io.Dir, path: []const u8, relative: []const u8, depth: usize) anyerror!void {
        const allocator = self.list.allocator;
        if (self.options.max_depth) |max| {
            if (depth >= max) return;
        }
        const checkpoint = self.ignore.checkpoint();
        defer self.ignore.restore(checkpoint);
        const ancestor_count = self.ancestors.items.len;
        defer while (self.ancestors.items.len > ancestor_count) {
            allocator.free(self.ancestors.pop().?);
        };

        if (self.options.follow) {
            const canonical = dir.realPathFileAlloc(self.io, ".", allocator) catch |err| {
                try self.list.addIssue(path, err);
                return;
            };
            errdefer allocator.free(canonical);
            for (self.ancestors.items) |ancestor| {
                if (std.mem.eql(u8, canonical, ancestor)) {
                    try self.list.addIssue(path, error.SymLinkLoop);
                    allocator.free(canonical);
                    return;
                }
            }
            try self.ancestors.append(allocator, canonical);
        }

        if (!self.options.no_ignore) {
            for ([_][]const u8{ ".gitignore", ".ignore" }) |name| {
                const contents = dir.readFileAlloc(self.io, name, allocator, .limited(16 * 1024 * 1024)) catch |err| {
                    if (err != error.FileNotFound) try self.ignoreIssue(path, name, err);
                    continue;
                };
                defer allocator.free(contents);
                self.ignore.addFile(contents, relative) catch |err| {
                    try self.ignoreIssue(path, name, err);
                };
            }
        }
        var iterator = dir.iterate();
        while (true) {
            const entry = (iterator.next(self.io) catch |err| {
                try self.list.addIssue(path, err);
                return;
            }) orelse break;
            const child_relative = if (relative.len == 0) try allocator.dupe(u8, entry.name) else try std.fs.path.join(allocator, &.{ relative, entry.name });
            defer allocator.free(child_relative);
            const child_path = try std.fs.path.join(allocator, &.{ path, entry.name });
            var path_retained = false;
            defer if (!path_retained) allocator.free(child_path);

            var kind = entry.kind;
            const is_symlink = kind == .sym_link;
            if (kind == .sym_link and !self.options.follow) continue;
            if (kind == .sym_link or kind == .unknown) {
                const stat = dir.statFile(self.io, entry.name, .{ .follow_symlinks = self.options.follow }) catch |err| {
                    try self.list.addIssue(child_path, err);
                    continue;
                };
                kind = stat.kind;
            }
            // rg reports followed-link loops even when a glob or hidden rule
            // would exclude the link. Check these before entry filtering.
            if (is_symlink and kind == .directory) {
                const canonical = dir.realPathFileAlloc(self.io, entry.name, allocator) catch |err| {
                    try self.list.addIssue(child_path, err);
                    continue;
                };
                defer allocator.free(canonical);
                var loop = false;
                for (self.ancestors.items) |ancestor| {
                    if (std.mem.eql(u8, canonical, ancestor)) {
                        loop = true;
                        break;
                    }
                }
                if (loop) {
                    try self.list.addIssue(child_path, error.SymLinkLoop);
                    continue;
                }
            }
            const is_dir = kind == .directory;
            const decision = overrideDecision(self.options.globs, overridePath(child_path, self.override_base), is_dir);
            if (decision == .exclude) continue;
            if (decision != .include) {
                if (!is_dir and hasPositive(self.options.globs)) continue;
                if (!self.options.hidden and entry.name.len > 0 and entry.name[0] == '.') continue;
                if (!self.options.no_ignore and self.ignore.isIgnored(child_relative, is_dir)) continue;
            }

            if (is_dir) {
                if (self.options.max_depth) |max| {
                    if (depth + 1 >= max) continue;
                }
                const child = dir.openDir(self.io, entry.name, .{ .iterate = true, .follow_symlinks = self.options.follow }) catch |err| {
                    try self.list.addIssue(child_path, err);
                    continue;
                };
                defer child.close(self.io);
                try self.visit(child, child_path, child_relative, depth + 1);
            } else if (kind == .file) {
                try self.list.paths.append(allocator, child_path);
                path_retained = true;
            }
        }
    }

    fn ignoreIssue(self: *Walker, path: []const u8, name: []const u8, err: anyerror) !void {
        const file_path = try std.fs.path.join(self.list.allocator, &.{ path, name });
        defer self.list.allocator.free(file_path);
        try self.list.addIssue(file_path, err);
    }
};

const Decision = enum { unmatched, include, exclude };

fn overridePath(path: []const u8, base: []const u8) []const u8 {
    var candidate = path;
    if (std.mem.startsWith(u8, candidate, "./")) candidate = candidate[2..];
    if (base.len > 0 and candidate.len > base.len and
        std.mem.startsWith(u8, candidate, base) and candidate[base.len] == '/')
    {
        candidate = candidate[base.len + 1 ..];
    }
    return candidate;
}

fn hasPositive(patterns: []const []const u8) bool {
    for (patterns) |pattern| {
        if (!std.mem.startsWith(u8, pattern, "!")) return true;
    }
    return false;
}

fn overrideDecision(patterns: []const []const u8, relative: []const u8, is_dir: bool) Decision {
    var decision: Decision = .unmatched;
    for (patterns) |pattern| {
        const exclude = std.mem.startsWith(u8, pattern, "!");
        var p = if (exclude) pattern[1..] else pattern;
        const anchored = std.mem.startsWith(u8, p, "/");
        if (anchored) p = p[1..];
        if (std.mem.endsWith(u8, p, "/")) {
            if (!is_dir) continue;
            p = p[0 .. p.len - 1];
        }
        const matched = glob.matches(p, relative) or
            (!anchored and std.mem.indexOfScalar(u8, p, '/') == null and glob.matches(p, std.fs.path.basename(relative)));
        if (matched) decision = if (exclude) .exclude else .include;
    }
    return decision;
}

test "walker glob overrides preserve match order and directory-only anchors" {
    try std.testing.expectEqual(Decision.unmatched, overrideDecision(&.{"*.zig"}, "src", true));
    try std.testing.expectEqual(Decision.include, overrideDecision(&.{"*.zig"}, "src/main.zig", false));
    try std.testing.expectEqual(Decision.unmatched, overrideDecision(&.{"*.zig"}, "src/main.rs", false));
    try std.testing.expectEqual(Decision.exclude, overrideDecision(&.{"!vendor"}, "vendor", true));
    try std.testing.expectEqual(Decision.include, overrideDecision(&.{ "!main.zig", "*.zig" }, "src/main.zig", false));
    try std.testing.expectEqual(Decision.exclude, overrideDecision(&.{ "*.zig", "!main.zig" }, "src/main.zig", false));
    try std.testing.expectEqual(Decision.include, overrideDecision(&.{"/vendor/"}, "vendor", true));
    try std.testing.expectEqual(Decision.unmatched, overrideDecision(&.{"/vendor/"}, "src/vendor", true));
    try std.testing.expectEqual(Decision.unmatched, overrideDecision(&.{"vendor/"}, "vendor", false));
}

test "walker slash-containing override globs are rooted at cwd instead of search roots" {
    const candidate = overridePath("/work/tree/nested/child.txt", "/work");
    try std.testing.expectEqualStrings("tree/nested/child.txt", candidate);
    try std.testing.expectEqualStrings(candidate, overridePath("./tree/nested/child.txt", "/work"));
    try std.testing.expectEqual(Decision.include, overrideDecision(&.{ "*.txt", "!nested/**" }, candidate, false));
    try std.testing.expectEqual(Decision.exclude, overrideDecision(&.{ "*.txt", "!tree/nested/**" }, candidate, false));
    try std.testing.expectEqual(Decision.exclude, overrideDecision(&.{ "*.txt", "!**/nested/**" }, candidate, false));
    const inside_tree = overridePath("/work/tree/nested/child.txt", "/work/tree");
    try std.testing.expectEqual(Decision.exclude, overrideDecision(&.{ "*.txt", "!nested/**" }, inside_tree, false));
    try std.testing.expectEqualStrings("/outside/tree/nested/child.txt", overridePath("/outside/tree/nested/child.txt", "/work"));
    try std.testing.expectEqualStrings("/worktree/nested/child.txt", overridePath("/worktree/nested/child.txt", "/work"));
}

fn testFile(dir: std.Io.Dir, path: []const u8, contents: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| try dir.createDirPath(std.testing.io, parent);
    try dir.writeFile(std.testing.io, .{ .sub_path = path, .data = contents });
}

fn testHasPath(list: *const FileList, root: []const u8, relative: []const u8) bool {
    for (list.paths.items) |path| {
        if (path.len <= root.len or !std.mem.startsWith(u8, path, root)) continue;
        if (std.mem.eql(u8, path[root.len + 1 ..], relative)) return true;
    }
    return false;
}

test "walker positive globs bypass entry filters but preserve parent pruning" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    try testFile(tmp.dir, ".ignore", "ignored.txt\nignored/\n");
    for ([_][]const u8{ "plain.txt", "plain.rs", ".hidden.txt", "ignored.txt", "ignored/keep.txt", ".hidden/keep.txt", "src/.nested.txt" }) |path| {
        try testFile(tmp.dir, path, "needle\n");
    }

    var filtered = try collect(allocator, std.testing.io, &.{root}, .{ .globs = &.{"*.txt"} });
    defer filtered.deinit();
    try std.testing.expectEqual(@as(usize, 4), filtered.paths.items.len);
    try std.testing.expectEqual(@as(usize, 0), filtered.issues.items.len);
    try std.testing.expect(testHasPath(&filtered, root, "ignored.txt"));
    try std.testing.expect(testHasPath(&filtered, root, ".hidden.txt"));
    try std.testing.expect(testHasPath(&filtered, root, "src/.nested.txt"));
    try std.testing.expect(!testHasPath(&filtered, root, "ignored/keep.txt"));
    try std.testing.expect(!testHasPath(&filtered, root, ".hidden/keep.txt"));

    var reopened = try collect(allocator, std.testing.io, &.{root}, .{ .globs = &.{ "*.txt", "ignored", ".hidden", "!plain.txt" } });
    defer reopened.deinit();
    try std.testing.expect(testHasPath(&reopened, root, "ignored/keep.txt"));
    try std.testing.expect(testHasPath(&reopened, root, ".hidden/keep.txt"));
    try std.testing.expect(!testHasPath(&reopened, root, "plain.txt"));

    var depth_zero = try collect(allocator, std.testing.io, &.{root}, .{ .max_depth = 0 });
    defer depth_zero.deinit();
    try std.testing.expectEqual(@as(usize, 0), depth_zero.paths.items.len);
    var depth_one = try collect(allocator, std.testing.io, &.{root}, .{ .max_depth = 1, .no_ignore = true });
    defer depth_one.deinit();
    try std.testing.expect(testHasPath(&depth_one, root, "plain.txt"));
    try std.testing.expect(!testHasPath(&depth_one, root, "src/.nested.txt"));
}

test "walker retains valid roots and records missing roots and invalid ignore files" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    try testFile(tmp.dir, "valid.txt", "needle\n");
    try testFile(tmp.dir, ".ignore", "[z-a]\n");
    const missing = try std.fs.path.join(allocator, &.{ root, "missing" });
    defer allocator.free(missing);
    var files = try collect(allocator, std.testing.io, &.{ missing, root }, .{});
    defer files.deinit();
    try std.testing.expect(testHasPath(&files, root, "valid.txt"));
    try std.testing.expectEqual(@as(usize, 2), files.issues.items.len);
    try std.testing.expectEqual(error.FileNotFound, files.issues.items[0].err);
    try std.testing.expectEqualStrings(missing, files.issues.items[0].path);
    try std.testing.expectEqual(error.InvalidPattern, files.issues.items[1].err);
    try std.testing.expect(std.mem.endsWith(u8, files.issues.items[1].path, "/.ignore"));
}

test "walker follows links, reports loops and broken links, and releases the ancestor stack" {
    if (@import("builtin").os.tag == .windows or @import("builtin").os.tag == .wasi) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    try testFile(tmp.dir, "file.txt", "needle\n");
    try testFile(tmp.dir, "target/child.txt", "needle\n");
    try tmp.dir.symLink(std.testing.io, "file.txt", "file-link.txt", .{});
    try tmp.dir.symLink(std.testing.io, "target", "dir-link", .{ .is_directory = true });
    try tmp.dir.symLink(std.testing.io, ".", ".cycle", .{ .is_directory = true });
    try tmp.dir.symLink(std.testing.io, "missing", "broken", .{});

    var ordinary = try collect(allocator, std.testing.io, &.{root}, .{});
    defer ordinary.deinit();
    try std.testing.expectEqual(@as(usize, 2), ordinary.paths.items.len);
    try std.testing.expectEqual(@as(usize, 0), ordinary.issues.items.len);
    var followed = try collect(allocator, std.testing.io, &.{root}, .{ .follow = true, .globs = &.{ "*.txt", "!broken", "!.cycle" } });
    defer followed.deinit();
    try std.testing.expectEqual(@as(usize, 4), followed.paths.items.len);
    try std.testing.expect(testHasPath(&followed, root, "dir-link/child.txt"));
    try std.testing.expect(testHasPath(&followed, root, "file-link.txt"));
    try std.testing.expectEqual(@as(usize, 2), followed.issues.items.len);
    var found_loop = false;
    var found_broken = false;
    for (followed.issues.items) |issue| {
        found_loop = found_loop or issue.err == error.SymLinkLoop;
        found_broken = found_broken or issue.err == error.FileNotFound;
    }
    try std.testing.expect(found_loop and found_broken);

    const explicit_file = try std.fs.path.join(allocator, &.{ root, "file-link.txt" });
    defer allocator.free(explicit_file);
    const explicit_dir = try std.fs.path.join(allocator, &.{ root, "dir-link" });
    defer allocator.free(explicit_dir);
    var explicit = try collect(allocator, std.testing.io, &.{ explicit_file, explicit_dir }, .{ .globs = &.{"*.rs"} });
    defer explicit.deinit();
    // Explicit files bypass globs; directory contents still obey them.
    try std.testing.expectEqual(@as(usize, 1), explicit.paths.items.len);
    try std.testing.expectEqualStrings(explicit_file, explicit.paths.items[0]);
}
