//! Scoped .gitignore/.ignore rules. Call `isIgnored` for each entry before
//! descending into directories, and restore the checkpoint when leaving a
//! directory. Clone the current scope for independent directory tasks. Matching
//! does not inspect ancestors or read the filesystem.
const std = @import("std");
const glob = @import("glob.zig");

/// Ignore-file origins. `explicit` means --ignore-file, whose priority is
/// lower than Git global files; command-line -g overrides belong to the walker.
pub const Source = enum {
    git_global,
    git_exclude,
    gitignore,
    ignore,
    custom,
    explicit,

    pub fn isGit(self: Source) bool {
        return switch (self) {
            .git_global, .git_exclude, .gitignore => true,
            .ignore, .custom, .explicit => false,
        };
    }
};

/// A whitelist is distinct from no matching rule, so the walker can let an
/// explicitly included hidden entry through its default hidden-file filter.
pub const Decision = enum { none, ignore, whitelist };

pub const InvalidLine = struct {
    /// One-based line number in the supplied file contents.
    line: usize,
    err: anyerror,
};

/// Owned diagnostics from a partial addition. Rule storage remains owned by
/// Ignore; this report can be freed independently of checkpoints/restoration.
pub const AddReport = struct {
    allocator: std.mem.Allocator,
    invalid_lines: std.ArrayList(InvalidLine) = .empty,

    pub fn deinit(self: *AddReport) void {
        self.invalid_lines.deinit(self.allocator);
        self.* = undefined;
    }
};

/// Immutable literal index shared by snapshots. It covers rules
/// `[0, base_rule_count)` of the owning Ignore; later rules live in the
/// instance's local map. Cloning therefore retains a snapshot instead of
/// re-hashing every literal rule.
const BaseIndex = struct {
    allocator: std.mem.Allocator,
    references: std.atomic.Value(usize) = .init(1),
    map: std.StringHashMapUnmanaged(std.ArrayListUnmanaged(u32)) = .empty,

    fn create(allocator: std.mem.Allocator, map: std.StringHashMapUnmanaged(std.ArrayListUnmanaged(u32))) !*BaseIndex {
        const base = try allocator.create(BaseIndex);
        base.* = .{ .allocator = allocator, .map = map };
        return base;
    }
    fn retain(self: *BaseIndex) void {
        const before = self.references.fetchAdd(1, .monotonic);
        std.debug.assert(before != 0 and before != std.math.maxInt(usize));
    }
    fn release(self: *BaseIndex) void {
        const before = self.references.fetchSub(1, .acq_rel);
        std.debug.assert(before != 0);
        if (before != 1) return;
        var values = self.map.valueIterator();
        while (values.next()) |list| list.deinit(self.allocator);
        self.map.deinit(self.allocator);
        self.allocator.destroy(self);
    }
};

/// Reference-counted ignore snapshot. Directory tasks share one snapshot
/// until a mutation (adding rules or rewinding a scope) requires a private
/// copy. Cloning is therefore O(1) for leaf directories.
pub const Shared = struct {
    allocator: std.mem.Allocator,
    references: std.atomic.Value(usize) = .init(1),
    value: Ignore,

    pub fn create(allocator: std.mem.Allocator, value: Ignore) !*Shared {
        const shared = try allocator.create(Shared);
        shared.* = .{ .allocator = allocator, .value = value };
        return shared;
    }

    pub fn retain(self: *Shared) void {
        const before = self.references.fetchAdd(1, .monotonic);
        std.debug.assert(before != 0 and before != std.math.maxInt(usize));
    }

    pub fn release(self: *Shared) void {
        const before = self.references.fetchSub(1, .acq_rel);
        std.debug.assert(before != 0);
        if (before != 1) return;
        self.value.deinit();
        self.allocator.destroy(self);
    }

    /// Return a handle this caller may mutate. A shared value is copied first;
    /// the caller must replace its pointer with the returned handle.
    pub fn unique(self: *Shared, allocator: std.mem.Allocator) !*Shared {
        if (self.references.load(.acquire) == 1) return self;
        var copy = try self.value.clone(allocator);
        errdefer copy.deinit();
        const created = try allocator.create(Shared);
        created.* = .{ .allocator = allocator, .value = copy };
        self.release();
        return created;
    }
};

