const std = @import("std");
pub const FileIdentity = @import("fsz_identity").Identity;
pub const Options = struct {
    /// Sort each directory before descent. Parallel discovery uses false.
    sort: bool = true,
    hidden: bool = false,
    no_ignore: bool = false,
    follow: bool = false,
    globs: []const []const u8 = &.{},
    glob_case_insensitive: []const bool = &.{},
    max_depth: ?usize = null,
    parents: bool = true,
    ignore: bool = true,
    git_ignore: bool = true,
    git_exclude: bool = true,
    git_global: bool = true,
    require_git: bool = true,
    ignore_file_case_insensitive: bool = false,
    custom_ignore_filenames: []const []const u8 = &.{},
    ignore_files: []const []const u8 = &.{},
    environment: ?*const std.process.Environ.Map = null,
    types: ?*const @import("../types.zig").Types = null,
    /// Exclude this file after normal filtering. Explicit file roots and stdin
    /// bypass this exclusion. The caller decides whether listings use it.
    exclude_file: ?FileIdentity = null,
};

pub const Issue = struct { path: []const u8, err: anyerror, line: ?usize = null, fatal: bool = true };
pub const IssueSink = struct {
    context: ?*anyopaque,
    /// Borrowed path; false requests traversal cancellation.
    emit: *const fn (?*anyopaque, Issue) anyerror!bool,
};
pub const Sink = struct {
    context: ?*anyopaque,
    /// Borrowed path, consumed before the callback returns.
    file: *const fn (?*anyopaque, []const u8) anyerror!bool,
    issue: *const fn (?*anyopaque, Issue) anyerror!bool,
};
pub const FileList = struct {
    allocator: std.mem.Allocator,
    paths: std.ArrayList([]const u8) = .empty,
    issues: std.ArrayList(Issue) = .empty,
    sink: ?Sink = null,
    cancellation: ?*const @import("../search/types.zig").CancellationToken = null,
    stopped: bool = false,

    pub fn shouldStop(self: *const FileList) bool {
        return self.stopped or if (self.cancellation) |token| token.isCanceled() else false;
    }

    pub fn deinit(self: *FileList) void {
        for (self.paths.items) |path| self.allocator.free(path);
        for (self.issues.items) |issue| self.allocator.free(issue.path);
        self.paths.deinit(self.allocator);
        self.issues.deinit(self.allocator);
        self.* = undefined;
    }
    pub fn addPath(self: *FileList, path: []const u8) !void {
        if (self.shouldStop()) return;
        if (self.sink) |sink| {
            if (!try sink.file(sink.context, path)) self.stopped = true;
            return;
        }
        const owned = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned);
        try self.paths.append(self.allocator, owned);
    }
    pub fn addIssue(self: *FileList, path: []const u8, err: anyerror) !void {
        return self.addIssueLine(path, err, null);
    }
    pub fn addIssueLine(self: *FileList, path: []const u8, err: anyerror, line: ?usize) !void {
        return self.appendIssue(path, err, line, true);
    }
    pub fn addWarning(self: *FileList, path: []const u8, err: anyerror, line: ?usize) !void {
        return self.appendIssue(path, err, line, false);
    }
    fn appendIssue(self: *FileList, path: []const u8, err: anyerror, line: ?usize, fatal: bool) !void {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (err == error.Canceled) return error.Canceled;
        if (self.shouldStop()) return;
        if (self.sink) |sink| {
            if (!try sink.issue(sink.context, .{ .path = path, .err = err, .line = line, .fatal = fatal })) self.stopped = true;
            return;
        }
        const owned = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned);
        try self.issues.append(self.allocator, .{ .path = owned, .err = err, .line = line, .fatal = fatal });
    }
};
