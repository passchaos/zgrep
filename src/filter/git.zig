//! Git ignore discovery. Config extraction follows ripgrep's limited
//! excludesFile recognizer; it is not a complete Git configuration parser.
const std = @import("std");
const regexz = @import("regexz");

pub fn globalExcludePath(allocator: std.mem.Allocator, io: std.Io, environment: ?*const std.process.Environ.Map) !?[]u8 {
    const home = env(environment, "HOME");
    const xdg = if (env(environment, "XDG_CONFIG_HOME")) |path| try allocator.dupe(u8, path) else if (home) |path| try std.fs.path.join(allocator, &.{ path, ".config" }) else null;
    defer if (xdg) |path| allocator.free(path);
    if (env(environment, "GIT_CONFIG_GLOBAL")) |path| {
        if (try readConfig(allocator, io, path, home)) |found| return found;
    }
    if (home) |base| {
        const path = try std.fs.path.join(allocator, &.{ base, ".gitconfig" });
        defer allocator.free(path);
        if (try readConfig(allocator, io, path, home)) |found| return found;
    }
    if (xdg) |base| {
        const path = try std.fs.path.join(allocator, &.{ base, "git/config" });
        defer allocator.free(path);
        if (try readConfig(allocator, io, path, home)) |found| return found;
    }
    if (try readConfig(allocator, io, env(environment, "GIT_CONFIG_SYSTEM") orelse "/etc/gitconfig", home)) |found| return found;
    if (xdg) |base| return try std.fs.path.join(allocator, &.{ base, "git/ignore" });
    return null;
}

fn env(environment: ?*const std.process.Environ.Map, key: []const u8) ?[]const u8 {
    const map = environment orelse return null;
    const value = map.get(key) orelse return null;
    return if (value.len == 0) null else value;
}

fn readConfig(allocator: std.mem.Allocator, io: std.Io, path: []const u8, home: ?[]const u8) !?[]u8 {
    const contents = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(16 * 1024 * 1024)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer allocator.free(contents);
    return parseExcludes(allocator, contents, home);
}

pub fn parseExcludes(allocator: std.mem.Allocator, contents: []const u8, home: ?[]const u8) !?[]u8 {
    // Reuse regexz for the owning reference's regular-expression recognizer,
    // including first-match, optional quoting and ASCII whitespace semantics.
    var regex = try regexz.Regex.init(allocator, "(?imr)^\\s*excludesfile\\s*=\\s*\"?\\s*(\\S+?)\\s*\"?\\s*$", .{ .dollar_endonly = true });
    defer regex.deinit();
    var captures = try regexz.Captures.init(allocator, regex.program);
    defer captures.deinit(allocator);
    _ = try regex.find(allocator, contents, &captures) orelse return null;
    const candidate = captures.group(contents, 1) orelse return null;
    if (!std.unicode.utf8ValidateSlice(candidate)) return null;
    if (candidate[0] == '~' and (candidate.len == 1 or candidate[1] == '/')) {
        if (home) |base| return try std.mem.concat(allocator, u8, &.{ base, candidate[1..] });
    }
    return try allocator.dupe(u8, candidate);
}

/// Read the repository's shared Git directory. A normal .git directory is
/// used directly; gitfile worktrees resolve their commondir like ripgrep.
/// Missing or malformed gitfile metadata means no exclude file, not an error.
pub fn commonDirectory(allocator: std.mem.Allocator, io: std.Io, repo: []const u8, marker_kind: std.Io.File.Kind, cwd: []const u8) !?[]u8 {
    const marker = try std.fs.path.join(allocator, &.{ repo, ".git" });
    defer allocator.free(marker);
    if (marker_kind != .file) return try allocator.dupe(u8, marker);
    const contents = try std.Io.Dir.cwd().readFileAlloc(io, marker, allocator, .limited(1024 * 1024));
    defer allocator.free(contents);
    const line = firstLine(contents);
    if (!std.unicode.utf8ValidateSlice(line)) return error.InvalidUtf8;
    if (!std.mem.startsWith(u8, line, "gitdir: ") or line.len == "gitdir: ".len) return null;
    const git_dir = try std.fs.path.resolve(allocator, &.{ cwd, line["gitdir: ".len..] });
    defer allocator.free(git_dir);
    const common_path = try std.fs.path.join(allocator, &.{ git_dir, "commondir" });
    defer allocator.free(common_path);
    const common_contents = std.Io.Dir.cwd().readFileAlloc(io, common_path, allocator, .limited(1024 * 1024)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer allocator.free(common_contents);
    const common = firstLine(common_contents);
    if (common.len == 0) return null;
    if (!std.unicode.utf8ValidateSlice(common)) return error.InvalidUtf8;
    return try std.fs.path.resolve(allocator, &.{ if (common[0] == '.') git_dir else cwd, common });
}

fn firstLine(contents: []const u8) []const u8 {
    return std.mem.trimEnd(u8, contents[0..(std.mem.indexOfScalar(u8, contents, '\n') orelse contents.len)], "\r");
}

test "Git excludes recognizer follows first match quoting tilde and sections" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { input: []const u8, expected: ?[]const u8 }{
        .{ .input = "[core]\n excludesFile = \"~/ignore\"\n", .expected = "/home/test/ignore" },
        .{ .input = "[other]\nExClUdEsFiLe=one\nexcludesFile=two\n", .expected = "one" },
        .{ .input = "excludesFile = ~user/ignore\n", .expected = "~user/ignore" },
        .{ .input = "# excludesFile = no\n", .expected = null },
        .{ .input = "[include]\npath=other\n", .expected = null },
        .{ .input = "excludesFile = \xff\n", .expected = null },
    };
    for (cases) |case| {
        const result = try parseExcludes(allocator, case.input, "/home/test");
        defer if (result) |path| allocator.free(path);
        if (case.expected) |expected| try std.testing.expectEqualStrings(expected, result.?) else try std.testing.expect(result == null);
    }
}

test "global Git config fallback and default XDG paths are owned" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    try environment.put("HOME", root);
    const config = try std.fs.path.join(allocator, &.{ root, "global" });
    defer allocator.free(config);
    try environment.put("GIT_CONFIG_GLOBAL", config);
    try environment.put("GIT_CONFIG_SYSTEM", config);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "global", .data = "[include]\npath=ignored\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".gitconfig", .data = "[core]\nexcludesFile=~/home-ignore\n" });
    const home_path = (try globalExcludePath(allocator, std.testing.io, &environment)).?;
    defer allocator.free(home_path);
    const expected = try std.fs.path.join(allocator, &.{ root, "home-ignore" });
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, home_path);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".gitconfig", .data = "" });
    const default_path = (try globalExcludePath(allocator, std.testing.io, &environment)).?;
    defer allocator.free(default_path);
    const default_expected = try std.fs.path.join(allocator, &.{ root, ".config/git/ignore" });
    defer allocator.free(default_expected);
    try std.testing.expectEqualStrings(default_expected, default_path);
}
