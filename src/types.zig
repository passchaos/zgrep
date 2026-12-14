//! File type definitions and ordered selections, following ripgrep's ignore
//! crate. Patterns apply to file names; directory traversal is the caller's job.
const std = @import("std");
const properties = @import("icuz").properties;
const glob = @import("glob.zig");
const defaults = @import("filter/default_types.zig");
const glob_options = glob.Options{ .allow_unclosed_class = false };

pub const Error = error{ InvalidDefinition, UnrecognizedFileType, InvalidGlob, OutOfMemory };

const Definition = struct {
    name: []const u8,
    owned_name: bool = false,
    builtin: []const []const u8 = &.{},
    added: std.ArrayList([]u8) = .empty,

    fn deinit(self: *Definition, allocator: std.mem.Allocator) void {
        if (self.owned_name) allocator.free(self.name);
        for (self.added.items) |pattern| allocator.free(pattern);
        self.added.deinit(allocator);
    }

    fn matches(self: Definition, name: []const u8) bool {
        for (self.builtin) |pattern| if (glob.matchesWithOptions(pattern, name, glob_options) catch false) return true;
        for (self.added.items) |pattern| if (glob.matchesWithOptions(pattern, name, glob_options) catch false) return true;
        return false;
    }
};

const Selection = struct { name: []u8, exclude: bool };