pub const Ignore = struct {
    allocator: std.mem.Allocator,
    ignore_file_case_insensitive: bool = false,
    files: std.ArrayList(File) = .empty,
    rules: std.ArrayList(Rule) = .empty,
    /// Literal basename rules indexed by pattern, so rule-dense trees do not
    /// compare every rule against every entry. Values keep every index (a name
    /// may be redefined by a deeper scope); matching merges them with the
    /// remaining rules in descending index order.
    literal_index: std.StringHashMapUnmanaged(std.ArrayListUnmanaged(u32)) = .empty,
    /// Immutable index for rules `[0, base_rule_count)` shared by clones.
    base_index: ?*BaseIndex = null,
    base_rule_count: usize = 0,

    const File = struct {
        storage: *Storage,
        first_rule: usize,
    };

    /// Rules borrow immutable bytes; each instance owns one reference per file.
    const Storage = struct {
        allocator: std.mem.Allocator,
        references: std.atomic.Value(usize) = .init(1),
        contents: []const u8,
        base: []const u8,

        fn create(allocator: std.mem.Allocator, contents: []const u8, base: []const u8) !*Storage {
            const owned_contents = try allocator.dupe(u8, contents);
            errdefer allocator.free(owned_contents);
            const owned_base = try allocator.dupe(u8, normalize(base));
            errdefer allocator.free(owned_base);
            const storage = try allocator.create(Storage);
            storage.* = .{ .allocator = allocator, .contents = owned_contents, .base = owned_base };
            return storage;
        }

        fn retain(self: *Storage) void {
            const before = self.references.fetchAdd(1, .monotonic);
            std.debug.assert(before != 0 and before != std.math.maxInt(usize));
        }

        fn release(self: *Storage) void {
            const before = self.references.fetchSub(1, .acq_rel);
            std.debug.assert(before != 0);
            if (before != 1) return;
            const allocator = self.allocator;
            allocator.free(self.contents);
            allocator.free(self.base);
            allocator.destroy(self);
        }
    };

    const Rule = struct {
        pattern: []const u8,
        base: []const u8,
        source: Source,
        scope_depth: usize,
        negated: bool,
        directory_only: bool,
        basename_only: bool,
        /// Pattern has no glob metacharacter and no path separator.
        literal_basename: bool = false,
        /// Literal basename rule stored in `literal_index` (case-sensitive).
        literal_indexed: bool = false,
    };

    pub fn init(allocator: std.mem.Allocator) Ignore {
        return .{ .allocator = allocator };
    }

    /// Copy the scope stack and rules while sharing immutable file bytes. Each
    /// instance may add, restore, clone or deinit independently, including on
    /// different threads. Synchronize mutations of the same instance with any
    /// other access. Each storage's original allocator must outlive its snapshots
    /// and support its final free on the thread releasing the last reference.
    pub fn clone(self: *Ignore, allocator: std.mem.Allocator) !Ignore {
        // Never mutate the source: it may be shared with concurrent readers.
        return self.cloneFrom(allocator);
    }

    /// Snapshot without mutating the source. Used where only a `*const`
    /// instance is available; it may build one immutable index copy.
    pub fn cloneFrom(self: *const Ignore, allocator: std.mem.Allocator) !Ignore {
        var snapshot = Ignore.init(allocator);
        var retained: usize = 0;
        errdefer {
            for (snapshot.files.items[0..retained]) |file| file.storage.release();
            snapshot.deinitLiteralIndex();
            snapshot.literal_index.deinit(allocator);
            if (snapshot.base_index) |base| base.release();
            snapshot.rules.deinit(allocator);
            snapshot.files.deinit(allocator);
        }
        try snapshot.files.appendSlice(allocator, self.files.items);
        try snapshot.rules.appendSlice(allocator, self.rules.items);
        // No references are acquired until all fallible work is complete.
        for (snapshot.files.items) |file| file.storage.retain();
        retained = snapshot.files.items.len;
        snapshot.ignore_file_case_insensitive = self.ignore_file_case_insensitive;
        if (self.literal_index.count() != 0) {
            var merged = try self.mergedIndex(allocator);
            errdefer {
                var values = merged.valueIterator();
                while (values.next()) |list| list.deinit(allocator);
                merged.deinit(allocator);
            }
            const base = try BaseIndex.create(allocator, merged);
            snapshot.base_index = base;
            snapshot.base_rule_count = self.rules.items.len;
        } else if (self.base_index) |base| {
            base.retain();
            snapshot.base_index = base;
            snapshot.base_rule_count = self.base_rule_count;
        }
        return snapshot;
    }

    /// Copy base and local literal entries into one map. Keys borrow rule
    /// pattern storage, which the snapshot shares through retained files.
    fn mergedIndex(self: *const Ignore, allocator: std.mem.Allocator) !std.StringHashMapUnmanaged(std.ArrayListUnmanaged(u32)) {
        var merged: std.StringHashMapUnmanaged(std.ArrayListUnmanaged(u32)) = .empty;
        errdefer {
            var values = merged.valueIterator();
            while (values.next()) |list| list.deinit(allocator);
            merged.deinit(allocator);
        }
        if (self.base_index) |base| {
            var base_values = base.map.iterator();
            while (base_values.next()) |entry| {
                var valid = true;
                for (entry.value_ptr.items) |index| {
                    if (index >= self.base_rule_count) {
                        valid = false;
                        break;
                    }
                }
                if (!valid) {
                    var kept: std.ArrayListUnmanaged(u32) = .empty;
                    errdefer kept.deinit(allocator);
                    for (entry.value_ptr.items) |index| {
                        if (index < self.base_rule_count) try kept.append(allocator, index);
                    }
                    if (kept.items.len == 0) {
                        kept.deinit(allocator);
                        continue;
                    }
                    const gop = try merged.getOrPut(allocator, entry.key_ptr.*);
                    gop.value_ptr.* = kept;
                    continue;
                }
                const gop = try merged.getOrPut(allocator, entry.key_ptr.*);
                gop.value_ptr.* = .empty;
                try gop.value_ptr.appendSlice(allocator, entry.value_ptr.items);
            }
        }
        var local_values = self.literal_index.iterator();
        while (local_values.next()) |entry| {
            const gop = try merged.getOrPut(allocator, entry.key_ptr.*);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.appendSlice(allocator, entry.value_ptr.items);
        }
        return merged;
    }

    pub fn deinit(self: *Ignore) void {
        self.restore(0);
        self.deinitLiteralIndex();
        self.literal_index.deinit(self.allocator);
        if (self.base_index) |base| {
            base.release();
            self.base_index = null;
        }
        self.rules.deinit(self.allocator);
        self.files.deinit(self.allocator);
        self.* = undefined;
    }

    fn deinitLiteralIndex(self: *Ignore) void {
        var values = self.literal_index.valueIterator();
        while (values.next()) |list| list.deinit(self.allocator);
        self.literal_index.clearRetainingCapacity();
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
            if (file.first_rule < self.base_rule_count) self.trimBase(file.first_rule);
            self.removeLiteralRules(file.first_rule);
            file.storage.release();
        }
    }

    /// Rewind the shared base below `first_rule` without allocating. Entries
    /// at or above the new limit stay in the shared map until it is released
    /// or merged, but matching ignores them.
    fn trimBase(self: *Ignore, first_rule: usize) void {
        self.base_rule_count = @min(self.base_rule_count, first_rule);
    }

    fn addLiteralRule(self: *Ignore, index: usize, pattern: []const u8) !void {
        const entry = try self.literal_index.getOrPut(self.allocator, pattern);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.append(self.allocator, @intCast(index));
    }

    /// Drop literal-index entries for rules at or after `first_rule`, then
    /// shrink the rule list. Indices were appended in order, so each matching
    /// name list loses its last entry.
    fn removeLiteralRules(self: *Ignore, first_rule: usize) void {
        const limit = @min(first_rule, self.rules.items.len);
        var i = self.rules.items.len;
        while (i > limit) {
            i -= 1;
            const rule = self.rules.items[i];
            if (!rule.literal_indexed) continue;
            if (self.literal_index.getEntry(rule.pattern)) |entry| {
                const list = entry.value_ptr;
                if (list.items.len == 0) {
                    var removed = self.literal_index.fetchRemove(rule.pattern).?;
                    removed.value.deinit(self.allocator);
                } else {
                    std.debug.assert(list.items[list.items.len - 1] == i);
                    _ = list.pop();
                    if (list.items.len == 0) {
                        var removed = self.literal_index.fetchRemove(rule.pattern).?;
                        removed.value.deinit(self.allocator);
                    }
                }
            }
        }
        self.rules.shrinkRetainingCapacity(limit);
    }

    /// Add a conventional .ignore file. Both buffers are copied. Use
    /// `addFileWithSource` to distinguish other ignore-file origins.
    pub fn addFile(self: *Ignore, contents: []const u8, base: []const u8) !void {
        return self.addFileWithSource(contents, base, .ignore);
    }

    /// Copy both arguments and append rules in file order. `base` is the
    /// containing directory, represented consistently with matched paths.
    /// Root-relative and absolute lexical paths are supported. An empty string
    /// or `.` denotes a relative root, while `/` retains an absolute root.
    /// Any error rolls back the entire addition, including source metadata.
    pub fn addFileWithSource(self: *Ignore, contents: []const u8, base: []const u8, source: Source) !void {
        return self.addFileImpl(contents, base, source, null);
    }

    /// Retain valid lines and report invalid glob lines, like ripgrep's file
    /// loader. Allocation failures still roll back this entire addition.
    pub fn addFileWithSourceReport(self: *Ignore, contents: []const u8, base: []const u8, source: Source) !AddReport {
        var report: AddReport = .{ .allocator = self.allocator };
        errdefer report.deinit();
        try self.addFileImpl(contents, base, source, &report);
        return report;
    }

    fn addFileImpl(self: *Ignore, contents: []const u8, base: []const u8, source: Source, report: ?*AddReport) !void {
        const storage = try Storage.create(self.allocator, contents, base);
        errdefer storage.release();
        const first_rule = self.rules.items.len;
        errdefer self.removeLiteralRules(first_rule);

        var lines = std.mem.splitScalar(u8, storage.contents, '\n');
        var first_line = true;
        var line_number: usize = 0;
        while (lines.next()) |raw_line| {
            line_number += 1;
            var line: []const u8 = raw_line;
            if (first_line and std.mem.startsWith(u8, line, "\xef\xbb\xbf")) line = line[3..];
            first_line = false;
            if (std.mem.endsWith(u8, line, "\r")) line = line[0 .. line.len - 1];
            // ripgrep's file reader rejects an invalid UTF-8 physical line
            // before interpreting comments or rules, then continues reading.
            if (!std.unicode.utf8ValidateSlice(line)) {
                if (report) |partial| {
                    try partial.invalid_lines.append(self.allocator, .{ .line = line_number, .err = error.InvalidUtf8 });
                    continue;
                }
                return error.InvalidUtf8;
            }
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
            self.validatePattern(line, source) catch |err| {
                if (report) |partial| {
                    try partial.invalid_lines.append(self.allocator, .{ .line = line_number, .err = err });
                    continue;
                }
                return err;
            };
            try self.rules.append(self.allocator, .{
                .pattern = line,
                .base = storage.base,
                .source = source,
                .scope_depth = scopeDepth(storage.base),
                .negated = negated,
                .directory_only = directory_only,
                .basename_only = !anchored and std.mem.indexOfScalar(u8, line, '/') == null,
                .literal_basename = !anchored and std.mem.indexOfScalar(u8, line, '/') == null and
                    std.mem.indexOfAny(u8, line, "\\*?[]{}") == null,
                .literal_indexed = !anchored and std.mem.indexOfScalar(u8, line, '/') == null and
                    std.mem.indexOfAny(u8, line, "\\*?[]{}") == null and
                    !self.sourceCaseInsensitive(source),
            });
            const rule_index = self.rules.items.len - 1;
            if (self.rules.items[rule_index].literal_indexed) try self.addLiteralRule(rule_index, line);
        }
        try self.files.append(self.allocator, .{
            .storage = storage,
            .first_rule = first_rule,
        });
    }

    fn sourceCaseInsensitive(self: *const Ignore, source: Source) bool {
        return switch (source) {
            .explicit => false,
            .git_global, .git_exclude, .gitignore, .ignore, .custom => self.ignore_file_case_insensitive,
        };
    }

    fn validatePattern(self: *const Ignore, pattern: []const u8, source: Source) !void {
        if (comptime @hasDecl(glob, "validateOptions")) {
            return glob.validateOptions(pattern, .{
                .case_insensitive = self.sourceCaseInsensitive(source),
                .allow_unclosed_class = true,
            });
        }
        return glob.validate(pattern);
    }

    /// Match without a repository barrier. Priority is source first, deeper
    /// scope second, and later file/line third. No matching allocation occurs.
    pub fn matched(self: *const Ignore, path: []const u8, is_dir: bool) Decision {
        return self.matchedImpl(path, is_dir, null, false);
    }

    /// Match with the nearest repository's lexical root. Null disables Git
    /// sources. Gitignore/exclude rules above this root are excluded; global
    /// rules remain eligible for entries inside the repository, even when
    /// their own scope base is an ancestor. Non-Git sources always participate.
    pub fn matchedWithGit(self: *const Ignore, path: []const u8, is_dir: bool, git_base: ?[]const u8) Decision {
        return self.matchedImpl(path, is_dir, if (git_base) |base| normalize(base) else null, true);
    }

    /// A child whitelist does not make an ignored parent traversable. The
    /// caller must prune ignored directories before encountering their children.
    pub fn isIgnored(self: *const Ignore, path: []const u8, is_dir: bool) bool {
        return self.matched(path, is_dir) == .ignore;
    }

    fn matchedImpl(self: *const Ignore, raw_path: []const u8, is_dir: bool, git_base: ?[]const u8, filter_git: bool) Decision {
        const path = normalize(raw_path);
        if (path.len == 0) return .none;
        var best: ?Rule = null;
        var decision: Decision = .none;
        const basename = if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| path[slash + 1 ..] else path;
        const use_index = !self.ignore_file_case_insensitive;
        const literal_list: ?[]const u32 = if (use_index)
            (if (self.literal_index.get(basename)) |list| list.items else null)
        else
            null;
        const base_list: ?[]const u32 = if (use_index and self.base_index != null)
            (if (self.base_index.?.map.get(basename)) |list| list.items else null)
        else
            null;
        var literal_cursor: usize = if (literal_list) |list| list.len else 0;
        var base_cursor: usize = if (base_list) |list| list.len else 0;
        while (base_cursor > 0 and base_list.?[base_cursor - 1] >= self.base_rule_count) base_cursor -= 1;
        var rule_cursor = self.rules.items.len;
        while (true) {
            while (rule_cursor > 0 and use_index and self.rules.items[rule_cursor - 1].literal_indexed) rule_cursor -= 1;
            const rule_head: ?usize = if (rule_cursor > 0) rule_cursor - 1 else null;
            var index: ?usize = rule_head;
            if (literal_cursor > 0) {
                const literal_index = literal_list.?[literal_cursor - 1];
                if (index == null or literal_index > index.?) index = literal_index;
            }
            if (base_cursor > 0) {
                const base_index = base_list.?[base_cursor - 1];
                if (index == null or base_index > index.?) index = base_index;
            }
            const current = index orelse break;
            if (rule_head) |r| {
                if (current == r) rule_cursor = r;
            }
            if (literal_cursor > 0 and current == literal_list.?[literal_cursor - 1]) literal_cursor -= 1;
            if (base_cursor > 0 and current == base_list.?[base_cursor - 1]) base_cursor -= 1;
            const rule = self.rules.items[current];
            if (rule.directory_only and !is_dir) continue;
            if (filter_git and rule.source.isGit()) {
                const root = git_base orelse continue;
                if (!contains(root, path)) continue;
                if (rule.source != .git_global and !contains(root, rule.base)) continue;
            }
            if (best) |previous| {
                if (sourcePriority(rule.source) < sourcePriority(previous.source)) continue;
                if (rule.source == previous.source and rule.scope_depth <= previous.scope_depth) continue;
            }
            var candidate = relativeTo(path, rule.base) orelse switch (rule.source) {
                // ripgrep's global/explicit matchers are rooted at cwd, but
                // still match complete paths when a search root is outside it.
                .git_global, .explicit => path,
                .gitignore, .git_exclude, .ignore, .custom => continue,
            };
            if (rule.basename_only) {
                if (std.mem.lastIndexOfScalar(u8, candidate, '/')) |slash| candidate = candidate[slash + 1 ..];
            }
            const matches = if (rule.literal_indexed)
                std.mem.eql(u8, rule.pattern, candidate)
            else if (comptime @hasDecl(glob, "matchesWithOptions"))
                glob.matchesWithOptions(rule.pattern, candidate, .{
                    .case_insensitive = self.sourceCaseInsensitive(rule.source),
                    .allow_unclosed_class = true,
                }) catch false
            else
                glob.matches(rule.pattern, candidate);
            if (matches) {
                best = rule;
                decision = if (rule.negated) .whitelist else .ignore;
            }
        }
        return decision;
    }
};

