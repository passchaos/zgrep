//! Recursive discovery with Git-aware ignore, type and glob filtering.
const std = @import("std");
const implementation = @import("filter/walker.zig");
const model = @import("filter/walk_types.zig");
pub const Options = model.Options;
pub const Issue = model.Issue;
pub const FileList = model.FileList;
pub const Sink = model.Sink;
pub const IssueSink = model.IssueSink;
pub const FileIdentity = model.FileIdentity;
pub const collect = implementation.collect;
pub const collectStream = implementation.collectStream;
const Decision = implementation.Decision;
const overridePath = implementation.overridePath;
const overrideDecision = implementation.overrideDecision;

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
    try std.testing.expectEqual(@as(usize, 1), followed.issues.items.len);
    var found_loop = false;
    var found_broken = false;
    for (followed.issues.items) |issue| {
        found_loop = found_loop or issue.err == error.SymLinkLoop;
        found_broken = found_broken or issue.err == error.FileNotFound;
    }
    try std.testing.expect(found_loop and !found_broken);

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

test "walker follows ordinary descendants of valid aliases while pruning link edges" {
    if (@import("builtin").os.tag == .windows or @import("builtin").os.tag == .wasi) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    try testFile(tmp.dir, "target/root.txt", "needle\n");
    try testFile(tmp.dir, "target/nested/child.txt", "needle\n");
    try tmp.dir.symLink(std.testing.io, "target/nested", "alias", .{ .is_directory = true });
    try tmp.dir.symLink(std.testing.io, "..", "target/nested/up", .{ .is_directory = true });
    try tmp.dir.symLink(std.testing.io, ".", "target/nested/self", .{ .is_directory = true });
    var files = try collect(allocator, std.testing.io, &.{root}, .{ .follow = true });
    defer files.deinit();
    try std.testing.expectEqual(@as(usize, 5), files.paths.items.len);
    try std.testing.expect(testHasPath(&files, root, "alias/up/nested/child.txt"));
    for (files.issues.items) |issue| try std.testing.expectEqual(error.SymLinkLoop, issue.err);
}

test "identity exclusion skips target hard links and followed aliases but preserves explicit roots" {
    if (@import("builtin").os.tag == .windows or @import("builtin").os.tag == .wasi) return error.SkipZigTest;
    const identity = @import("fsz_identity");
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    try testFile(tmp.dir, "out", "needle\n");
    try testFile(tmp.dir, "input", "needle\n");
    try tmp.dir.hardLink("out", tmp.dir, "hard", std.testing.io, .{});
    try tmp.dir.symLink(std.testing.io, "out", "alias", .{});
    const target = try identity.fromPath(tmp.dir, std.testing.io, "out");
    var ordinary = try collect(allocator, std.testing.io, &.{root}, .{ .no_ignore = true, .exclude_file = target });
    defer ordinary.deinit();
    try std.testing.expectEqual(@as(usize, 1), ordinary.paths.items.len);
    try std.testing.expect(testHasPath(&ordinary, root, "input"));
    var followed = try collect(allocator, std.testing.io, &.{root}, .{ .no_ignore = true, .follow = true, .exclude_file = target, .globs = &.{ "out", "hard", "alias", "input" } });
    defer followed.deinit();
    try std.testing.expectEqual(@as(usize, 1), followed.paths.items.len);
    try std.testing.expectEqual(@as(usize, 0), followed.issues.items.len);
    const out = try std.fs.path.join(allocator, &.{ root, "out" });
    defer allocator.free(out);
    var explicit = try collect(allocator, std.testing.io, &.{ out, "-", root }, .{ .exclude_file = target });
    defer explicit.deinit();
    try std.testing.expectEqual(@as(usize, 3), explicit.paths.items.len);
    try std.testing.expectEqualStrings(out, explicit.paths.items[0]);
    try std.testing.expectEqualStrings("-", explicit.paths.items[1]);
    var wrong_device = target;
    wrong_device.device ^= 1;
    var distinct = try collect(allocator, std.testing.io, &.{root}, .{ .no_ignore = true, .exclude_file = wrong_device });
    defer distinct.deinit();
    try std.testing.expectEqual(@as(usize, 3), distinct.paths.items.len);
    try std.testing.checkAllAllocationFailures(allocator, identityAllocationWalk, .{ root, target });
}

fn identityAllocationWalk(allocator: std.mem.Allocator, root: []const u8, target: FileIdentity) !void {
    var files = try collect(allocator, std.testing.io, &.{root}, .{ .no_ignore = true, .follow = true, .exclude_file = target });
    defer files.deinit();
    try std.testing.expectEqual(@as(usize, 1), files.paths.items.len);
    try std.testing.expectEqual(@as(usize, 0), files.issues.items.len);
    try std.testing.expect(testHasPath(&files, root, "input"));
}

