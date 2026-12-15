//! Directory filtering, scoped ignore loading and Git boundary discovery.
const std = @import("std");
const ignore_mod = @import("../ignore.zig");
const Ignore = ignore_mod.Ignore;
const glob = @import("../glob.zig");
const git = @import("git.zig");
const types = @import("walk_types.zig");
const file_identity = @import("file_identity.zig");

pub fn collect(allocator: std.mem.Allocator, io: std.Io, roots: []const []const u8, options: types.Options) !types.FileList {
    var list: types.FileList = .{ .allocator = allocator };
    errdefer list.deinit();
    var context = try Context.init(allocator, io, options, &list);
    defer context.deinit();
    for (roots) |root| try context.runRoot(&list, root, null);
    return list;
}

/// Streams discovered files through `sink` without retaining paths. The
/// sink's `file` callback returns false to stop discovery early. Issues are
/// reported through the same sink.
pub fn collectStream(allocator: std.mem.Allocator, io: std.Io, roots: []const []const u8, options: types.Options, sink: types.Sink) !bool {
    var list: types.FileList = .{ .allocator = allocator, .sink = sink };
    errdefer list.deinit();
    var context = try Context.init(allocator, io, options, &list);
    defer context.deinit();
    for (roots) |root| {
        if (list.shouldStop()) break;
        try context.runRoot(&list, root, null);
    }
    return list.stopped;
}

/// A directory task owns a stable ignore snapshot and ancestor chain. All
/// borrowed configuration in Context must survive the final task join.
pub const DirectoryTask = struct {
    allocator: std.mem.Allocator,
    path: []u8,
    absolute: []u8,
    depth: usize,
    git_root: ?[]u8,
    ignore: *ignore_mod.Shared,
    ancestors: std.ArrayList([:0]u8),

    pub fn deinit(self: *DirectoryTask) void {
        self.allocator.free(self.path);
        self.allocator.free(self.absolute);
        if (self.git_root) |path| self.allocator.free(path);
        self.ignore.release();
        for (self.ancestors.items) |path| self.allocator.free(path);
        self.ancestors.deinit(self.allocator);
        self.* = undefined;
    }
};

pub const Delegate = struct {
    context: ?*anyopaque,
    /// Takes ownership on both successful and error returns.
    submit: *const fn (?*anyopaque, DirectoryTask) anyerror!void,
    file: ?*const fn (?*anyopaque, []u8) anyerror!bool = null,
};

pub const Context = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    options: types.Options,
    cwd: [:0]u8,
    ignore: *ignore_mod.Shared,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, options: types.Options, list: *types.FileList) !Context {
        if (options.glob_case_insensitive.len != 0 and options.glob_case_insensitive.len != options.globs.len) return error.InvalidGlobConfiguration;
        for (options.globs, 0..) |pattern, i| {
            try glob.validateOptions(if (std.mem.startsWith(u8, pattern, "!")) pattern[1..] else pattern, .{
                .allow_unclosed_class = false,
                .case_insensitive = options.glob_case_insensitive.len != 0 and options.glob_case_insensitive[i],
            });
        }
        const cwd = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", allocator);
        errdefer allocator.free(cwd);
        const shared = try ignore_mod.Shared.create(allocator, Ignore.init(allocator));
        errdefer shared.release();
        shared.value.ignore_file_case_insensitive = options.ignore_file_case_insensitive;
        var walker = Walker{ .list = list, .io = io, .ignore = shared, .options = options, .cwd = cwd };
        defer walker.ancestors.deinit(allocator);
        if (!options.no_ignore and options.git_global) {
            if (try git.globalExcludePath(allocator, io, options.environment)) |path| {
                defer allocator.free(path);
                try walker.readIgnore(path, cwd, .git_global, true);
            }
        }
        // Explicit ignore files remain active under --no-ignore and have the
        // lowest file-source priority, independently of their load order.
        for (options.ignore_files) |path| try walker.readIgnore(path, cwd, .explicit, false);
        return .{ .allocator = allocator, .io = io, .options = options, .cwd = cwd, .ignore = walker.ignore };
    }

    pub fn deinit(self: *Context) void {
        self.ignore.release();
        self.allocator.free(self.cwd);
        self.* = undefined;
    }

    pub fn runRoot(self: *const Context, list: *types.FileList, root: []const u8, delegate: ?Delegate) !void {
        if (list.shouldStop()) return;
        const allocator = list.allocator;
        const io = self.io;
        self.ignore.retain();
        var walker = Walker{ .list = list, .io = io, .ignore = self.ignore, .options = self.options, .cwd = self.cwd, .delegate = delegate };
        defer walker.ignore.release();
        defer walker.ancestors.deinit(allocator);
        defer walker.clearAncestors();
        if (std.mem.eql(u8, root, "-")) {
            try list.addPath(root);
            return;
        }
        const stat = std.Io.Dir.cwd().statFile(io, root, .{}) catch |err| {
            try list.addIssue(root, err);
            return;
        };
        if (stat.kind == .directory) {
            const dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch |err| {
                try list.addIssue(root, err);
                return;
            };
            defer dir.close(io);
            const absolute: [:0]u8 = dir.realPathFileAlloc(io, ".", allocator) catch |err| blk: {
                if (err == error.OutOfMemory or err == error.Canceled) return err;
                const resolved = try std.fs.path.resolve(allocator, &.{ self.cwd, root });
                defer allocator.free(resolved);
                break :blk try allocator.dupeZ(u8, resolved);
            };
            defer allocator.free(absolute);
            const git_root = try walker.loadParents(absolute);
            try walker.visit(dir, root, absolute, 0, git_root);
        } else if (stat.kind == .file) {
            // Depth-zero files bypass every filter, including file types.
            try list.addPath(root);
        }
    }

    pub fn runDirectory(self: *const Context, list: *types.FileList, task: *DirectoryTask, delegate: ?Delegate) !void {
        if (list.shouldStop()) return;
        const dir = std.Io.Dir.cwd().openDir(self.io, task.path, .{ .iterate = true, .follow_symlinks = self.options.follow }) catch |err| {
            try list.addIssue(task.path, err);
            return;
        };
        defer dir.close(self.io);
        task.ignore.retain();
        var walker = Walker{ .list = list, .io = self.io, .ignore = task.ignore, .options = self.options, .cwd = self.cwd, .ancestors = task.ancestors, .delegate = delegate };
        defer walker.ignore.release();
        defer task.ancestors = walker.ancestors;
        try walker.visit(dir, task.path, task.absolute, task.depth, task.git_root);
    }
};