fn normalize(raw_path: []const u8) []const u8 {
    var path = raw_path;
    while (std.mem.startsWith(u8, path, "./")) path = path[2..];
    while (path.len > 1 and std.mem.endsWith(u8, path, "/")) path = path[0 .. path.len - 1];
    if (std.mem.eql(u8, path, ".")) return "";
    return path;
}

fn sourcePriority(source: Source) u8 {
    return switch (source) {
        .explicit => 0,
        .git_global => 1,
        .git_exclude => 2,
        .gitignore => 3,
        .ignore => 4,
        .custom => 5,
    };
}

fn scopeDepth(base: []const u8) usize {
    var depth: usize = 0;
    var in_component = false;
    for (base) |byte| {
        if (byte == '/') {
            in_component = false;
        } else if (!in_component) {
            depth += 1;
            in_component = true;
        }
    }
    return depth;
}

fn relativeTo(path: []const u8, base: []const u8) ?[]const u8 {
    if (base.len == 0) return path;
    if (std.mem.eql(u8, base, "/")) {
        if (path.len <= 1 or path[0] != '/') return null;
        return path[1..];
    }
    if (path.len <= base.len or !std.mem.startsWith(u8, path, base) or path[base.len] != '/') return null;
    return path[base.len + 1 ..];
}