pub const Types = struct {
    pub const Decision = enum { none, ignore, whitelist };

    allocator: std.mem.Allocator,
    definitions: std.ArrayList(Definition) = .empty,
    selections: std.ArrayList(Selection) = .empty,
    has_selected: bool = false,

    /// Load the complete reference table, borrowing its static names/globs.
    /// Callers without type options can avoid initializing this library.
    pub fn init(allocator: std.mem.Allocator) Error!Types {
        var self = Types{ .allocator = allocator };
        errdefer self.deinit();
        try self.definitions.ensureTotalCapacity(allocator, defaults.entries.len);
        for (defaults.entries) |entry| {
            self.definitions.appendAssumeCapacity(.{ .name = entry.name, .builtin = entry.globs });
        }
        return self;
    }

    pub fn deinit(self: *Types) void {
        for (self.definitions.items) |*definition| definition.deinit(self.allocator);
        self.definitions.deinit(self.allocator);
        for (self.selections.items) |selection| self.allocator.free(selection.name);
        self.selections.deinit(self.allocator);
        self.* = .{ .allocator = self.allocator };
    }

    /// Add name:glob or name:include:type1,type2. Included globs are copied
    /// immediately; later changes to their source types do not affect them.
    /// Invalid definitions and allocation failures leave definitions unchanged.
    pub fn add(self: *Types, definition: []const u8) Error!void {
        var parts = std.mem.splitScalar(u8, definition, ':');
        const name = parts.next() orelse return error.InvalidDefinition;
        const value = parts.next() orelse return error.InvalidDefinition;
        const includes = parts.next();
        if (parts.next() != null or !validName(name) or value.len == 0) return error.InvalidDefinition;
        if (includes) |names| {
            if (!std.mem.eql(u8, value, "include") or names.len == 0) return error.InvalidDefinition;
            var referenced = std.mem.splitScalar(u8, names, ',');
            while (referenced.next()) |source| {
                if (self.find(source) == null) return error.InvalidDefinition;
            }
        }

        var staged: std.ArrayList([]u8) = .empty;
        defer staged.deinit(self.allocator);
        errdefer for (staged.items) |pattern| self.allocator.free(pattern);
        if (includes) |names| {
            var referenced = std.mem.splitScalar(u8, names, ',');
            while (referenced.next()) |source| {
                const source_definition = self.definitions.items[self.find(source).?];
                const previous_added = staged.items.len;
                for (source_definition.builtin) |pattern| try self.copyPattern(&staged, pattern);
                for (source_definition.added.items) |pattern| try self.copyPattern(&staged, pattern);
                if (std.mem.eql(u8, source, name)) {
                    // Repeated self-includes observe the target's globs added
                    // by earlier includes in this same definition.
                    for (0..previous_added) |index| try self.copyPattern(&staged, staged.items[index]);
                }
            }
        } else {
            try self.copyPattern(&staged, value);
        }

        if (self.find(name)) |index| {
            const target = &self.definitions.items[index];
            try target.added.ensureUnusedCapacity(self.allocator, staged.items.len);
            target.added.appendSliceAssumeCapacity(staged.items);
            staged.items.len = 0;
            std.mem.sort([]u8, target.added.items, {}, patternLessThan);
        } else {
            const owned_name = try self.allocator.dupe(u8, name);
            errdefer self.allocator.free(owned_name);
            try self.definitions.ensureUnusedCapacity(self.allocator, 1);
            std.mem.sort([]u8, staged.items, {}, patternLessThan);
            self.definitions.insertAssumeCapacity(self.lowerBound(name), .{
                .name = owned_name,
                .owned_name = true,
                .added = staged,
            });
            staged = .empty;
        }
    }

    /// Delete a type definition. An unknown name is a successful no-op, and
    /// "all" has no special meaning here. Existing selections remain recorded.
    pub fn clear(self: *Types, name: []const u8) Error!void {
        if (self.find(name)) |index| {
            var removed = self.definitions.orderedRemove(index);
            removed.deinit(self.allocator);
        }
    }

    /// Append a positive or negative selection. "all" expands to the names
    /// currently defined. Unknown names are checked by validateSelections, so
    /// an add after a select can supply the missing definition.
    pub fn select(self: *Types, name: []const u8, exclude: bool) Error!void {
        const previous = self.selections.items.len;
        errdefer {
            for (self.selections.items[previous..]) |selection| self.allocator.free(selection.name);
            self.selections.items.len = previous;
        }
        if (std.mem.eql(u8, name, "all")) {
            try self.selections.ensureUnusedCapacity(self.allocator, self.definitions.items.len);
            for (self.definitions.items) |definition| {
                const copy = try self.allocator.dupe(u8, definition.name);
                self.selections.appendAssumeCapacity(.{ .name = copy, .exclude = exclude });
            }
        } else {
            const copy = try self.allocator.dupe(u8, name);
            errdefer self.allocator.free(copy);
            try self.selections.append(self.allocator, .{ .name = copy, .exclude = exclude });
        }
        if (!exclude and self.selections.items.len != previous) self.has_selected = true;
    }

    /// Call once after applying all type operations in command-line order.
    /// As in ripgrep, only selected types have their glob syntax checked.
    pub fn validateSelections(self: *const Types) Error!void {
        for (self.selections.items) |selection| {
            const definition = self.definitions.items[self.find(selection.name) orelse return error.UnrecognizedFileType];
            for (definition.builtin) |pattern| glob.validateOptions(pattern, glob_options) catch return error.InvalidGlob;
            for (definition.added.items) |pattern| glob.validateOptions(pattern, glob_options) catch return error.InvalidGlob;
        }
    }

    /// After validateSelections succeeds, classify a file without allocating.
    /// The last selection matching the basename wins. A positive match yields
    /// whitelist; an exclusion or an unmatched positive selection yields ignore.
    /// Otherwise none leaves other policies, including hidden filtering, active.
    /// Callers apply this method only to files, after checking ignore rules.
    pub fn matched(self: *const Types, path: []const u8) Decision {
        if (self.selections.items.len == 0) return .none;
        // Mirror ignore::pathutil's Unix filename handling for empty/dot tails.
        if (path.len == 0 or path[path.len - 1] == '.') return if (self.has_selected) .ignore else .none;
        const start = if (std.mem.lastIndexOfScalar(u8, path, '/')) |index| index + 1 else 0;
        const name = path[start..];
        var index = self.selections.items.len;
        while (index != 0) {
            index -= 1;
            const selection = self.selections.items[index];
            const definition = self.definitions.items[self.find(selection.name) orelse continue];
            if (definition.matches(name)) return if (selection.exclude) .ignore else .whitelist;
        }
        return if (self.has_selected) .ignore else .none;
    }

    /// Whether the type filter permits the file, using the same single scan.
    /// Use matched when the caller needs the whitelist distinction.
    pub fn matches(self: *const Types, path: []const u8) bool {
        return self.matched(path) != .ignore;
    }

    /// Write every definition in name order, with sorted globs and duplicates
    /// retained, using ripgrep's "name: glob, glob\n" format.
    pub fn writeList(self: *const Types, writer: *std.Io.Writer) !void {
        try self.validateSelections();
        for (self.definitions.items) |definition| {
            try writer.writeAll(definition.name);
            try writer.writeAll(": ");
            var builtin_index: usize = 0;
            var added_index: usize = 0;
            var first = true;
            while (builtin_index < definition.builtin.len or added_index < definition.added.items.len) {
                const from_builtin = added_index == definition.added.items.len or
                    (builtin_index < definition.builtin.len and
                        std.mem.order(u8, definition.builtin[builtin_index], definition.added.items[added_index]) != .gt);
                const pattern = if (from_builtin) definition.builtin[builtin_index] else definition.added.items[added_index];
                if (!first) try writer.writeAll(", ");
                try writer.writeAll(pattern);
                first = false;
                if (from_builtin) builtin_index += 1 else added_index += 1;
            }
            try writer.writeByte('\n');
        }
    }

    fn copyPattern(self: *Types, staged: *std.ArrayList([]u8), pattern: []const u8) Error!void {
        const copy = try self.allocator.dupe(u8, pattern);
        errdefer self.allocator.free(copy);
        try staged.append(self.allocator, copy);
    }

    fn lowerBound(self: *const Types, name: []const u8) usize {
        var low: usize = 0;
        var high = self.definitions.items.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (std.mem.order(u8, self.definitions.items[middle].name, name) == .lt) low = middle + 1 else high = middle;
        }
        return low;
    }

    fn find(self: *const Types, name: []const u8) ?usize {
        const index = self.lowerBound(name);
        if (index == self.definitions.items.len or !std.mem.eql(u8, self.definitions.items[index].name, name)) return null;
        return index;
    }
};