const Walker = struct {
    list: *types.FileList,
    io: std.Io,
    ignore: *ignore_mod.Shared,
    options: types.Options,
    cwd: []const u8,
    delegate: ?Delegate = null,
    ancestors: std.ArrayList([:0]u8) = .empty,
    parent_paths: std.ArrayList([]u8) = .empty,

    fn clearAncestors(self: *Walker) void {
        for (self.ancestors.items) |path| self.list.allocator.free(path);
        self.ancestors.clearRetainingCapacity();
        for (self.parent_paths.items) |path| self.list.allocator.free(path);
        self.parent_paths.deinit(self.list.allocator);
        self.parent_paths = .empty;
    }

    fn loadParents(self: *Walker, root: []const u8) !?[]const u8 {
        if (self.options.no_ignore and !self.options.follow) return null;
        if (!self.options.parents and !self.options.git_ignore and !self.options.git_global and !self.options.git_exclude and !self.options.follow) return null;
        var parent = std.fs.path.dirname(root);
        while (parent) |path| {
            const owned = try self.list.allocator.dupe(u8, path);
            errdefer self.list.allocator.free(owned);
            try self.parent_paths.append(self.list.allocator, owned);
            if (std.mem.eql(u8, path, "/")) break;
            parent = std.fs.path.dirname(path);
        }
        var git_root: ?[]const u8 = null;
        var index = self.parent_paths.items.len;
        while (index > 0) {
            index -= 1;
            const path = self.parent_paths.items[index];
            if (self.options.follow) {
                const owned = try self.list.allocator.dupeZ(u8, path);
                errdefer self.list.allocator.free(owned);
                try self.ancestors.append(self.list.allocator, owned);
            }
            if (self.options.no_ignore) continue;
            const dir = std.Io.Dir.cwd().openDir(self.io, path, .{}) catch |err| {
                try self.list.addWarning(path, err, null);
                continue;
            };
            defer dir.close(self.io);
            git_root = try self.enterDirectory(dir, path, git_root, self.options.parents);
        }
        return git_root;
    }

    fn enterDirectory(self: *Walker, dir: std.Io.Dir, absolute: []const u8, parent_git: ?[]const u8, load_rules: bool) !?[]const u8 {
        var git_root = parent_git;
        var marker_kind: ?std.Io.File.Kind = null;
        if (!self.options.no_ignore and (self.options.git_ignore or self.options.git_global or self.options.git_exclude)) {
            const marker = dir.statFile(self.io, ".git", .{ .follow_symlinks = false }) catch |err| blk: {
                if (err != error.FileNotFound) {
                    const path = try std.fs.path.join(self.list.allocator, &.{ absolute, ".git" });
                    defer self.list.allocator.free(path);
                    try self.list.addWarning(path, err, null);
                }
                break :blk null;
            };
            if (marker) |stat| {
                if (stat.kind == .file or stat.kind == .directory) {
                    git_root = absolute;
                    marker_kind = stat.kind;
                }
            }
        }
        if (!load_rules or self.options.no_ignore) return git_root;
        if (self.options.ignore) try self.readNamed(absolute, ".ignore", .ignore);
        for (self.options.custom_ignore_filenames) |name| try self.readNamed(absolute, name, .custom);
        if (self.options.git_ignore) try self.readNamed(absolute, ".gitignore", .gitignore);
        if (marker_kind) |kind| {
            if (self.options.git_exclude) {
                const common = git.commonDirectory(self.list.allocator, self.io, absolute, kind, self.cwd) catch |err| blk: {
                    const path = try std.fs.path.join(self.list.allocator, &.{ absolute, ".git" });
                    defer self.list.allocator.free(path);
                    try self.list.addWarning(path, err, null);
                    break :blk null;
                };
                if (common) |git_dir| {
                    defer self.list.allocator.free(git_dir);
                    const path = try std.fs.path.join(self.list.allocator, &.{ git_dir, "info/exclude" });
                    defer self.list.allocator.free(path);
                    try self.readIgnore(path, absolute, .git_exclude, true);
                    // Git also honors a repository-local core.excludesFile
                    // (`git config core.excludesFile ~/.ignore`); it shares
                    // info/exclude's precedence.
                    const config_path = try std.fs.path.join(self.list.allocator, &.{ git_dir, "config" });
                    defer self.list.allocator.free(config_path);
                    const contents = std.Io.Dir.cwd().readFileAlloc(self.io, config_path, self.list.allocator, .limited(16 * 1024 * 1024)) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => null,
                    };
                    if (contents) |text| {
                        defer self.list.allocator.free(text);
                        const home = if (self.options.environment) |environment| environment.get("HOME") else null;
                        const exclude_path = git.parseExcludes(self.list.allocator, text, home) catch |err| switch (err) {
                            error.OutOfMemory => return error.OutOfMemory,
                            else => null,
                        };
                        if (exclude_path) |exclude| {
                            defer self.list.allocator.free(exclude);
                            try self.readIgnore(exclude, absolute, .git_exclude, true);
                        }
                    }
                }
            }
        }
        return git_root;
    }

    fn readNamed(self: *Walker, base: []const u8, name: []const u8, source: ignore_mod.Source) !void {
        const path = try std.fs.path.join(self.list.allocator, &.{ base, name });
        defer self.list.allocator.free(path);
        try self.readIgnore(path, base, source, true);
    }

    fn readIgnore(self: *Walker, path: []const u8, base: []const u8, source: ignore_mod.Source, optional: bool) !void {
        if (self.list.shouldStop()) return;
        const contents = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.list.allocator, .limited(16 * 1024 * 1024)) catch |err| {
            if (err != error.FileNotFound or !optional) try self.list.addWarning(path, err, null);
            return;
        };
        defer self.list.allocator.free(contents);
        self.ignore = try self.ignore.unique(self.list.allocator);
        var report = try self.ignore.value.addFileWithSourceReport(contents, base, source);
        defer report.deinit();
        for (report.invalid_lines.items) |invalid| {
            // ripgrep silently drops invalid UTF-8 lines; malformed globs
            // produce a warning while valid rules remain usable.
            if (invalid.err != error.InvalidUtf8) try self.list.addWarning(path, invalid.err, invalid.line);
        }
    }

    /// Run one directory scope. A scope that added ignore rules may need a
    /// private copy before rewinding, because child tasks share the snapshot.
    fn visit(self: *Walker, dir: std.Io.Dir, path: []const u8, absolute: []const u8, depth: usize, parent_git: ?[]const u8) anyerror!void {
        if (self.list.shouldStop()) return;
        if (self.options.max_depth) |max| {
            if (depth >= max) return;
        }
        const checkpoint = self.ignore.value.checkpoint();
        const result = self.visitInner(dir, path, absolute, depth, parent_git);
        if (result) |_| {} else |err| {
            self.restoreScope(checkpoint) catch |restore_err| return restore_err;
            return err;
        }
        return self.restoreScope(checkpoint);
    }

    fn restoreScope(self: *Walker, checkpoint: usize) !void {
        if (checkpoint == self.ignore.value.files.items.len) return;
        self.ignore = try self.ignore.unique(self.list.allocator);
        self.ignore.value.restore(checkpoint);
    }

    fn visitInner(self: *Walker, dir: std.Io.Dir, path: []const u8, absolute: []const u8, depth: usize, parent_git: ?[]const u8) anyerror!void {
        const allocator = self.list.allocator;
        const ancestor_count = self.ancestors.items.len;
        defer while (self.ancestors.items.len > ancestor_count) allocator.free(self.ancestors.pop().?);
        if (self.options.follow) {
            const canonical = dir.realPathFileAlloc(self.io, ".", allocator) catch |err| {
                try self.list.addIssue(path, err);
                return;
            };
            errdefer allocator.free(canonical);
            // Only a symbolic-link edge can introduce a filesystem loop.
            // Ordinary children reached through a valid alias can repeat an
            // earlier canonical directory and must still be traversed.
            try self.ancestors.append(allocator, canonical);
        }
        const git_root = try self.enterDirectory(dir, absolute, parent_git, true);
        const Entry = struct { name: []u8, kind: std.Io.File.Kind, inode_index: u32 };
        var inodes: std.ArrayList(std.Io.File.INode) = .empty;
        defer inodes.deinit(allocator);
        var entries: std.ArrayList(Entry) = .empty;
        defer {
            for (entries.items) |entry| allocator.free(entry.name);
            entries.deinit(allocator);
        }
        var iterator = dir.iterate();
        while (true) {
            if (self.list.shouldStop()) return;
            const entry = (iterator.next(self.io) catch |err| {
                try self.list.addIssue(path, err);
                break;
            }) orelse break;
            const inode_index = if (self.options.exclude_file != null) blk: {
                const index = std.math.cast(u32, inodes.items.len) orelse return error.OutOfMemory;
                try inodes.append(allocator, entry.inode);
                break :blk index;
            } else 0;
            const name = try allocator.dupe(u8, entry.name);
            errdefer allocator.free(name);
            try entries.append(allocator, .{ .name = name, .kind = entry.kind, .inode_index = inode_index });
        }
        if (self.options.sort) std.mem.sort(Entry, entries.items, {}, struct {
            fn less(_: void, a: Entry, b: Entry) bool {
                return std.mem.lessThan(u8, a.name, b.name);
            }
        }.less);
        for (entries.items) |entry| {
            if (self.list.shouldStop()) return;
            const child_path = try std.fs.path.join(allocator, &.{ path, entry.name });
            var retained = false;
            defer if (!retained) allocator.free(child_path);
            var child_absolute: ?[]u8 = null;
            var absolute_retained = false;
            defer if (!absolute_retained) if (child_absolute) |value| allocator.free(value);
            var kind = entry.kind;
            var inode: std.Io.File.INode = if (self.options.exclude_file != null) inodes.items[entry.inode_index] else 0;
            const is_symlink = kind == .sym_link;
            if (is_symlink and !self.options.follow) continue;
            if (is_symlink or kind == .unknown) {
                const stat = dir.statFile(self.io, entry.name, .{ .follow_symlinks = self.options.follow }) catch |err| {
                    if (err == error.Canceled or err == error.OutOfMemory) return err;
                    // A failed follow still has a link entry that may already
                    // be rejected by normal filters. rg omits its diagnostic.
                    if (is_symlink and !try self.acceptsEntry(child_path, entry.name, absolute, false, git_root, &child_absolute)) continue;
                    try self.list.addIssue(child_path, err);
                    continue;
                };
                kind = stat.kind;
                inode = stat.inode;
            }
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
            if (!try self.acceptsEntry(child_path, entry.name, absolute, is_dir, git_root, &child_absolute)) continue;
            if (is_dir) {
                if (self.options.max_depth) |max| {
                    if (depth + 1 >= max) continue;
                }
                if (child_absolute == null) child_absolute = try std.fs.path.join(allocator, &.{ absolute, entry.name });
                if (self.delegate) |delegate| {
                    retained = true;
                    absolute_retained = true;
                    const task = try self.makeTask(child_path, child_absolute.?, depth + 1, git_root);
                    try delegate.submit(delegate.context, task);
                    continue;
                }
                const child = dir.openDir(self.io, entry.name, .{ .iterate = true, .follow_symlinks = self.options.follow }) catch |err| {
                    try self.list.addIssue(child_path, err);
                    continue;
                };
                defer child.close(self.io);
                try self.visit(child, child_path, child_absolute.?, depth + 1, git_root);
            } else if (kind == .file) {
                if (self.options.exclude_file) |target| {
                    const excluded = file_identity.matches(target, inode, dir, self.io, entry.name) catch |err| {
                        try self.list.addIssue(child_path, err);
                        continue;
                    };
                    if (excluded) continue;
                }
                if (self.delegate) |delegate| if (delegate.file) |accept| {
                    retained = true;
                    if (!try accept(delegate.context, child_path)) self.list.stopped = true;
                    continue;
                };
                if (self.list.sink != null) {
                    try self.list.addPath(child_path);
                } else {
                    try self.list.paths.append(allocator, child_path);
                    retained = true;
                }
            }
        }
    }

    inline fn acceptsEntry(self: *Walker, path: []const u8, name: []const u8, absolute: []const u8, is_dir: bool, git_root: ?[]const u8, child_absolute: *?[]u8) !bool {
        const decision = try overrideConfigured(self.options.globs, self.options.glob_case_insensitive, overridePath(path, self.cwd), is_dir);
        if (decision == .exclude) return false;
        if (decision == .include) return true;
        if (!is_dir and hasPositive(self.options.globs)) return false;
        const ignored = if (self.ignore.value.rules.items.len == 0) ignore_mod.Decision.none else blk: {
            if (child_absolute.* == null) child_absolute.* = try std.fs.path.join(self.list.allocator, &.{ absolute, name });
            break :blk if (git_root == null and !self.options.require_git) self.ignore.value.matched(child_absolute.*.?, is_dir) else self.ignore.value.matchedWithGit(child_absolute.*.?, is_dir, git_root);
        };
        if (ignored == .ignore) return false;
        var whitelisted = ignored == .whitelist;
        if (!is_dir) if (self.options.types) |matcher| {
            const type_match = matcher.matched(path);
            if (type_match == .ignore) return false;
            whitelisted = whitelisted or type_match == .whitelist;
        };
        return whitelisted or self.options.hidden or name.len == 0 or name[0] != '.';
    }

    /// Both path buffers are consumed on every return path.
    fn makeTask(self: *Walker, path: []u8, absolute: []u8, depth: usize, git_root: ?[]const u8) !DirectoryTask {
        const allocator = self.list.allocator;
        errdefer allocator.free(path);
        errdefer allocator.free(absolute);
        const owned_git = if (git_root) |root| try allocator.dupe(u8, root) else null;
        errdefer if (owned_git) |root| allocator.free(root);
        self.ignore.retain();
        errdefer self.ignore.release();
        var ancestors: std.ArrayList([:0]u8) = .empty;
        errdefer {
            for (ancestors.items) |ancestor| allocator.free(ancestor);
            ancestors.deinit(allocator);
        }
        for (self.ancestors.items) |ancestor| {
            const owned = try allocator.dupeZ(u8, ancestor);
            errdefer allocator.free(owned);
            try ancestors.append(allocator, owned);
        }
        return .{ .allocator = allocator, .path = path, .absolute = absolute, .git_root = owned_git, .ignore = self.ignore, .ancestors = ancestors, .depth = depth };
    }
};