fn contains(base: []const u8, path: []const u8) bool {
    return std.mem.eql(u8, base, path) or relativeTo(path, base) != null;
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

test "ignore source priority outranks scope depth and insertion order" {
    var ignore = Ignore.init(std.testing.allocator);
    defer ignore.deinit();
    try ignore.addFileWithSource("*.tmp\n", "/repo", .ignore);
    try ignore.addFileWithSource("!*.tmp\n", "/repo/src/deep", .gitignore);
    try std.testing.expectEqual(Decision.ignore, ignore.matched("/repo/src/deep/a.tmp", false));
    try ignore.addFileWithSource("!*.tmp\n", "/repo", .custom);
    try ignore.addFileWithSource("*.tmp\n", "/repo/src/deep", .explicit);
    try std.testing.expectEqual(Decision.whitelist, ignore.matched("/repo/src/deep/a.tmp", false));

    const sources = [_]Source{ .explicit, .git_global, .git_exclude, .gitignore, .ignore, .custom };
    for (sources[0 .. sources.len - 1], sources[1..]) |lower, higher| {
        var pair = Ignore.init(std.testing.allocator);
        defer pair.deinit();
        // Insert lower priority last and closer to the candidate.
        try pair.addFileWithSource("!entry\n", "/repo", higher);
        try pair.addFileWithSource("entry\n", "/repo/src", lower);
        try std.testing.expectEqual(Decision.whitelist, pair.matched("/repo/src/entry", false));
    }
}

test "same-source depth outranks later outer files and same-base later lines win" {
    var ignore = Ignore.init(std.testing.allocator);
    defer ignore.deinit();
    try ignore.addFileWithSource("!keep.tmp\n", "/repo/src", .ignore);
    try ignore.addFileWithSource("*.tmp\n", "/repo", .ignore);
    try std.testing.expectEqual(Decision.whitelist, ignore.matched("/repo/src/keep.tmp", false));
    try std.testing.expectEqual(Decision.ignore, ignore.matched("/repo/keep.tmp", false));
    const position = ignore.checkpoint();
    try ignore.addFileWithSource("keep.tmp\n!keep.tmp\nkeep.tmp\n", "/repo/src", .ignore);
    try std.testing.expectEqual(Decision.ignore, ignore.matched("/repo/src/keep.tmp", false));
    ignore.restore(position);
    try std.testing.expectEqual(Decision.whitelist, ignore.matched("/repo/src/keep.tmp", false));
}

test "tri-state decisions distinguish hidden whitelists and unmatched entries" {
    var ignore = Ignore.init(std.testing.allocator);
    defer ignore.deinit();
    try ignore.addFileWithSource("!.hidden\n!.private/\n", "/repo", .ignore);
    try std.testing.expectEqual(Decision.none, ignore.matched("/repo/.other", false));
    try std.testing.expectEqual(Decision.whitelist, ignore.matched("/repo/.hidden", false));
    try std.testing.expectEqual(Decision.whitelist, ignore.matched("/repo/.private", true));
    try std.testing.expectEqual(Decision.none, ignore.matched("/repo/.private", false));
    try std.testing.expect(!ignore.isIgnored("/repo/.hidden", false));
    try ignore.addFileWithSource(".hidden\n", "/repo", .custom);
    try std.testing.expectEqual(Decision.ignore, ignore.matched("/repo/.hidden", false));
}

test "nearest Git root limits Git sources but preserves non-Git and global rules" {
    var ignore = Ignore.init(std.testing.allocator);
    defer ignore.deinit();
    try ignore.addFileWithSource("outer.tmp\n", "/repo", .gitignore);
    try ignore.addFileWithSource("inner.tmp\n", "/repo/sub", .gitignore);
    try ignore.addFileWithSource("outer.exclude\n", "/repo", .git_exclude);
    try ignore.addFileWithSource("inner.exclude\n", "/repo/sub", .git_exclude);
    try ignore.addFileWithSource("global.tmp\n", "/", .git_global);
    try ignore.addFileWithSource("non-git.tmp\n", "/repo", .ignore);
    try ignore.addFileWithSource("explicit.tmp\n", "/repo", .explicit);
    try std.testing.expectEqual(Decision.ignore, ignore.matched("/repo/sub/outer.tmp", false));
    try std.testing.expectEqual(Decision.none, ignore.matchedWithGit("/repo/sub/outer.tmp", false, "/repo/sub"));
    try std.testing.expectEqual(Decision.ignore, ignore.matchedWithGit("/repo/sub/inner.tmp", false, "/repo/sub"));
    try std.testing.expectEqual(Decision.none, ignore.matchedWithGit("/repo/sub/outer.exclude", false, "/repo/sub"));
    try std.testing.expectEqual(Decision.ignore, ignore.matchedWithGit("/repo/sub/inner.exclude", false, "/repo/sub"));
    try std.testing.expectEqual(Decision.ignore, ignore.matchedWithGit("/repo/sub/global.tmp", false, "/repo/sub"));
    try std.testing.expectEqual(Decision.none, ignore.matchedWithGit("/other/global.tmp", false, "/repo/sub"));
    try std.testing.expectEqual(Decision.none, ignore.matchedWithGit("/repo/sub/global.tmp", false, null));
    try std.testing.expectEqual(Decision.none, ignore.matchedWithGit("/repo/sub/inner.tmp", false, null));
    try std.testing.expectEqual(Decision.ignore, ignore.matchedWithGit("/repo/sub/non-git.tmp", false, null));
    try std.testing.expectEqual(Decision.ignore, ignore.matchedWithGit("/repo/sub/explicit.tmp", false, null));
    try std.testing.expectEqual(Decision.ignore, ignore.matchedWithGit("/repo/sub/outer.tmp", false, "/repo"));
    try std.testing.expectEqual(Decision.none, ignore.matchedWithGit("/repo/sub/inner.tmp", false, "/repos"));
}

test "absolute slash root retains its scope and anchors" {
    var ignore = Ignore.init(std.testing.allocator);
    defer ignore.deinit();
    try ignore.addFileWithSource("/etc/secret\n/cache/\n*.tmp\n", "/", .ignore);
    try std.testing.expectEqual(Decision.ignore, ignore.matched("/etc/secret", false));
    try std.testing.expectEqual(Decision.none, ignore.matched("/deep/etc/secret", false));
    try std.testing.expectEqual(Decision.ignore, ignore.matched("/cache/", true));
    try std.testing.expectEqual(Decision.none, ignore.matched("/deep/cache", true));
    try std.testing.expectEqual(Decision.ignore, ignore.matched("/a/b.tmp", false));
    try std.testing.expectEqual(Decision.none, ignore.matched("etc/secret", false));
    try std.testing.expectEqual(Decision.none, ignore.matched("/", true));
}

test "global and explicit basename rules apply outside their lexical matcher base" {
    var ignore = Ignore.init(std.testing.allocator);
    defer ignore.deinit();
    try ignore.addFileWithSource("*.tmp\n/cwd-only\n", "/cwd", .git_global);
    try ignore.addFileWithSource("*.log\n/cwd-only-explicit\n", "/cwd", .explicit);
    try ignore.addFileWithSource("*.local\n", "/cwd", .ignore);
    try std.testing.expectEqual(Decision.ignore, ignore.matchedWithGit("/outside/repo/a.tmp", false, "/outside/repo"));
    try std.testing.expectEqual(Decision.ignore, ignore.matchedWithGit("/outside/repo/a.log", false, null));
    try std.testing.expectEqual(Decision.none, ignore.matched("/outside/repo/a.local", false));
    try std.testing.expectEqual(Decision.none, ignore.matched("/outside/repo/cwd-only", false));
    try std.testing.expectEqual(Decision.none, ignore.matched("/outside/repo/cwd-only-explicit", false));
    try std.testing.expectEqual(Decision.ignore, ignore.matched("/cwd/cwd-only", false));
    try std.testing.expectEqual(Decision.ignore, ignore.matched("/cwd/cwd-only-explicit", false));
}

test "ignore-file case-insensitive matching preserves literal and range semantics" {
    var ignore = Ignore.init(std.testing.allocator);
    defer ignore.deinit();
    ignore.ignore_file_case_insensitive = true;
    try ignore.addFileWithSource("*.TMP\n/[a-c].LOG\n!keep.tmp\n", "/repo", .ignore);
    try std.testing.expectEqual(Decision.ignore, ignore.matched("/repo/FILE.tmp", false));
    try std.testing.expectEqual(Decision.ignore, ignore.matched("/repo/B.log", false));
    try std.testing.expectEqual(Decision.whitelist, ignore.matched("/repo/KEEP.TMP", false));
}

test "ignore-file case flag applies to global and local sources while explicit remains sensitive" {
    const sources = [_]Source{ .git_global, .explicit, .git_exclude, .gitignore, .ignore, .custom };
    for (sources) |source| {
        var ignore = Ignore.init(std.testing.allocator);
        defer ignore.deinit();
        ignore.ignore_file_case_insensitive = true;
        var report = try ignore.addFileWithSourceReport("CustomCase.TXT\n", "/repo", source);
        defer report.deinit();
        try std.testing.expectEqual(@as(usize, 0), report.invalid_lines.items.len);
        try std.testing.expectEqual(Decision.ignore, ignore.matched("/repo/CustomCase.TXT", false));
        const folded: Decision = if (source == .explicit) .none else .ignore;
        try std.testing.expectEqual(folded, ignore.matched("/repo/customcase.txt", false));
    }
}

fn sourceAllocationScenario(allocator: std.mem.Allocator) !void {
    var ignore = Ignore.init(allocator);
    defer ignore.deinit();
    try ignore.addFileWithSource("*.tmp\n", "/repo", .gitignore);
    const position = ignore.checkpoint();
    ignore.addFileWithSource("!keep.tmp\n", "/repo/src", .custom) catch |err| {
        try std.testing.expectEqual(position, ignore.checkpoint());
        try std.testing.expectEqual(Decision.ignore, ignore.matched("/repo/src/keep.tmp", false));
        return err;
    };
    try std.testing.expectEqual(Decision.whitelist, ignore.matched("/repo/src/keep.tmp", false));
    ignore.restore(position);
    try std.testing.expectEqual(Decision.ignore, ignore.matched("/repo/src/keep.tmp", false));
    try ignore.addFileWithSource("# empty file is still owned\n", "/", .explicit);
    ignore.restore(0);
    try std.testing.expectEqual(Decision.none, ignore.matched("/repo/src/keep.tmp", false));
}

test "source additions and checkpoints clean up on every allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, sourceAllocationScenario, .{});
    var ignore = Ignore.init(std.testing.allocator);
    defer ignore.deinit();
    try ignore.addFileWithSource("entry\n", "/repo", .git_global);
    const position = ignore.checkpoint();
    try std.testing.expectError(error.InvalidPattern, ignore.addFileWithSource("!entry\n[z-a]\n", "/repo", .custom));
    try std.testing.expectEqual(position, ignore.checkpoint());
    try std.testing.expectEqual(Decision.ignore, ignore.matched("/repo/entry", false));
}