fn validName(name: []const u8) bool {
    if (name.len == 0 or std.mem.eql(u8, name, "all")) return false;
    const view = std.unicode.Utf8View.init(name) catch return false;
    var iterator = view.iterator();
    while (iterator.nextCodepoint()) |codepoint| {
        if (codepoint < 0x80) {
            if (!std.ascii.isAlphanumeric(@intCast(codepoint))) return false;
        } else if (!properties.isAlphabetic(codepoint) and !properties.isNumber(codepoint)) return false;
    }
    return true;
}

fn patternLessThan(_: void, left: []u8, right: []u8) bool {
    return std.mem.order(u8, left, right) == .lt;
}

test "types default selections and basename matching" {
    var types = try Types.init(std.testing.allocator);
    defer types.deinit();
    try std.testing.expect(types.matches("unrecognized.extension"));
    try types.select("rust", false);
    try types.select("txt", false);
    try types.validateSelections();
    try std.testing.expect(types.matches("src/main.rs"));
    try std.testing.expect(types.matches("docs/notes.txt"));
    try std.testing.expect(!types.matches("main.RS"));
    try std.testing.expect(!types.matches("readme.unknown"));
    try std.testing.expect(!types.matches(""));
    try std.testing.expect(!types.matches("src/."));
    try types.add("location:src/*.foo");
    try types.select("location", false);
    try types.validateSelections();
    try std.testing.expect(!types.matches("src/a.foo"));
}

test "types exclusions and last matching selection win" {
    var types = try Types.init(std.testing.allocator);
    defer types.deinit();
    try types.select("rust", true);
    try std.testing.expect(!types.matches("main.rs"));
    try std.testing.expect(types.matches("main.txt"));
    try std.testing.expect(types.matches("unknown.extension"));
    try types.select("c", false);
    try types.select("cpp", true);
    try std.testing.expect(types.matches("source.c"));
    try std.testing.expect(!types.matches("header.h"));
    try types.select("c", false);
    try types.select("rust", false);
    try types.validateSelections();
    try std.testing.expect(types.matches("header.h"));
    try std.testing.expect(types.matches("main.rs"));
    try std.testing.expect(!types.matches("unknown.extension"));
}

test "types decisions preserve hidden-file whitelist and neutral acceptance" {
    const testing = std.testing;
    var types = try Types.init(testing.allocator);
    defer types.deinit();
    try testing.expectEqual(Types.Decision.none, types.matched(".hidden.rs"));
    try types.select("rust", true);
    try types.validateSelections();
    try testing.expectEqual(Types.Decision.ignore, types.matched(".hidden.rs"));
    try testing.expectEqual(Types.Decision.none, types.matched(".hidden.txt"));
    try testing.expect(types.matches(".hidden.txt"));
    try types.select("rust", false);
    try types.validateSelections();
    try testing.expectEqual(Types.Decision.whitelist, types.matched(".hidden.rs"));
    try testing.expectEqual(Types.Decision.ignore, types.matched(".hidden.txt"));
    try testing.expect(types.matches(".hidden.rs"));
    try types.select("rust", true);
    try types.validateSelections();
    try testing.expectEqual(Types.Decision.ignore, types.matched(".hidden.rs"));
    try testing.expectEqual(Types.Decision.ignore, types.matched(".hidden.txt"));
}