pub const Decision = enum { unmatched, include, exclude };
pub fn overridePath(path: []const u8, base: []const u8) []const u8 {
    var candidate = path;
    if (std.mem.startsWith(u8, candidate, "./")) candidate = candidate[2..];
    if (base.len > 0 and candidate.len > base.len and std.mem.startsWith(u8, candidate, base) and candidate[base.len] == '/') candidate = candidate[base.len + 1 ..];
    return candidate;
}
fn hasPositive(patterns: []const []const u8) bool {
    for (patterns) |pattern| if (!std.mem.startsWith(u8, pattern, "!")) return true;
    return false;
}
pub fn overrideDecision(patterns: []const []const u8, relative: []const u8, is_dir: bool) Decision {
    return overrideConfigured(patterns, &.{}, relative, is_dir) catch .exclude;
}
fn overrideConfigured(patterns: []const []const u8, cases: []const bool, relative: []const u8, is_dir: bool) !Decision {
    var decision: Decision = .unmatched;
    for (patterns, 0..) |pattern, index| {
        const exclude = std.mem.startsWith(u8, pattern, "!");
        var p = if (exclude) pattern[1..] else pattern;
        const anchored = std.mem.startsWith(u8, p, "/");
        if (anchored) p = p[1..];
        if (std.mem.endsWith(u8, p, "/")) {
            if (!is_dir) continue;
            p = p[0 .. p.len - 1];
        }
        const options = glob.Options{ .allow_unclosed_class = false, .case_insensitive = cases.len != 0 and cases[index] };
        const matched = try glob.matchesWithOptions(p, relative, options) or
            (!anchored and std.mem.indexOfScalar(u8, p, '/') == null and try glob.matchesWithOptions(p, std.fs.path.basename(relative), options));
        if (matched) decision = if (exclude) .exclude else .include;
    }
    return decision;
}