fn partialAllocationScenario(allocator: std.mem.Allocator) !void {
    var ignore = Ignore.init(allocator);
    defer ignore.deinit();
    try ignore.addFileWithSource("entry\n", "/repo", .git_global);
    const position = ignore.checkpoint();
    var report = ignore.addFileWithSourceReport("!entry\n[z-a]\n\xff\nvalid\n", "/repo", .custom) catch |err| {
        try std.testing.expectEqual(position, ignore.checkpoint());
        try std.testing.expectEqual(Decision.ignore, ignore.matched("/repo/entry", false));
        try std.testing.expectEqual(Decision.none, ignore.matched("/repo/valid", false));
        return err;
    };
    defer report.deinit();
    try std.testing.expectEqual(@as(usize, 2), report.invalid_lines.items.len);
    try std.testing.expectEqual(@as(usize, 2), report.invalid_lines.items[0].line);
    try std.testing.expectEqual(error.InvalidPattern, report.invalid_lines.items[0].err);
    try std.testing.expectEqual(@as(usize, 3), report.invalid_lines.items[1].line);
    try std.testing.expectEqual(error.InvalidUtf8, report.invalid_lines.items[1].err);
    try std.testing.expectEqual(Decision.whitelist, ignore.matched("/repo/entry", false));
    try std.testing.expectEqual(Decision.ignore, ignore.matched("/repo/valid", false));
    ignore.restore(position);
    try std.testing.expectEqual(Decision.ignore, ignore.matched("/repo/entry", false));
}