test "types all expands the definitions at the time of selection" {
    var types = try Types.init(std.testing.allocator);
    defer types.deinit();
    try types.select("all", false);
    try types.add("novel:*.footype");
    try types.validateSelections();
    try std.testing.expect(types.matches("source.c3"));
    try std.testing.expect(types.matches("main.rs"));
    try std.testing.expect(!types.matches("new.footype"));
    try types.clear("rust");
    try std.testing.expectError(error.UnrecognizedFileType, types.validateSelections());

    var excluded = try Types.init(std.testing.allocator);
    defer excluded.deinit();
    try excluded.clear("rust");
    try excluded.select("all", true);
    try excluded.validateSelections();
    try std.testing.expect(excluded.matches("main.rs"));
    try std.testing.expect(!excluded.matches("main.txt"));
    try std.testing.expect(excluded.matches("unknown.extension"));
    try excluded.add("rust:*.rs");
    try excluded.select("rust", false);
    try excluded.validateSelections();
    try std.testing.expect(excluded.matches("main.rs"));
    try std.testing.expect(!excluded.matches("unknown.extension"));
}

test "types include copies definitions and clear unknown is harmless" {
    var types = try Types.init(std.testing.allocator);
    defer types.deinit();
    try types.add("custom:*.{foo,bar}");
    try types.add("combo:include:custom,rust");
    try types.clear("custom");
    try types.clear("rust");
    try types.clear("unknown");
    try types.clear("all");
    try types.select("combo", false);
    try types.validateSelections();
    try std.testing.expect(types.matches("file.foo"));
    try std.testing.expect(types.matches("file.bar"));
    try std.testing.expect(types.matches("main.rs"));
    try std.testing.expect(!types.matches("file.txt"));
    try std.testing.expectError(error.InvalidDefinition, types.add("combo:include:txt,missing"));
    try std.testing.expect(!types.matches("file.txt"));
}

test "types selections are validated after all ordered operations" {
    var types = try Types.init(std.testing.allocator);
    defer types.deinit();
    try types.select("future", false);
    try std.testing.expectError(error.UnrecognizedFileType, types.validateSelections());
    try types.add("future:*.future");
    try types.validateSelections();
    try std.testing.expect(types.matches("file.future"));
    try types.clear("future");
    try std.testing.expectError(error.UnrecognizedFileType, types.validateSelections());
    try types.add("future:*.replacement");
    try types.validateSelections();
    try std.testing.expect(!types.matches("file.future"));
    try std.testing.expect(types.matches("file.replacement"));
}

test "types definitions accept Unicode alphanumeric names and reject malformed syntax" {
    var types = try Types.init(std.testing.allocator);
    defer types.deinit();
    try types.add("猫:*.meow");
    try types.add("²:*.squared");
    try types.select("猫", false);
    try types.select("²", false);
    try types.validateSelections();
    try std.testing.expect(types.matches("file.meow"));
    try std.testing.expect(types.matches("file.squared"));
    const invalid = [_][]const u8{
        "",         "foo",          ":*.x",        "foo:",              "foo:*.x:extra",       "all:*.x", "foo_bar:*.x", "foo-bar:*.x",
        "\xff:*.x", "foo:include:", "foo:no:rust", "foo:include:rust,", "foo:include:missing",
    };
    for (invalid) |definition| try std.testing.expectError(error.InvalidDefinition, types.add(definition));
    try types.add("bad:[z-a]");
    try types.validateSelections();
    try types.select("bad", false);
    try std.testing.expectError(error.InvalidGlob, types.validateSelections());
}

test "types list keeps sorted names globs and duplicate definitions" {
    var types = try Types.init(std.testing.allocator);
    defer types.deinit();
    for (defaults.entries) |entry| try types.clear(entry.name);
    try types.select("all", false);
    try std.testing.expect(types.matches("anything"));
    try types.add("zz:x");
    try types.add("aa:*.b");
    try types.add("aa:*.a");
    try types.add("aa:*.a");
    try types.add("zz:*.[chH]");
    try types.add("self:*.s");
    try types.add("self:include:self,self");
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try types.writeList(&output.writer);
    try std.testing.expectEqualStrings("aa: *.a, *.a, *.b\nself: *.s, *.s, *.s, *.s\nzz: *.[chH], x\n", output.writer.buffered());
}