test "identity exclusion follows ordinary filters and reports lookup errors without losing files" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const identity = @import("fsz_identity");
    const Fault = struct {
        var dir: ?std.Io.Dir = null;
        var remove: bool = false;
        var cancel: bool = false;
        var calls: usize = 0;
        fn check(userdata: ?*anyopaque) std.Io.Cancelable!void {
            calls += 1;
            if (cancel) return error.Canceled;
            if (remove) {
                remove = false;
                dir.?.deleteFile(std.testing.io, "candidate") catch unreachable;
            }
            return std.testing.io.vtable.checkCancel(userdata);
        }
    };
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    try testFile(tmp.dir, "candidate", "needle\n");
    try testFile(tmp.dir, "other", "needle\n");
    var target = try identity.fromPath(tmp.dir, std.testing.io, "candidate");
    var vtable = std.testing.io.vtable.*;
    vtable.checkCancel = Fault.check;
    const io = std.Io{ .userdata = std.testing.io.userdata, .vtable = &vtable };
    Fault.dir = tmp.dir;
    defer {
        Fault.dir = null;
        Fault.remove = false;
        Fault.cancel = false;
    }
    Fault.remove = true;
    var missing = try collect(allocator, io, &.{root}, .{ .no_ignore = true, .exclude_file = target });
    defer missing.deinit();
    try std.testing.expectEqual(@as(usize, 1), missing.paths.items.len);
    try std.testing.expect(testHasPath(&missing, root, "other"));
    try std.testing.expectEqual(@as(usize, 1), missing.issues.items.len);
    try std.testing.expectEqual(error.FileNotFound, missing.issues.items[0].err);
    try testFile(tmp.dir, "candidate", "needle\n");
    target = try identity.fromPath(tmp.dir, std.testing.io, "candidate");
    Fault.cancel = true;
    Fault.calls = 0;
    var filtered = try collect(allocator, io, &.{root}, .{ .no_ignore = true, .exclude_file = target, .globs = &.{"!candidate"} });
    defer filtered.deinit();
    try std.testing.expectEqual(@as(usize, 1), filtered.paths.items.len);
    try std.testing.expectEqual(@as(usize, 0), filtered.issues.items.len);
    try std.testing.expectEqual(@as(usize, 0), Fault.calls);
    try std.testing.expectError(error.Canceled, collect(allocator, io, &.{root}, .{ .no_ignore = true, .exclude_file = target }));
}

test "walker requires Git for VCS rules and respects source priority across scopes" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    // std.testing.tmpDir lives inside this Git repository's cache. Place the
    // nonrepository fixture under /tmp so ancestor discovery stays enabled.
    const external_name = try std.mem.concat(allocator, u8, &.{ "/tmp/zgrep-vcs-", &tmp.sub_path });
    defer allocator.free(external_name);
    try std.Io.Dir.cwd().createDir(std.testing.io, external_name, .default_dir);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, external_name) catch {};
    const directory = try std.Io.Dir.cwd().openDir(std.testing.io, external_name, .{ .iterate = true });
    defer directory.close(std.testing.io);
    const root = try directory.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    try testFile(directory, ".gitignore", "vcs-only.txt\n");
    try testFile(directory, "vcs-only.txt", "needle\n");
    var outside = try collect(allocator, std.testing.io, &.{root}, .{ .parents = false });
    defer outside.deinit();
    try std.testing.expect(testHasPath(&outside, root, "vcs-only.txt"));
    var forced = try collect(allocator, std.testing.io, &.{root}, .{ .parents = false, .require_git = false });
    defer forced.deinit();
    try std.testing.expect(!testHasPath(&forced, root, "vcs-only.txt"));
    try directory.createDirPath(std.testing.io, ".git");
    try testFile(directory, ".ignore", "!keep.txt\n");
    try testFile(directory, "src/.gitignore", "keep.txt\n");
    try testFile(directory, "src/keep.txt", "needle\n");
    var repository = try collect(allocator, std.testing.io, &.{root}, .{});
    defer repository.deinit();
    try std.testing.expect(!testHasPath(&repository, root, "vcs-only.txt"));
    try std.testing.expect(testHasPath(&repository, root, "src/keep.txt"));
}

test "walker parent Git discovery survives parent-rule disable and nested barriers" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    try tmp.dir.createDirPath(std.testing.io, ".git");
    try tmp.dir.createDirPath(std.testing.io, "src/nested/.git");
    try testFile(tmp.dir, ".gitignore", "parent.txt\n*.tmp\n");
    try testFile(tmp.dir, "src/.gitignore", "local.txt\n");
    try testFile(tmp.dir, "src/parent.txt", "needle\n");
    try testFile(tmp.dir, "src/local.txt", "needle\n");
    try testFile(tmp.dir, "src/nested/keep.tmp", "needle\n");
    const src = try std.fs.path.join(allocator, &.{ root, "src" });
    defer allocator.free(src);
    var normal = try collect(allocator, std.testing.io, &.{src}, .{});
    defer normal.deinit();
    try std.testing.expect(!testHasPath(&normal, src, "parent.txt"));
    try std.testing.expect(testHasPath(&normal, src, "nested/keep.tmp"));
    var no_parent_rules = try collect(allocator, std.testing.io, &.{src}, .{ .parents = false });
    defer no_parent_rules.deinit();
    try std.testing.expect(testHasPath(&no_parent_rules, src, "parent.txt"));
    try std.testing.expect(!testHasPath(&no_parent_rules, src, "local.txt"));
}