test "partial additions retain valid rules and report invalid lines with atomic allocation cleanup" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, partialAllocationScenario, .{});
    var ignore = Ignore.init(std.testing.allocator);
    defer ignore.deinit();
    var report = try ignore.addFileWithSourceReport("# comment\n*.tmp\n[z-a]\n!keep.tmp\nbad\\\n", "/repo", .ignore);
    defer report.deinit();
    try std.testing.expectEqual(@as(usize, 2), report.invalid_lines.items.len);
    try std.testing.expectEqual(@as(usize, 3), report.invalid_lines.items[0].line);
    try std.testing.expectEqual(@as(usize, 5), report.invalid_lines.items[1].line);
    try std.testing.expectEqual(Decision.ignore, ignore.matched("/repo/a.tmp", false));
    try std.testing.expectEqual(Decision.whitelist, ignore.matched("/repo/keep.tmp", false));
}

test "partial invalid UTF-8 lines preserve later rules and report physical line numbers" {
    var ignore = Ignore.init(std.testing.allocator);
    defer ignore.deinit();
    var report = try ignore.addFileWithSourceReport("\xef\xbb\xbfbefore\r\n\xff\xfe\r\nafter\r\n*.tmp\n# bad \xff\nlast\n", "/repo", .ignore);
    defer report.deinit();
    try std.testing.expectEqual(@as(usize, 2), report.invalid_lines.items.len);
    try std.testing.expectEqual(@as(usize, 2), report.invalid_lines.items[0].line);
    try std.testing.expectEqual(@as(usize, 5), report.invalid_lines.items[1].line);
    for (report.invalid_lines.items) |invalid| try std.testing.expectEqual(error.InvalidUtf8, invalid.err);
    try std.testing.expectEqual(Decision.ignore, ignore.matched("/repo/before", false));
    try std.testing.expectEqual(Decision.ignore, ignore.matched("/repo/after", false));
    try std.testing.expectEqual(Decision.ignore, ignore.matched("/repo/last", false));
    // Filesystem candidates remain opaque bytes; only rule lines are decoded.
    try std.testing.expectEqual(Decision.ignore, ignore.matched("/repo/\xff.tmp", false));
}

test "strict invalid UTF-8 additions roll back rules and source metadata" {
    var ignore = Ignore.init(std.testing.allocator);
    defer ignore.deinit();
    try ignore.addFileWithSource("entry\n", "/repo", .git_global);
    const position = ignore.checkpoint();
    try std.testing.expectError(error.InvalidUtf8, ignore.addFileWithSource("!entry\n\xff\nlater\n", "/repo", .custom));
    try std.testing.expectEqual(position, ignore.checkpoint());
    try std.testing.expectEqual(Decision.ignore, ignore.matched("/repo/entry", false));
    try std.testing.expectEqual(Decision.none, ignore.matched("/repo/later", false));
    try std.testing.expectError(error.InvalidUtf8, ignore.addFile("valid\n\xff\n", "/repo"));
    try std.testing.expectEqual(position, ignore.checkpoint());
    try std.testing.expectEqual(Decision.none, ignore.matched("/repo/valid", false));
}