test "types selected globs require closed classes and ignore empty alternates" {
    var types = try Types.init(std.testing.allocator);
    defer types.deinit();
    try types.add("custom:[");
    try types.validateSelections();
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try types.writeList(&output.writer);
    try std.testing.expect(std.mem.indexOf(u8, output.writer.buffered(), "custom: [\n") != null);
    try types.select("custom", false);
    try std.testing.expectError(error.InvalidGlob, types.validateSelections());
    try types.clear("custom");
    try types.add("custom:{foo,}bar");
    try types.validateSelections();
    try std.testing.expect(types.matches("foobar"));
    try std.testing.expect(!types.matches("bar"));
}

test "types complete default list matches the reference table digest" {
    var types = try Types.init(std.testing.allocator);
    defer types.deinit();
    try std.testing.expectEqual(@as(usize, 231), types.definitions.items.len);
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try types.writeList(&output.writer);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(output.writer.buffered(), &digest, .{});
    try std.testing.expectEqualSlices(u8, &.{
        0x35, 0x72, 0x84, 0x1b, 0x91, 0xc4, 0xae, 0x3e, 0x95, 0xf3, 0x5a, 0x46, 0x73, 0x95, 0x2f, 0x4b,
        0xb6, 0xb8, 0x97, 0xc0, 0x2e, 0x66, 0xee, 0xb3, 0x79, 0x6c, 0xc0, 0xcd, 0xb0, 0x0e, 0x16, 0x02,
    }, &digest);
}

test "types own custom definitions and selection names" {
    var types = try Types.init(std.testing.allocator);
    defer types.deinit();
    var definition = "foo:*.owned".*;
    try types.add(&definition);
    @memset(&definition, '!');
    var name = "foo".*;
    try types.select(&name, false);
    @memset(&name, '!');
    try types.validateSelections();
    try std.testing.expect(types.matches("file.owned"));
    try std.testing.expect(!types.matches("file.rs"));
}

fn allocationTest(allocator: std.mem.Allocator) !void {
    var types = try Types.init(allocator);
    defer types.deinit();
    try types.add("foo:*.foo");
    try types.add("foo:*.bar");
    try types.add("combo:include:foo,rust");
    try types.select("combo", false);
    try types.clear("foo");
    try types.clear("rust");
    try types.validateSelections();
    try std.testing.expect(types.matches("file.foo"));
    try std.testing.expect(types.matches("file.bar"));
    try std.testing.expect(types.matches("file.rs"));
}

fn allocationAllTest(allocator: std.mem.Allocator) !void {
    var types = try Types.init(allocator);
    defer types.deinit();
    for (defaults.entries) |entry| {
        if (!std.mem.eql(u8, entry.name, "rust") and !std.mem.eql(u8, entry.name, "txt")) try types.clear(entry.name);
    }
    try types.select("all", false);
    try types.validateSelections();
    try std.testing.expect(types.matches("file.rs"));
    try std.testing.expect(types.matches("file.txt"));
    try std.testing.expect(!types.matches("file.unknown"));
    try types.select("all", true);
    try types.validateSelections();
    try std.testing.expect(!types.matches("file.rs"));
    try std.testing.expect(!types.matches("file.txt"));
}

test "types lifecycle releases every allocation on failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationTest, .{});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationAllTest, .{});
}

test "types all selection allocation failure leaves matching unchanged" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var types = try Types.init(failing.allocator());
    defer types.deinit();
    for (defaults.entries) |entry| {
        if (!std.mem.eql(u8, entry.name, "rust") and !std.mem.eql(u8, entry.name, "txt")) try types.clear(entry.name);
    }
    failing.fail_index = failing.alloc_index + 2;
    try std.testing.expectError(error.OutOfMemory, types.select("all", false));
    try types.validateSelections();
    try std.testing.expect(types.matches("file.unknown"));
    failing.fail_index = std.math.maxInt(usize);
    try types.select("all", false);
    try types.validateSelections();
    try std.testing.expect(types.matches("file.rs"));
    try std.testing.expect(!types.matches("file.unknown"));
}
