//! Scoped .gitignore/.ignore rules. Call `isIgnored` for each entry before
//! descending into directories, and restore the checkpoint when leaving a
//! directory. Matching does not inspect ancestors or read the filesystem.
const std = @import("std");
const glob = @import("glob.zig");

pub const Ignore = struct {
    allocator: std.mem.Allocator,
    files: std.ArrayList(File) = .empty,
    rules: std.ArrayList(Rule) = .empty,

    const File = struct {
        contents: []u8,
        base: []u8,
        first_rule: usize,
    };

    const Rule = struct {
        pattern: []const u8,
        base: []const u8,
        negated: bool,
        directory_only: bool,
        basename_only: bool,
    };

    pub fn init(allocator: std.mem.Allocator) Ignore {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Ignore) void {
        self.restore(0);
        self.rules.deinit(self.allocator);
        self.files.deinit(self.allocator);
        self.* = undefined;
    }

    /// An opaque stack position. Save before adding a directory's ignore files.
    pub fn checkpoint(self: *const Ignore) usize {
        return self.files.items.len;
    }

    /// Release all files added after a checkpoint. A checkpoint must belong to
    /// this instance and must not refer to an already discarded stack position.
    pub fn restore(self: *Ignore, position: usize) void {
        std.debug.assert(position <= self.files.items.len);
        while (self.files.items.len > position) {
            const file = self.files.pop().?;
            self.rules.shrinkRetainingCapacity(file.first_rule);
            self.allocator.free(file.contents);
            self.allocator.free(file.base);
        }
    }

    /// Copy both arguments and append rules in file order. `base` is the
    /// directory containing this file, relative to the walk root. An empty
    /// string or `.` denotes the root. Addition is atomic on any error.
    pub fn addFile(self: *Ignore, contents: []const u8, base: []const u8) !void {
        const owned_contents = try self.allocator.dupe(u8, contents);
        errdefer self.allocator.free(owned_contents);
        const owned_base = try self.allocator.dupe(u8, normalize(base));
        errdefer self.allocator.free(owned_base);
        const first_rule = self.rules.items.len;
        errdefer self.rules.shrinkRetainingCapacity(first_rule);

        var lines = std.mem.splitScalar(u8, owned_contents, '\n');
        var first_line = true;
        while (lines.next()) |raw_line| {
            var line: []const u8 = raw_line;
            if (first_line and std.mem.startsWith(u8, line, "\xef\xbb\xbf")) line = line[3..];
            first_line = false;
            if (std.mem.endsWith(u8, line, "\r")) line = line[0 .. line.len - 1];
            if (line.len == 0 or line[0] == '#') continue;
            line = trimTrailingSpaces(line);
            if (line.len == 0) continue;

            var negated = false;
            if (line[0] == '!') {
                negated = true;
                line = line[1..];
            }
            var anchored = false;
            if (std.mem.startsWith(u8, line, "/")) {
                anchored = true;
                line = line[1..];
            }
            if (line.len == 0) continue;
            var directory_only = false;
            if (line[line.len - 1] == '/') {
                directory_only = true;
                line = line[0 .. line.len - 1];
                // ripgrep treats an escaped trailing slash as directory-only.
                if (std.mem.endsWith(u8, line, "\\")) line = line[0 .. line.len - 1];
            }
            if (line.len == 0) continue;
            try glob.validate(line);
            try self.rules.append(self.allocator, .{
                .pattern = line,
                .base = owned_base,
                .negated = negated,
                .directory_only = directory_only,
                .basename_only = !anchored and std.mem.indexOfScalar(u8, line, '/') == null,
            });
        }
        try self.files.append(self.allocator, .{
            .contents = owned_contents,
            .base = owned_base,
            .first_rule = first_rule,
        });
    }

    /// Match a root-relative entry. Later matching rules win, including rules
    /// added by deeper scopes. This method allocates no memory. A negative
    /// result for a child does not make an ignored parent traversable.
    pub fn isIgnored(self: *const Ignore, relative_path: []const u8, is_dir: bool) bool {
        const path = normalize(relative_path);
        if (path.len == 0) return false;
        var i = self.rules.items.len;
        while (i > 0) {
            i -= 1;
            const rule = self.rules.items[i];
            if (rule.directory_only and !is_dir) continue;
            var candidate = path;
            if (rule.base.len > 0) {
                if (path.len <= rule.base.len or !std.mem.startsWith(u8, path, rule.base)) continue;
                if (path[rule.base.len] != '/') continue;
                candidate = path[rule.base.len + 1 ..];
            }
            if (rule.basename_only) {
                if (std.mem.lastIndexOfScalar(u8, candidate, '/')) |slash| candidate = candidate[slash + 1 ..];
            }
            if (glob.matches(rule.pattern, candidate)) return !rule.negated;
        }
        return false;
    }
};

fn normalize(raw_path: []const u8) []const u8 {
    var path = raw_path;
    while (std.mem.startsWith(u8, path, "./")) path = path[2..];
    while (std.mem.endsWith(u8, path, "/")) path = path[0 .. path.len - 1];
    if (std.mem.eql(u8, path, ".")) return "";
    return path;
}

fn trimTrailingSpaces(line: []const u8) []const u8 {
    var first_space: ?usize = null;
    var i: usize = 0;
    while (i < line.len) {
        switch (line[i]) {
            '\\' => {
                if (i + 1 == line.len) return line;
                i += 2;
                first_space = null;
            },
            ' ' => {
                if (first_space == null) first_space = i;
                i += 1;
            },
            else => {
                first_space = null;
                i += 1;
            },
        }
    }
    return line[0 .. first_space orelse line.len];
}