test "empty snapshots need no allocation and empty-file snapshots retain storage" {
    var parent = Ignore.init(std.testing.allocator);
    defer parent.deinit();
    var empty = try parent.clone(std.testing.failing_allocator);
    defer empty.deinit();
    try std.testing.expectEqual(@as(usize, 0), empty.checkpoint());
    try parent.addFile("# no rules\n", "/repo");
    var snapshot = try parent.clone(std.testing.allocator);
    defer snapshot.deinit();
    parent.restore(0);
    try std.testing.expectEqual(@as(usize, 1), snapshot.checkpoint());
    try std.testing.expectEqual(@as(usize, 1), snapshot.files.items[0].storage.references.load(.monotonic));
    try std.testing.expectEqual(Decision.none, snapshot.matched("/repo/a.tmp", false));
    try snapshot.addFile("*.tmp\n", "/repo");
    try std.testing.expectEqual(Decision.ignore, snapshot.matched("/repo/a.tmp", false));
    snapshot.restore(1);
    try std.testing.expectEqual(Decision.none, snapshot.matched("/repo/a.tmp", false));
}

test "snapshots preserve priority and case options with independent scope stacks" {
    var parent = Ignore.init(std.testing.allocator);
    var parent_live = true;
    defer if (parent_live) parent.deinit();
    parent.ignore_file_case_insensitive = true;
    try parent.addFileWithSource("*.TMP\n!keep.tmp\n", "/repo", .ignore);
    try parent.addFileWithSource("!force.tmp\n", "/repo/src/deep", .gitignore);
    try parent.addFileWithSource("force.tmp\n", "/repo/src", .custom);
    try parent.addFile("# no rules\n", "/repo/src/deep");
    var left = try parent.clone(std.testing.allocator);
    defer left.deinit();
    var right = try parent.clone(std.testing.allocator);
    defer right.deinit();
    const position = left.checkpoint();
    try std.testing.expectEqual(parent.checkpoint(), position);
    try std.testing.expect(left.files.items.ptr != parent.files.items.ptr);
    try std.testing.expect(left.rules.items.ptr != parent.rules.items.ptr);
    try std.testing.expect(left.files.items.ptr != right.files.items.ptr);
    try std.testing.expect(left.rules.items.ptr != right.rules.items.ptr);
    for (parent.files.items, left.files.items) |original, copied| {
        try std.testing.expect(original.storage == copied.storage);
        try std.testing.expectEqual(@as(usize, 3), original.storage.references.load(.monotonic));
    }
    try std.testing.expect(parent.rules.items[0].pattern.ptr == left.rules.items[0].pattern.ptr);
    try std.testing.expect(parent.rules.items[0].base.ptr == left.rules.items[0].base.ptr);
    try std.testing.expectEqual(Decision.whitelist, left.matched("/repo/KEEP.TMP", false));
    try std.testing.expectEqual(Decision.ignore, left.matched("/repo/src/deep/FORCE.TMP", false));
    try left.addFileWithSource("!force.tmp\n", "/repo/src/deep", .custom);
    try std.testing.expectEqual(Decision.whitelist, left.matched("/repo/src/deep/FORCE.TMP", false));
    try std.testing.expectEqual(Decision.ignore, parent.matched("/repo/src/deep/FORCE.TMP", false));
    try std.testing.expectEqual(Decision.ignore, right.matched("/repo/src/deep/FORCE.TMP", false));
    left.restore(position);
    try std.testing.expectEqual(Decision.ignore, left.matched("/repo/src/deep/FORCE.TMP", false));
    parent.deinit();
    parent_live = false;
    right.restore(0);
    try std.testing.expectEqual(Decision.none, right.matched("/repo/KEEP.TMP", false));
    try std.testing.expectEqual(Decision.whitelist, left.matched("/repo/KEEP.TMP", false));
    try std.testing.expectEqual(Decision.ignore, left.matched("/repo/src/deep/FORCE.TMP", false));
    for (left.files.items) |file| try std.testing.expectEqual(@as(usize, 1), file.storage.references.load(.monotonic));
}

test "snapshot storage is finally freed by its original allocator after parent deinit" {
    var original = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var copied = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var parent = Ignore.init(original.allocator());
    var parent_live = true;
    defer if (parent_live) parent.deinit();
    try parent.addFile("*.tmp\n", "/repo");
    try parent.addFile("# no rules\n", "/repo/src");
    var retained_bytes: usize = 0;
    for (parent.files.items) |file| {
        retained_bytes += @sizeOf(Ignore.Storage) + file.storage.contents.len + file.storage.base.len;
    }
    var snapshot = try parent.clone(copied.allocator());
    var snapshot_live = true;
    defer if (snapshot_live) snapshot.deinit();
    parent.deinit();
    parent_live = false;
    try std.testing.expectEqual(retained_bytes, original.allocated_bytes - original.freed_bytes);
    try std.testing.expectEqual(Decision.ignore, snapshot.matched("/repo/a.tmp", false));
    const position = snapshot.checkpoint();
    try snapshot.addFile("!keep.tmp\n", "/repo/src");
    try std.testing.expectEqual(Decision.whitelist, snapshot.matched("/repo/src/keep.tmp", false));
    snapshot.restore(position);
    try std.testing.expectEqual(Decision.ignore, snapshot.matched("/repo/src/keep.tmp", false));
    snapshot.deinit();
    snapshot_live = false;
    try std.testing.expect(copied.allocated_bytes > 0);
    try std.testing.expectEqual(original.allocated_bytes, original.freed_bytes);
    try std.testing.expectEqual(copied.allocated_bytes, copied.freed_bytes);
}