test "walker types whitelist hidden entries but ignore rejection still wins" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    for ([_][]const u8{ ".hidden.zig", "ignored.zig", "main.rs" }) |path| try testFile(tmp.dir, path, "needle\n");
    try testFile(tmp.dir, ".ignore", "ignored.zig\n");
    var matcher = try @import("types.zig").Types.init(allocator);
    defer matcher.deinit();
    try matcher.select("zig", false);
    try matcher.validateSelections();
    var selected = try collect(allocator, std.testing.io, &.{root}, .{ .types = &matcher });
    defer selected.deinit();
    try std.testing.expect(testHasPath(&selected, root, ".hidden.zig"));
    try std.testing.expect(!testHasPath(&selected, root, "ignored.zig"));
    try std.testing.expect(!testHasPath(&selected, root, "main.rs"));
    var overridden = try collect(allocator, std.testing.io, &.{root}, .{ .types = &matcher, .globs = &.{ "ignored.zig", "*.rs" } });
    defer overridden.deinit();
    try std.testing.expect(testHasPath(&overridden, root, "ignored.zig"));
    try std.testing.expect(testHasPath(&overridden, root, "main.rs"));
}

fn allocationWalk(allocator: std.mem.Allocator, root: []const u8) !void {
    var files = try collect(allocator, std.testing.io, &.{root}, .{});
    defer files.deinit();
    try std.testing.expect(testHasPath(&files, root, "keep.txt"));
    try std.testing.expectEqual(@as(usize, 1), files.issues.items.len);
    try std.testing.expectEqual(@as(?usize, 2), files.issues.items[0].line);
    try std.testing.expect(!files.issues.items[0].fatal);
}

test "walker releases ancestors and partial warning metadata on allocation failures" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    try tmp.dir.createDirPath(std.testing.io, ".git");
    try testFile(tmp.dir, ".ignore", "ignored.txt\n[z-a]\n");
    try testFile(tmp.dir, "keep.txt", "needle\n");
    try testFile(tmp.dir, "ignored.txt", "needle\n");
    try std.testing.checkAllAllocationFailures(allocator, allocationWalk, .{root});
}

test "walker sorted traversal keeps root order and sorts directory components" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    try testFile(tmp.dir, "lib/code.py", "needle\n");
    try testFile(tmp.dir, "lib.py", "needle\n");
    try testFile(tmp.dir, "z.txt", "needle\n");
    var entries = try collect(allocator, std.testing.io, &.{root}, .{});
    defer entries.deinit();
    try std.testing.expect(std.mem.endsWith(u8, entries.paths.items[0], "/lib/code.py"));
    try std.testing.expect(std.mem.endsWith(u8, entries.paths.items[1], "/lib.py"));
    const z = try std.fs.path.join(allocator, &.{ root, "z.txt" });
    defer allocator.free(z);
    const python = try std.fs.path.join(allocator, &.{ root, "lib.py" });
    defer allocator.free(python);
    var explicit = try collect(allocator, std.testing.io, &.{ z, python }, .{});
    defer explicit.deinit();
    try std.testing.expectEqualStrings(z, explicit.paths.items[0]);
    try std.testing.expectEqualStrings(python, explicit.paths.items[1]);
}

test "walker collectStream stops when the sink declines a file" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try testFile(tmp.dir, "a.txt", "a\n");
    try testFile(tmp.dir, "b.txt", "b\n");
    try testFile(tmp.dir, "c.txt", "c\n");
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    const Context = struct {
        seen: usize = 0,
        fn file(raw: ?*anyopaque, _: []const u8) anyerror!bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.seen += 1;
            return false;
        }
        fn issue(_: ?*anyopaque, _: Issue) anyerror!bool {
            return true;
        }
    };
    var context = Context{};
    const stopped = try collectStream(allocator, std.testing.io, &.{root}, .{ .parents = false }, .{
        .context = &context,
        .file = Context.file,
        .issue = Context.issue,
    });
    try std.testing.expect(stopped);
    try std.testing.expectEqual(@as(usize, 1), context.seen);
}

test "walker honors a repository-local core.excludesFile" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    try tmp.dir.createDirPath(std.testing.io, ".git");
    const exclude_path = try std.fs.path.join(allocator, &.{ root, "repo-ignore" });
    defer allocator.free(exclude_path);
    const config = try std.mem.concat(allocator, u8, &.{ "[core]\n\texcludesFile = ", exclude_path, "\n" });
    defer allocator.free(config);
    try testFile(tmp.dir, ".git/config", config);
    try testFile(tmp.dir, "repo-ignore", "secret.txt\n");
    try testFile(tmp.dir, "secret.txt", "needle\n");
    try testFile(tmp.dir, "keep.txt", "needle\n");
    var entries = try collect(allocator, std.testing.io, &.{root}, .{ .parents = false });
    defer entries.deinit();
    try std.testing.expect(!testHasPath(&entries, root, "secret.txt"));
    try std.testing.expect(testHasPath(&entries, root, "keep.txt"));
}