test "later rules, negation, anchors and directory-only patterns" {
    var ignore = Ignore.init(std.testing.allocator);
    defer ignore.deinit();
    try ignore.addFile("# comment\n\n*.zig\n!src/main.zig\n/cache/\nlogs/\n!\n/\n", "");
    try std.testing.expect(ignore.isIgnored("src/lib.zig", false));
    try std.testing.expect(!ignore.isIgnored("src/main.zig", false));
    try std.testing.expect(ignore.isIgnored("cache", true));
    try std.testing.expect(!ignore.isIgnored("cache", false));
    try std.testing.expect(!ignore.isIgnored("src/cache", true));
    try std.testing.expect(ignore.isIgnored("src/logs", true));
    try std.testing.expect(!ignore.isIgnored("src/logs", false));
    try ignore.addFile("src/main.zig\n", ".");
    try std.testing.expect(ignore.isIgnored("./src/main.zig", false));
}

test "nested scopes and checkpoints restore outer rules" {
    var ignore = Ignore.init(std.testing.allocator);
    defer ignore.deinit();
    try ignore.addFile("*.tmp\n", "");
    const root = ignore.checkpoint();
    try ignore.addFile("!keep.tmp\n/local.tmp\n", "./src/");
    try std.testing.expect(!ignore.isIgnored("src/keep.tmp", false));
    try std.testing.expect(!ignore.isIgnored("src/sub/keep.tmp", false));
    try std.testing.expect(ignore.isIgnored("other/keep.tmp", false));
    try std.testing.expect(ignore.isIgnored("src2/keep.tmp", false));
    try std.testing.expect(ignore.isIgnored("src/local.tmp", false));
    const nested = ignore.checkpoint();
    try ignore.addFile("keep.tmp\n", "src/sub");
    try std.testing.expect(ignore.isIgnored("src/sub/keep.tmp", false));
    ignore.restore(nested);
    try std.testing.expect(!ignore.isIgnored("src/sub/keep.tmp", false));
    ignore.restore(root);
    try std.testing.expect(ignore.isIgnored("src/keep.tmp", false));
    ignore.restore(0);
    try std.testing.expect(!ignore.isIgnored("src/local.tmp", false));
}

test "addFile retains copied content and base and rolls back errors" {
    var ignore = Ignore.init(std.testing.allocator);
    defer ignore.deinit();
    var contents = [_]u8{ '*', '.', 'x' };
    var base = [_]u8{ 's', 'r', 'c' };
    try ignore.addFile(&contents, &base);
    @memset(&contents, 'z');
    @memset(&base, 'z');
    try std.testing.expect(ignore.isIgnored("src/a.x", false));
    try std.testing.expect(!ignore.isIgnored("zzz/a.x", false));
    const position = ignore.checkpoint();
    try std.testing.expectError(error.InvalidPattern, ignore.addFile("*.tmp\n[z-a]\n", ""));
    try std.testing.expectEqual(position, ignore.checkpoint());
    try std.testing.expect(!ignore.isIgnored("a.tmp", false));
    try ignore.addFile("# no rules\n", "src/sub");
    ignore.restore(position);
    try std.testing.expect(ignore.isIgnored("src/a.x", false));
}

test "recursive stars and slash-containing patterns are scope-relative" {
    var ignore = Ignore.init(std.testing.allocator);
    defer ignore.deinit();
    try ignore.addFile("a/**/b\nfoo/**\nsrc/*.rs\n**/obj/\n", "");
    try std.testing.expect(ignore.isIgnored("a/b", false));
    try std.testing.expect(ignore.isIgnored("a/x/y/b", false));
    try std.testing.expect(!ignore.isIgnored("x/a/b", false));
    try std.testing.expect(!ignore.isIgnored("foo", true));
    try std.testing.expect(ignore.isIgnored("foo/x/y", false));
    try std.testing.expect(ignore.isIgnored("src/main.rs", false));
    try std.testing.expect(!ignore.isIgnored("src/nested/main.rs", false));
    try std.testing.expect(ignore.isIgnored("x/obj", true));
    try std.testing.expect(!ignore.isIgnored("x/obj", false));
}

test "comments, escaped markers, whitespace, CRLF and literal open class" {
    var ignore = Ignore.init(std.testing.allocator);
    defer ignore.deinit();
    try ignore.addFile("\xef\xbb\xbf# comment\r\n\\#name\r\n\\!name\nplain   \nspace\\   \n node\ncache\\/ \n[open\n", "");
    try std.testing.expect(ignore.isIgnored("#name", false));
    try std.testing.expect(ignore.isIgnored("!name", false));
    try std.testing.expect(ignore.isIgnored("plain", false));
    try std.testing.expect(!ignore.isIgnored("plain ", false));
    try std.testing.expect(ignore.isIgnored("space ", false));
    try std.testing.expect(!ignore.isIgnored("space", false));
    try std.testing.expect(!ignore.isIgnored("space  ", false));
    try std.testing.expect(ignore.isIgnored(" node", false));
    try std.testing.expect(!ignore.isIgnored("node", false));
    try std.testing.expect(ignore.isIgnored("cache", true));
    try std.testing.expect(ignore.isIgnored("[open", false));
}

test "negated descendants depend on pruning their ignored parent" {
    var ignore = Ignore.init(std.testing.allocator);
    defer ignore.deinit();
    try ignore.addFile("build/\n!build/keep.txt\n", "");
    try std.testing.expect(ignore.isIgnored("build", true));
    // The walker must never reach this entry because `build` is ignored.
    try std.testing.expect(!ignore.isIgnored("build/keep.txt", false));
    try ignore.addFile("!build/\n", "");
    try std.testing.expect(!ignore.isIgnored("build", true));
    try std.testing.expect(!ignore.isIgnored("build/keep.txt", false));
}