fn snapshotAllocationScenario(allocator: std.mem.Allocator) !void {
    var parent = Ignore.init(std.testing.allocator);
    defer parent.deinit();
    try parent.addFile("*.tmp\n", "/repo");
    try parent.addFile("# no rules\n", "/repo/src");
    var snapshot = parent.clone(allocator) catch |err| {
        for (parent.files.items) |file| try std.testing.expectEqual(@as(usize, 1), file.storage.references.load(.monotonic));
        try std.testing.expectEqual(Decision.ignore, parent.matched("/repo/src/a.tmp", false));
        return err;
    };
    defer snapshot.deinit();
    const position = snapshot.checkpoint();
    snapshot.addFile("!keep.tmp\n", "/repo/src") catch |err| {
        try std.testing.expectEqual(position, snapshot.checkpoint());
        try std.testing.expectEqual(Decision.ignore, snapshot.matched("/repo/src/keep.tmp", false));
        for (parent.files.items) |file| try std.testing.expectEqual(@as(usize, 2), file.storage.references.load(.monotonic));
        return err;
    };
    try std.testing.expectEqual(Decision.whitelist, snapshot.matched("/repo/src/keep.tmp", false));
    try std.testing.expectEqual(Decision.ignore, parent.matched("/repo/src/keep.tmp", false));
    snapshot.restore(position);
    snapshot.restore(0);
    for (parent.files.items) |file| try std.testing.expectEqual(@as(usize, 1), file.storage.references.load(.monotonic));
    try std.testing.expectEqual(Decision.ignore, parent.matched("/repo/src/keep.tmp", false));
}

test "snapshot allocations and later additions clean up every allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, snapshotAllocationScenario, .{});
    var parent = Ignore.init(std.testing.allocator);
    defer parent.deinit();
    try parent.addFile("*.tmp\n", "/repo");
    for (0..2) |failure| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = failure });
        try std.testing.expectError(error.OutOfMemory, parent.clone(failing.allocator()));
        try std.testing.expectEqual(@as(usize, 1), parent.files.items[0].storage.references.load(.monotonic));
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        try std.testing.expectEqual(Decision.ignore, parent.matched("/repo/a.tmp", false));
    }
}

const ConcurrentSnapshot = struct {
    ignore: Ignore,
    live: bool = true,
    err: ?anyerror = null,
    completed: usize = 0,

    fn run(self: *ConcurrentSnapshot, start: *std.atomic.Value(bool)) void {
        while (!start.load(.acquire)) std.Thread.yield() catch {};
        defer {
            self.ignore.deinit();
            self.live = false;
        }
        self.exercise() catch |err| {
            self.err = err;
        };
    }

    fn exercise(self: *ConcurrentSnapshot) !void {
        for (0..64) |_| {
            var child = try self.ignore.clone(std.testing.allocator);
            defer child.deinit();
            const position = child.checkpoint();
            try child.addFile("!shared.tmp\n", "/repo/child");
            try std.testing.expectEqual(Decision.whitelist, child.matched("/repo/child/shared.tmp", false));
            try std.testing.expectEqual(Decision.ignore, self.ignore.matched("/repo/child/shared.tmp", false));
            child.restore(position);
            try std.testing.expectEqual(Decision.ignore, child.matched("/repo/child/shared.tmp", false));
            self.completed += 1;
        }
    }
};

test "independent snapshots clone mutate and deinit concurrently" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var parent = Ignore.init(std.testing.allocator);
    var parent_live = true;
    defer if (parent_live) parent.deinit();
    try parent.addFile("*.tmp\n", "/repo");
    try parent.addFile("# no rules\n", "/repo/child");
    var workers: [4]ConcurrentSnapshot = undefined;
    var initialized: usize = 0;
    defer for (workers[0..initialized]) |*worker| {
        if (worker.live) worker.ignore.deinit();
    };
    for (&workers) |*worker| {
        worker.* = .{ .ignore = try parent.clone(std.testing.allocator) };
        initialized += 1;
    }
    var start: std.atomic.Value(bool) = .init(false);
    var threads: [workers.len]std.Thread = undefined;
    var started: usize = 0;
    defer {
        start.store(true, .release);
        for (threads[0..started]) |thread| thread.join();
    }
    for (&workers) |*worker| {
        threads[started] = try std.Thread.spawn(.{}, ConcurrentSnapshot.run, .{ worker, &start });
        started += 1;
    }
    start.store(true, .release);
    parent.deinit();
    parent_live = false;
    for (threads[0..started]) |thread| thread.join();
    started = 0;
    for (&workers) |*worker| {
        if (worker.err) |err| return err;
        try std.testing.expect(!worker.live);
        try std.testing.expectEqual(@as(usize, 64), worker.completed);
    }
}

test "literal basename index preserves precedence negation scopes and checkpoints" {
    var ignore = Ignore.init(std.testing.allocator);
    defer ignore.deinit();
    try ignore.addFile("*.txt\na.txt\n!a.txt\n", "/repo");
    try std.testing.expectEqual(Decision.whitelist, ignore.matched("/repo/a.txt", false));
    try std.testing.expectEqual(Decision.ignore, ignore.matched("/repo/b.txt", false));
    // A deeper scope overrides the parent whitelist; restoring the checkpoint
    // must also restore the literal-index state.
    const checkpoint = ignore.checkpoint();
    try ignore.addFile("a.txt\n", "/repo/child");
    try std.testing.expectEqual(Decision.ignore, ignore.matched("/repo/child/a.txt", false));
    try std.testing.expectEqual(Decision.whitelist, ignore.matched("/repo/a.txt", false));
    ignore.restore(checkpoint);
    try std.testing.expectEqual(Decision.whitelist, ignore.matched("/repo/child/a.txt", false));
    // A clone owns its own index and can add rules independently.
    var snapshot = try ignore.clone(std.testing.allocator);
    defer snapshot.deinit();
    try snapshot.addFile("b.txt\n", "/repo");
    try std.testing.expectEqual(Decision.ignore, snapshot.matched("/repo/b.txt", false));
    try std.testing.expectEqual(Decision.ignore, ignore.matched("/repo/b.txt", false));
    // Case-insensitive sources fall back to the original glob path.
    var folded = Ignore.init(std.testing.allocator);
    defer folded.deinit();
    folded.ignore_file_case_insensitive = true;
    try folded.addFile("A.TXT\n", "/repo");
    try std.testing.expectEqual(Decision.ignore, folded.matched("/repo/a.txt", false));
    try std.testing.expectEqual(Decision.ignore, folded.matched("/repo/A.TXT", false));
    // Directory-only literal rules keep their type constraint through the index.
    var directory = Ignore.init(std.testing.allocator);
    defer directory.deinit();
    try directory.addFile("cache/\n", "/repo");
    try std.testing.expectEqual(Decision.ignore, directory.matched("/repo/cache", true));
    try std.testing.expectEqual(Decision.none, directory.matched("/repo/cache", false));
}
