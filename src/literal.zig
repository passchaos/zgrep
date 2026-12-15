//! Byte-oriented literal search with a SIMD candidate filter.
const std = @import("std");
const builtin = @import("builtin");
const regexz = @import("regexz");
const Span = @import("regex/captures.zig").Span;
const MultiFilter = @typeInfo(@FieldType(regexz.ReplaceWorkspace, "literal_set_multi")).optional.child;
const FirstFilter = @FieldType(regexz.ReplaceWorkspace, "first_filter");

pub const Literal = struct {
    allocator: std.mem.Allocator,
    needle: []u8,
    ascii_insensitive: bool,
    first_filter: ?FirstFilter = null,

    pub fn init(allocator: std.mem.Allocator, needle: []const u8, ascii_insensitive: bool) !Literal {
        const owned = try allocator.dupe(u8, needle);
        if (ascii_insensitive) for (owned) |*byte| {
            byte.* = std.ascii.toLower(byte.*);
        };
        var first_filter: ?FirstFilter = null;
        if (owned.len != 0 and owned[0] < 128) {
            var first_set: regexz.model.FirstSet = .{};
            const byte = owned[0];
            first_set.ascii[byte >> 6] |= @as(u64, 1) << @intCast(byte & 63);
            if (ascii_insensitive and byte >= 'a' and byte <= 'z') {
                const upper = byte - 32;
                first_set.ascii[upper >> 6] |= @as(u64, 1) << @intCast(upper & 63);
            }
            first_filter = FirstFilter.init(first_set);
        }
        return .{ .allocator = allocator, .needle = owned, .ascii_insensitive = ascii_insensitive, .first_filter = first_filter };
    }

    pub fn deinit(self: *Literal) void {
        self.allocator.free(self.needle);
        self.* = undefined;
    }

    pub fn find(self: *const Literal, input: []const u8, from: usize) ?usize {
        if (from > input.len or self.needle.len > input.len - from) return null;
        if (self.needle.len == 0) return from;
        if (self.needle.len == 1 and !self.ascii_insensitive)
            return std.mem.indexOfScalarPos(u8, input, from, self.needle[0]);

        const Vec = @Vector(32, u8);
        const first: Vec = @splat(self.needle[0]);
        const last: Vec = @splat(self.needle[self.needle.len - 1]);
        const limit = input.len - self.needle.len;
        const candidate_bytes = input[0 .. limit + 1];
        const buffered_gaps = self.first_filter != null;
        var offset = from;
        var empty_windows: u3 = 0;
        while (limit - offset >= 31) {
            if (buffered_gaps and limit - offset >= 127) {
                const head = self.pairWindow(input, offset, first, last);
                if (self.verifyWindow(input, offset, head.bits)) |found| return found;
                var all_empty = !head.has_first;
                var bits: u128 = 0;
                inline for (1..4) |index| {
                    const window = self.pairWindow(input, offset + index * 32, first, last);
                    all_empty = all_empty and !window.has_first;
                    bits |= @as(u128, window.bits) << (index * 32);
                }
                if (self.verifyWindow(input, offset, bits)) |found| return found;
                if (limit - offset < 128) return null;
                offset += 128;
                empty_windows = 0;
                if (all_empty) offset = self.findFirst(candidate_bytes, offset) orelse return null;
                continue;
            }
            var a: Vec = @as(*align(1) const Vec, @ptrCast(input[offset..].ptr)).*;
            if (self.ascii_insensitive) a = lower(a);
            const first_candidates = a == first;
            if (!@reduce(.Or, first_candidates)) {
                // A short empty gap can still precede frequent false first
                // bytes (for example, the n in token). Avoid repeatedly
                // restarting the generic scanner until one complete native
                // 128-byte batch has been observed without any first byte.
                if (limit - offset < 32) return null;
                offset += 32;
                if (!buffered_gaps) {
                    // Preserve the exact non-ASCII byte scanner's established
                    // path; the costly restart is in the ASCII FirstFilter.
                    offset = self.findFirst(candidate_bytes, offset) orelse return null;
                } else {
                    empty_windows += 1;
                    if (empty_windows == 4) {
                        offset = self.findFirst(candidate_bytes, offset) orelse return null;
                        empty_windows = 0;
                    }
                }
                continue;
            }
            empty_windows = 0;
            var b: Vec = @as(*align(1) const Vec, @ptrCast(input[offset + self.needle.len - 1 ..].ptr)).*;
            if (self.ascii_insensitive) b = lower(b);
            // Dense windows retain the original two-byte candidate filter.
            var candidates: u32 = @bitCast(first_candidates & (b == last));
            while (candidates != 0) {
                const at = offset + @ctz(candidates);
                if (self.equal(input[at..][0..self.needle.len])) return at;
                candidates &= candidates - 1;
            }
            // The next vector may start beyond the last possible candidate.
            if (limit - offset < 32) return null;
            offset += 32;
        }
        while (offset <= limit) {
            const at = self.findFirst(candidate_bytes, offset) orelse return null;
            if (self.equal(input[at..][0..self.needle.len])) return at;
            if (at == limit) return null;
            offset = at + 1;
        }
        return null;
    }

    /// Count non-overlapping, nonempty matches in one vector scan. Rejected
    /// candidates advance by one origin; only accepted spans exclude overlap.
    /// Callbacks borrow the input and may cancel without allocating storage.
    pub fn count(self: *const Literal, input: []const u8, from: usize, context: anytype, comptime accept: fn (@TypeOf(context), Span) bool, comptime canceled: fn (@TypeOf(context)) bool) u64 {
        if (self.needle.len == 0 or from > input.len or self.needle.len > input.len - from) return 0;
        const first: @Vector(32, u8) = @splat(self.needle[0]);
        const last: @Vector(32, u8) = @splat(self.needle[self.needle.len - 1]);
        const limit = input.len - self.needle.len;
        const candidate_bytes = input[0 .. limit + 1];
        var offset = from;
        var accepted_end = from;
        var total: u64 = 0;
        var empty_windows: u3 = 0;
        while (offset <= limit and limit - offset >= 31) {
            if (canceled(context)) return total;
            const window = self.pairWindow(input, offset, first, last);
            var bits = window.bits;
            while (bits != 0) {
                const at = offset + @ctz(bits);
                bits &= bits - 1;
                if (at < accepted_end) continue;
                if (canceled(context)) return total;
                if (!self.equal(input[at..][0..self.needle.len])) continue;
                const span: Span = .{ .start = at, .end = at + self.needle.len };
                if (accept(context, span)) {
                    total += 1;
                    accepted_end = span.end;
                }
            }
            offset = @max(offset + 32, accepted_end);
            if (offset > limit) return total;
            if (window.has_first) {
                empty_windows = 0;
            } else {
                empty_windows += 1;
                // Keep the established ASCII gap policy: frequent false
                // first bytes stay in native windows; absence uses FirstFilter.
                if (self.first_filter == null or empty_windows == 4) {
                    if (canceled(context)) return total;
                    offset = self.findFirst(candidate_bytes, offset) orelse return total;
                    empty_windows = 0;
                }
            }
        }
        while (offset <= limit) {
            if (canceled(context)) return total;
            const at = self.findFirst(candidate_bytes, offset) orelse return total;
            if (canceled(context)) return total;
            const span: Span = .{ .start = at, .end = at + self.needle.len };
            if (self.equal(input[at..][0..self.needle.len]) and accept(context, span)) {
                total += 1;
                offset = span.end;
            } else offset = at + 1;
        }
        return total;
    }

    const PairWindow = struct { bits: u32, has_first: bool };
    inline fn pairWindow(self: *const Literal, input: []const u8, offset: usize, first: @Vector(32, u8), last: @Vector(32, u8)) PairWindow {
        var a: @Vector(32, u8) = @as(*align(1) const @Vector(32, u8), @ptrCast(input[offset..].ptr)).*;
        if (self.ascii_insensitive) a = lower(a);
        const candidates = a == first;
        if (!@reduce(.Or, candidates)) return .{ .bits = 0, .has_first = false };
        var b: @Vector(32, u8) = @as(*align(1) const @Vector(32, u8), @ptrCast(input[offset + self.needle.len - 1 ..].ptr)).*;
        if (self.ascii_insensitive) b = lower(b);
        return .{ .bits = @bitCast(candidates & (b == last)), .has_first = true };
    }

    inline fn verifyWindow(self: *const Literal, input: []const u8, base: usize, bits_in: anytype) ?usize {
        var bits = bits_in;
        while (bits != 0) {
            const at = base + @ctz(bits);
            if (self.equal(input[at..][0..self.needle.len])) return at;
            bits &= bits - 1;
        }
        return null;
    }

    inline fn findFirst(self: *const Literal, input: []const u8, from: usize) ?usize {
        if (self.first_filter) |*filter| return filter.indexOf(input, from);
        // FirstSet represents non-ASCII runes conservatively. A literal needs
        // the exact byte, which the standard scalar scanner already supports.
        return std.mem.indexOfScalarPos(u8, input, from, self.needle[0]);
    }

    fn equal(self: *const Literal, candidate: []const u8) bool {
        if (!self.ascii_insensitive) return std.mem.eql(u8, self.needle, candidate);
        for (self.needle, candidate) |expected, byte| {
            if (expected != std.ascii.toLower(byte)) return false;
        }
        return true;
    }

    fn lower16(bytes: @Vector(16, u8)) @Vector(16, u8) {
        const Vec = @Vector(16, u8);
        const uppercase = (bytes >= @as(Vec, @splat('A'))) & (bytes <= @as(Vec, @splat('Z')));
        return @select(u8, uppercase, bytes | @as(Vec, @splat(0x20)), bytes);
    }

    fn lower(bytes: @Vector(32, u8)) @Vector(32, u8) {
        const Vec = @Vector(32, u8);
        const uppercase = (bytes >= @as(Vec, @splat('A'))) & (bytes <= @as(Vec, @splat('Z')));
        return @select(u8, uppercase, bytes | @as(Vec, @splat(0x20)), bytes);
    }
};

/// One candidate scan for all literal patterns. Descriptors are owned, while
/// their bytes remain borrowed from the owning matcher's Literal entries.
/// ASCII-insensitive descriptors must already be folded, as Literal.init does.
/// Byte trie for many literal patterns. A candidate start walks shared
/// prefixes once; terminals record the lowest pattern index ending there.
const Trie = struct {
    nodes: []Node,
    edges: []Edge,

    const Node = struct { start: u32, count: u16, terminal: u32 = std.math.maxInt(u32) };
    const Edge = struct { byte: u8, next: u32 };

    fn edgeLess(_: void, a: Edge, b: Edge) bool {
        return a.byte < b.byte;
    }

    fn build(allocator: std.mem.Allocator, needles: []const []const u8, insensitive: bool) !?Trie {
        var map: std.AutoHashMapUnmanaged(u64, u32) = .empty;
        defer map.deinit(allocator);
        var terminals: std.ArrayListUnmanaged(u32) = .empty;
        defer terminals.deinit(allocator);
        try terminals.append(allocator, std.math.maxInt(u32));
        var next: u32 = 1;
        for (needles, 0..) |needle, index| {
            if (needle.len == 0) return null;
            var node: u32 = 0;
            for (needle) |raw| {
                const byte = if (insensitive) std.ascii.toLower(raw) else raw;
                const key = (@as(u64, node) << 8) | byte;
                if (map.get(key)) |existing| {
                    node = existing;
                    continue;
                }
                const created = next;
                next += 1;
                try terminals.append(allocator, std.math.maxInt(u32));
                try map.put(allocator, key, created);
                node = created;
            }
            if (index < terminals.items[node]) terminals.items[node] = @intCast(index);
        }
        const nodes = try allocator.alloc(Node, next);
        errdefer allocator.free(nodes);
        @memset(nodes, .{ .start = 0, .count = 0, .terminal = std.math.maxInt(u32) });
        for (terminals.items, 0..) |terminal, index| nodes[index].terminal = terminal;
        const edges = try allocator.alloc(Edge, map.count());
        errdefer allocator.free(edges);
        var entries = map.iterator();
        while (entries.next()) |entry| {
            const from: usize = @intCast(entry.key_ptr.* >> 8);
            nodes[from].count += 1;
        }
        var offset: u32 = 0;
        for (nodes) |*node| {
            node.start = offset;
            offset += node.count;
        }
        const write = try allocator.alloc(u32, next);
        defer allocator.free(write);
        for (nodes, 0..) |node, index| write[index] = node.start;
        entries = map.iterator();
        while (entries.next()) |entry| {
            const from: usize = @intCast(entry.key_ptr.* >> 8);
            edges[write[from]] = .{ .byte = @intCast(entry.key_ptr.* & 0xff), .next = entry.value_ptr.* };
            write[from] += 1;
        }
        for (nodes) |node| std.mem.sort(Edge, edges[node.start..][0..node.count], {}, edgeLess);
        return .{ .nodes = nodes, .edges = edges };
    }

    fn deinit(self: *Trie, allocator: std.mem.Allocator) void {
        allocator.free(self.nodes);
        allocator.free(self.edges);
        self.* = undefined;
    }

    fn child(self: *const Trie, node: u32, byte: u8) ?u32 {
        const entry = self.nodes[node];
        const slice = self.edges[entry.start..][0..entry.count];
        if (entry.count <= 8) {
            for (slice) |edge| if (edge.byte == byte) return edge.next;
            return null;
        }
        var low: usize = 0;
        var high = slice.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (slice[middle].byte < byte) low = middle + 1 else high = middle;
        }
        if (low < slice.len and slice[low].byte == byte) return slice[low].next;
        return null;
    }

    /// Collect terminal pattern indices reachable from `at`. Returns null
    /// when more than `out.len` terminals exist at this start; the caller then
    /// uses the ordered linear scan.
    fn matchAt(self: *const Trie, input: []const u8, at: usize, insensitive: bool, out: []u32) ?usize {
        var node: u32 = 0;
        var position = at;
        var count: usize = 0;
        while (position < input.len) {
            const raw = input[position];
            const byte = if (insensitive) std.ascii.toLower(raw) else raw;
            node = self.child(node, byte) orelse break;
            position += 1;
            const terminal = self.nodes[node].terminal;
            if (terminal == std.math.maxInt(u32)) continue;
            if (count == out.len) return null;
            out[count] = terminal;
            count += 1;
        }
        return count;
    }
};

fn lessU32(_: void, a: u32, b: u32) bool {
    return a < b;
}

fn addPairSplat(bytes: *[16]u8, count: *u8, byte: u8) bool {
    if (std.mem.indexOfScalar(u8, bytes[0..count.*], byte) != null) return true;
    if (count.* == bytes.len) return false;
    bytes[count.*] = byte;
    count.* += 1;
    return true;
}

/// Longest prefix shared by every nonempty needle, comparing folded bytes
/// when the set is case insensitive.
fn commonPrefix(needles: []const []const u8, insensitive: bool) usize {
    if (needles.len == 0) return 0;
    var length = needles[0].len;
    for (needles[1..]) |needle| length = @min(length, needle.len);
    var index: usize = 0;
    while (index < length) : (index += 1) {
        const byte = if (insensitive) std.ascii.toLower(needles[0][index]) else needles[0][index];
        for (needles[1..]) |needle| {
            const other = if (insensitive) std.ascii.toLower(needle[index]) else needle[index];
            if (other != byte) return index;
        }
    }
    return length;
}

pub const LiteralSet = struct {
    allocator: std.mem.Allocator,
    needles: []const []const u8,
    ascii_insensitive: bool,
    multi: ?MultiFilter = null,
    first: FirstFilter,
    all_first_ascii: bool = true,
    empty: bool = false,
    bytes: [256]bool = @splat(false),
    splats: [16]@Vector(32, u8) = undefined,
    count: usize = 0,
    too_many: bool = false,
    trie: ?Trie = null,
    /// Single-pattern sets reuse the tuned first/last-byte literal scanner
    /// instead of the pair filter, whose candidate lanes cost more when the
    /// pair is common but the complete literal is rare.
    single: ?Literal = null,
    /// Trie sets that share a long prefix scan it with the literal scanner
    /// before walking the trie; this is more selective than the pair lanes.
    common: ?Literal = null,
    /// Grouped two-byte nibble filters for large sets whose exact pair lanes
    /// overflow; each group holds at most 32 literals.
    nibble: []regexz.nibble_filter.Filter = &.{},
    /// Third bytes of the same sets; rejected pair candidates almost never
    /// continue into a literal's third byte.
    nibble_third_bytes: [16]u8 = undefined,
    nibble_third_count: u8 = 0,
    /// Exact two-byte candidate masks for trie-backed sets.
    pair_ok: bool = false,
    pair_first_bytes: [16]u8 = undefined,
    pair_second_bytes: [16]u8 = undefined,
    pair_first_splats: [16]@Vector(32, u8) = undefined,
    pair_second_splats: [16]@Vector(32, u8) = undefined,
    pair_first_count: u8 = 0,
    pair_second_count: u8 = 0,
    third_ok: bool = false,
    pair_third_bytes: [16]u8 = undefined,
    pair_third_splats: [16]@Vector(32, u8) = undefined,
    pair_third_count: u8 = 0,

    pub const Found = struct { span: Span, pattern_index: usize };

    pub fn init(allocator: std.mem.Allocator, needles: []const []const u8, insensitive: bool) !LiteralSet {
        return initOwned(allocator, try allocator.dupe([]const u8, needles), insensitive);
    }

    /// Transfers ownership of descriptors. Large sets build a byte trie so a
    /// candidate position walks shared prefixes once instead of comparing
    /// every pattern; initialization fails only on allocation failure.
    pub fn initOwned(allocator: std.mem.Allocator, needles: []const []const u8, insensitive: bool) !LiteralSet {
        var first_set: regexz.model.FirstSet = .{};
        var self = LiteralSet{ .allocator = allocator, .needles = needles, .ascii_insensitive = insensitive, .first = undefined };
        for (needles) |needle| {
            if (needle.len == 0) {
                self.empty = true;
                continue;
            }
            const byte = if (insensitive) std.ascii.toLower(needle[0]) else needle[0];
            if (!self.bytes[byte]) {
                if (self.count < self.splats.len) {
                    self.splats[self.count] = @splat(byte);
                    self.count += 1;
                } else self.too_many = true;
                self.bytes[byte] = true;
            }
            if (byte < 128) {
                first_set.ascii[byte >> 6] |= @as(u64, 1) << @intCast(byte & 63);
                if (insensitive and byte >= 'a' and byte <= 'z') {
                    const upper = byte - 32;
                    first_set.ascii[upper >> 6] |= @as(u64, 1) << @intCast(upper & 63);
                }
            } else self.all_first_ascii = false;
        }
        self.first = FirstFilter.init(first_set);
        self.multi = MultiFilter.initAny(needles);
        if (!self.empty and needles.len >= 4) {
            self.pair_ok = true;
            self.third_ok = true;
            for (needles) |needle| {
                if (needle.len < 2) {
                    self.pair_ok = false;
                    self.third_ok = false;
                    break;
                }
                const first = if (insensitive) std.ascii.toLower(needle[0]) else needle[0];
                const second = if (insensitive) std.ascii.toLower(needle[1]) else needle[1];
                if (first >= 128 or second >= 128 or
                    !addPairSplat(&self.pair_first_bytes, &self.pair_first_count, first) or
                    !addPairSplat(&self.pair_second_bytes, &self.pair_second_count, second))
                {
                    self.pair_ok = false;
                    self.third_ok = false;
                    break;
                }
                if (needle.len < 3) {
                    self.third_ok = false;
                    continue;
                }
                const third = if (insensitive) std.ascii.toLower(needle[2]) else needle[2];
                if (third >= 128 or !addPairSplat(&self.pair_third_bytes, &self.pair_third_count, third)) self.third_ok = false;
            }
            if (self.pair_ok) {
                for (self.pair_first_bytes[0..self.pair_first_count], 0..) |byte, index| self.pair_first_splats[index] = @splat(byte);
                for (self.pair_second_bytes[0..self.pair_second_count], 0..) |byte, index| self.pair_second_splats[index] = @splat(byte);
                if (self.third_ok) {
                    for (self.pair_third_bytes[0..self.pair_third_count], 0..) |byte, index| self.pair_third_splats[index] = @splat(byte);
                }
            }
        }
        errdefer self.deinit();
        if (!self.empty and needles.len == 1) self.single = try Literal.init(allocator, needles[0], insensitive);
        if (!self.empty and needles.len >= 4) {
            const prefix = commonPrefix(needles, insensitive);
            if (prefix >= 3) self.common = try Literal.init(allocator, needles[0][0..prefix], insensitive);
            if (self.common == null and !self.pair_ok and !insensitive) try self.buildNibbleGroups();
        }
        try self.buildTrie();
        return self;
    }

    /// Split an overflowing pair set into nibble-filter groups. The filters
    /// only reject candidates; the trie still verifies every hit.
    fn buildNibbleGroups(self: *LiteralSet) !void {
        var all_have_third = true;
        for (self.needles) |needle| {
            if (needle.len < 2) return;
            if (needle.len < 3) all_have_third = false;
        }
        const max = 32;
        const count = (self.needles.len + max - 1) / max;
        const groups = try self.allocator.alloc(regexz.nibble_filter.Filter, count);
        errdefer self.allocator.free(groups);
        for (groups, 0..) |*group, index| {
            const slice = self.needles[index * max .. @min((index + 1) * max, self.needles.len)];
            group.* = regexz.nibble_filter.Filter.init(slice) orelse {
                self.allocator.free(groups);
                return;
            };
        }
        self.nibble = groups;
        if (!all_have_third) return;
        for (self.needles) |needle| {
            const byte = needle[2];
            var seen = false;
            for (self.nibble_third_bytes[0..self.nibble_third_count]) |existing| {
                if (existing == byte) {
                    seen = true;
                    break;
                }
            }
            if (seen) continue;
            if (self.nibble_third_count == self.nibble_third_bytes.len) {
                self.nibble_third_count = 0;
                return;
            }
            self.nibble_third_bytes[self.nibble_third_count] = byte;
            self.nibble_third_count += 1;
        }
    }

    fn buildTrie(self: *LiteralSet) !void {
        if (self.empty or self.needles.len < 4) return;
        self.trie = try Trie.build(self.allocator, self.needles, self.ascii_insensitive);
    }

    pub fn deinit(self: *LiteralSet) void {
        if (self.single) |*literal| literal.deinit();
        if (self.common) |*literal| literal.deinit();
        if (self.nibble.len != 0) self.allocator.free(self.nibble);
        if (self.trie) |*trie| trie.deinit(self.allocator);
        self.allocator.free(self.needles);
        self.* = undefined;
    }

    /// Verify every pattern at the first candidate before moving on, retaining
    /// source priority even when an earlier literal fails word/line boundaries.
    pub fn find(self: *LiteralSet, input: []const u8, from: usize, context: anytype, comptime accept: fn (@TypeOf(context), Span) bool) ?Found {
        if (from > input.len) return null;
        var cursor = from;
        while (cursor <= input.len) {
            const at = if (self.empty) cursor else self.candidate(input, cursor) orelse return null;
            if (self.trie) |*trie| {
                var terminals: [32]u32 = undefined;
                if (trie.matchAt(input, at, self.ascii_insensitive, &terminals)) |count| {
                    std.mem.sort(u32, terminals[0..count], {}, lessU32);
                    for (terminals[0..count]) |index| {
                        const needle = self.needles[index];
                        const span = Span{ .start = at, .end = at + needle.len };
                        if (accept(context, span)) return .{ .span = span, .pattern_index = index };
                    }
                    if (at == input.len) return null;
                    cursor = at + 1;
                    continue;
                }
            }
            for (self.needles, 0..) |needle, index| {
                if (needle.len > input.len - at) continue;
                const bytes = input[at..][0..needle.len];
                const equal = if (self.ascii_insensitive) std.ascii.eqlIgnoreCase(needle, bytes) else std.mem.eql(u8, needle, bytes);
                const span = Span{ .start = at, .end = at + needle.len };
                if (equal and accept(context, span)) return .{ .span = span, .pattern_index = index };
            }
            if (at == input.len) return null;
            cursor = at + 1;
        }
        return null;
    }

    /// Like `find`, but the accept callback also receives the pattern index.
    /// Prefix-scan callers use the index to verify the complete regex.
    pub fn findIndexed(self: *LiteralSet, input: []const u8, from: usize, context: anytype, comptime accept: fn (@TypeOf(context), Span, usize) bool) ?Found {
        if (from > input.len) return null;
        var cursor = from;
        while (cursor <= input.len) {
            const at = if (self.empty) cursor else self.candidate(input, cursor) orelse return null;
            if (self.trie) |*trie| {
                var terminals: [32]u32 = undefined;
                if (trie.matchAt(input, at, self.ascii_insensitive, &terminals)) |count| {
                    std.mem.sort(u32, terminals[0..count], {}, lessU32);
                    for (terminals[0..count]) |index| {
                        const needle = self.needles[index];
                        const span = Span{ .start = at, .end = at + needle.len };
                        if (accept(context, span, index)) return .{ .span = span, .pattern_index = index };
                    }
                    if (at == input.len) return null;
                    cursor = at + 1;
                    continue;
                }
            }
            for (self.needles, 0..) |needle, index| {
                if (needle.len > input.len - at) continue;
                const bytes = input[at..][0..needle.len];
                const equal = if (self.ascii_insensitive) std.ascii.eqlIgnoreCase(needle, bytes) else std.mem.eql(u8, needle, bytes);
                const span = Span{ .start = at, .end = at + needle.len };
                if (equal and accept(context, span, index)) return .{ .span = span, .pattern_index = index };
            }
            if (at == input.len) return null;
            cursor = at + 1;
        }
        return null;
    }

    fn candidate(self: *LiteralSet, input: []const u8, from: usize) ?usize {
        if (self.single) |*literal| return literal.find(input, from);
        if (self.common) |*literal| return literal.find(input, from);
        if (self.trie != null and self.pair_ok) return self.pairCandidate(input, from);
        if (self.nibble.len != 0) return self.nibbleCandidate(input, from);
        if (self.multi) |*filter| {
            if (!self.ascii_insensitive) {
                if (builtin.cpu.arch == .x86_64 and std.Target.x86.featureSetHas(builtin.cpu.features, .avx2) and filter.pair_count <= 2)
                    return self.wideCandidate(filter, input, from);
                return filter.indexOf(input, from);
            }
            var ignored: usize = undefined;
            return filter.indexOfCaseless(input, from, &ignored);
        }
        if (self.all_first_ascii) return self.first.indexOf(input, from);
        var cursor = from;
        if (!self.too_many and self.count != 0) {
            while (input.len - cursor >= 32) : (cursor += 32) {
                var chunk: @Vector(32, u8) = @as(*align(1) const @Vector(32, u8), @ptrCast(input[cursor..].ptr)).*;
                if (self.ascii_insensitive) chunk = Literal.lower(chunk);
                var matching = chunk == self.splats[0];
                for (self.splats[1..self.count]) |splat| matching = matching | (chunk == splat);
                const bits: u32 = @bitCast(matching);
                if (bits != 0) return cursor + @ctz(bits);
            }
        }
        while (cursor < input.len) : (cursor += 1) {
            const byte = if (self.ascii_insensitive) std.ascii.toLower(input[cursor]) else input[cursor];
            if (self.bytes[byte]) return cursor;
        }
        return null;
    }

    /// Conservative two-byte nibble lanes for sets whose exact pair lanes
    /// overflow. Any literal match starts with its first two bytes, so a
    /// rejected position cannot hide a match.
    fn nibbleCandidate(self: *LiteralSet, input: []const u8, from: usize) ?usize {
        var offset = from;
        if (comptime regexz.nibble_filter.wide_supported) {
            const Vec = @Vector(32, u8);
            while (input.len - offset >= 33) : (offset += 32) {
                const first: Vec = @as(*align(1) const Vec, @ptrCast(input[offset..].ptr)).*;
                const second: Vec = @as(*align(1) const Vec, @ptrCast(input[offset + 1 ..].ptr)).*;
                var any: @Vector(32, bool) = @splat(false);
                for (self.nibble) |*filter| any = any | filter.candidates32(first, second);
                if (self.nibble_third_count != 0 and offset + 34 <= input.len and @reduce(.Or, any)) {
                    const third: Vec = @as(*align(1) const Vec, @ptrCast(input[offset + 2 ..].ptr)).*;
                    var mask = third == @as(Vec, @splat(self.nibble_third_bytes[0]));
                    var index: usize = 1;
                    while (index < self.nibble_third_count) : (index += 1) mask = mask | (third == @as(Vec, @splat(self.nibble_third_bytes[index])));
                    any = any & mask;
                }
                const bits: u32 = @bitCast(any);
                if (bits != 0) return offset + @ctz(bits);
            }
        } else {
            const Vec = @Vector(16, u8);
            while (input.len - offset >= 17) : (offset += 16) {
                const first: Vec = @as(*align(1) const Vec, @ptrCast(input[offset..].ptr)).*;
                const second: Vec = @as(*align(1) const Vec, @ptrCast(input[offset + 1 ..].ptr)).*;
                var any: @Vector(16, bool) = @splat(false);
                for (self.nibble) |*filter| any = any | filter.candidates(first, second);
                if (self.nibble_third_count != 0 and offset + 18 <= input.len and @reduce(.Or, any)) {
                    const third: Vec = @as(*align(1) const Vec, @ptrCast(input[offset + 2 ..].ptr)).*;
                    var mask = third == @as(Vec, @splat(self.nibble_third_bytes[0]));
                    var index: usize = 1;
                    while (index < self.nibble_third_count) : (index += 1) mask = mask | (third == @as(Vec, @splat(self.nibble_third_bytes[index])));
                    any = any & mask;
                }
                const bits: u16 = @bitCast(any);
                if (bits != 0) return offset + @ctz(bits);
            }
        }
        const Tail = @Vector(16, u8);
        while (offset + 1 < input.len) : (offset += 1) {
            const first: Tail = @splat(input[offset]);
            const second: Tail = @splat(input[offset + 1]);
            for (self.nibble) |*filter| {
                if (!filter.candidates(first, second)[0]) continue;
                if (self.nibble_third_count != 0) {
                    if (offset + 2 >= input.len) return null;
                    const third = input[offset + 2];
                    var found = false;
                    for (self.nibble_third_bytes[0..self.nibble_third_count]) |byte| {
                        if (byte == third) {
                            found = true;
                            break;
                        }
                    }
                    if (!found) continue;
                }
                return offset;
            }
        }
        return null;
    }

    /// Exact first-two-byte mask over 16-lane windows, followed by the trie.
    inline fn pairWindowBits(self: *LiteralSet, input: []const u8, offset: usize) u32 {
        const Vec = @Vector(32, u8);
        var first: Vec = @as(*align(1) const Vec, @ptrCast(input[offset..].ptr)).*;
        var second: Vec = @as(*align(1) const Vec, @ptrCast(input[offset + 1 ..].ptr)).*;
        if (self.ascii_insensitive) {
            first = Literal.lower(first);
            second = Literal.lower(second);
        }
        var first_mask = first == self.pair_first_splats[0];
        var index: usize = 1;
        while (index < self.pair_first_count) : (index += 1) first_mask = first_mask | (first == self.pair_first_splats[index]);
        var second_mask = second == self.pair_second_splats[0];
        index = 1;
        while (index < self.pair_second_count) : (index += 1) second_mask = second_mask | (second == self.pair_second_splats[index]);
        var mask = first_mask & second_mask;
        if (self.third_ok and @reduce(.Or, mask)) {
            var third: Vec = @as(*align(1) const Vec, @ptrCast(input[offset + 2 ..].ptr)).*;
            if (self.ascii_insensitive) third = Literal.lower(third);
            var third_mask = third == self.pair_third_splats[0];
            index = 1;
            while (index < self.pair_third_count) : (index += 1) third_mask = third_mask | (third == self.pair_third_splats[index]);
            mask = mask & third_mask;
        }
        return @bitCast(mask);
    }

    fn pairCandidate(self: *LiteralSet, input: []const u8, from: usize) ?usize {
        var offset = from;
        while (input.len - offset >= 129) : (offset += 128) {
            var bits: u128 = 0;
            inline for (0..4) |index| bits |= @as(u128, self.pairWindowBits(input, offset + index * 32)) << (index * 32);
            if (bits != 0) return offset + @ctz(bits);
        }
        while (input.len - offset >= 33) : (offset += 32) {
            const bits = self.pairWindowBits(input, offset);
            if (bits != 0) return offset + @ctz(bits);
        }
        const tail_width: usize = if (self.third_ok) 3 else 2;
        while (input.len - offset >= tail_width) : (offset += 1) {
            const first = if (self.ascii_insensitive) std.ascii.toLower(input[offset]) else input[offset];
            const second = if (self.ascii_insensitive) std.ascii.toLower(input[offset + 1]) else input[offset + 1];
            if (std.mem.indexOfScalar(u8, self.pair_first_bytes[0..self.pair_first_count], first) == null or
                std.mem.indexOfScalar(u8, self.pair_second_bytes[0..self.pair_second_count], second) == null) continue;
            if (self.third_ok) {
                const third = if (self.ascii_insensitive) std.ascii.toLower(input[offset + 2]) else input[offset + 2];
                if (std.mem.indexOfScalar(u8, self.pair_third_bytes[0..self.pair_third_count], third) == null) continue;
            }
            return offset;
        }
        return null;
    }

    /// Reuse regexz's prepared pairs/third bytes with AVX2 width for tiny sets.
    /// Larger sets retain its nibble-table scanner instead of an O(P) lane test.
    fn wideCandidate(self: *const LiteralSet, filter: *const MultiFilter, input: []const u8, from: usize) ?usize {
        var offset = from;
        while (input.len - offset >= 34) {
            const first = wideBits(filter, input, offset);
            if (first != 0) {
                if (self.verifyBits(input, offset, first)) |found| return found;
                offset += 32;
            } else if (input.len - offset >= 130) {
                // Pipeline independent windows only after the nearest one
                // missed, so dense matches do not pay for distant loads.
                var bits: u128 = 0;
                inline for (1..4) |index| bits |= @as(u128, wideBits(filter, input, offset + index * 32)) << (index * 32);
                if (self.verifyBits(input, offset, bits)) |found| return found;
                offset += 128;
            } else offset += 32;
        }
        return filter.indexOf(input, offset);
    }

    inline fn wideBits(filter: *const MultiFilter, input: []const u8, offset: usize) u32 {
        const Vec = @Vector(32, u8);
        const first: Vec = @as(*align(1) const Vec, @ptrCast(input[offset..].ptr)).*;
        var possible = first == @as(Vec, @splat(filter.first_splats[0][0]));
        if (filter.pair_count == 2) possible = possible | (first == @as(Vec, @splat(filter.first_splats[1][0])));
        if (!@reduce(.Or, possible)) return 0;
        const second: Vec = @as(*align(1) const Vec, @ptrCast(input[offset + 1 ..].ptr)).*;
        var matching = (first == @as(Vec, @splat(filter.first_splats[0][0]))) & (second == @as(Vec, @splat(filter.second_splats[0][0])));
        if (filter.pair_count == 2) matching = matching | ((first == @as(Vec, @splat(filter.first_splats[1][0]))) & (second == @as(Vec, @splat(filter.second_splats[1][0]))));
        if (filter.use_third and @reduce(.Or, matching)) {
            const third: Vec = @as(*align(1) const Vec, @ptrCast(input[offset + 2 ..].ptr)).*;
            var allowed: @Vector(32, bool) = @splat(false);
            for (filter.third_splats[0..filter.third_count]) |splat| allowed = allowed | (third == @as(Vec, @splat(splat[0])));
            matching = matching & allowed;
        }
        return @bitCast(matching);
    }

    fn verifyBits(self: *const LiteralSet, input: []const u8, base: usize, bits_in: anytype) ?usize {
        var bits = bits_in;
        while (bits != 0) {
            const at = base + @ctz(bits);
            bits &= bits - 1;
            for (self.needles) |needle| {
                if (needle.len <= input.len - at and std.mem.eql(u8, needle, input[at..][0..needle.len])) return at;
            }
        }
        return null;
    }
};

fn acceptAll(_: void, _: Span) bool {
    return true;
}

fn neverCanceled(_: void) bool {
    return false;
}

fn countByFind(literal: *const Literal, input: []const u8, start: usize) u64 {
    if (literal.needle.len == 0) return 0;
    var from = start;
    var total: u64 = 0;
    while (literal.find(input, from)) |at| {
        total += 1;
        from = at + literal.needle.len;
    }
    return total;
}

test "single literal count processes all window candidates without overlapping accepted spans" {
    const samples = [_]struct { needle: []const u8, input: []const u8, insensitive: bool = false }{
        .{ .needle = "aa", .input = "a" ** 193 },
        .{ .needle = "aaa", .input = "a" ** 193 },
        .{ .needle = "aba", .input = ("ab" ** 96) ++ "a" },
        .{ .needle = "abab", .input = ("abxb" ** 32) ++ ("abab" ** 32) },
        .{ .needle = "ABA", .input = ("aBa ABA aba " ** 17), .insensitive = true },
        .{ .needle = "\xffA\x80", .input = ("\xffa\x80\xffA\x80 " ** 32), .insensitive = true },
    };
    for (samples) |sample| {
        var literal = try Literal.init(std.testing.allocator, sample.needle, sample.insensitive);
        defer literal.deinit();
        const first = literal.find(sample.input, 0);
        for (0..sample.input.len + 2) |start| {
            try std.testing.expectEqual(countByFind(&literal, sample.input, start), literal.count(sample.input, start, {}, acceptAll, neverCanceled));
        }
        try std.testing.expectEqual(first, literal.find(sample.input, 0));
    }
}

test "single literal count retains boundary tail long-needle and absence candidates" {
    for ([_]usize{ 31, 32, 127, 128 }) |position| {
        var input: [200]u8 = @splat('?');
        @memcpy(input[position..][0..2], "xy");
        @memcpy(input[190..192], "xy");
        var literal = try Literal.init(std.testing.allocator, "xy", false);
        defer literal.deinit();
        try std.testing.expectEqual(@as(u64, 2), literal.count(&input, 0, {}, acceptAll, neverCanceled));
        for ([_]usize{ 0, position, position + 1, 190, 191, input.len }) |start| {
            try std.testing.expectEqual(countByFind(&literal, &input, start), literal.count(&input, start, {}, acceptAll, neverCanceled));
        }
    }
    const needle = "A" ++ ("x" ** 71) ++ "Z";
    var long_input: [320]u8 = @splat('?');
    for ([_]usize{ 31, 128, 245 }) |at| @memcpy(long_input[at..][0..needle.len], needle);
    var long = try Literal.init(std.testing.allocator, needle, false);
    defer long.deinit();
    try std.testing.expectEqual(@as(u64, 3), long.count(&long_input, 0, {}, acceptAll, neverCanceled));
    for (0..long_input.len + 2) |start| {
        try std.testing.expectEqual(countByFind(&long, &long_input, start), long.count(&long_input, start, {}, acceptAll, neverCanceled));
    }
    const absent_input = "?" ** 1024;
    var absent = try Literal.init(std.testing.allocator, "needle", false);
    defer absent.deinit();
    try std.testing.expectEqual(@as(u64, 0), absent.count(absent_input, 0, {}, acceptAll, neverCanceled));
    var raw_input: [160]u8 = @splat(0x80);
    for ([_]usize{ 31, 32, 127, 128 }) |at| raw_input[at] = 0xff;
    var raw = try Literal.init(std.testing.allocator, "\xff", false);
    defer raw.deinit();
    try std.testing.expectEqual(@as(u64, 4), raw.count(&raw_input, 0, {}, acceptAll, neverCanceled));
}

test "single literal count retries overlapping word rejections and stops canceled candidate batches" {
    const Words = struct {
        input: []const u8,
        calls: usize = 0,
        fn accept(self: *@This(), span: Span) bool {
            self.calls += 1;
            return !(span.start != 0 and std.ascii.isAlphanumeric(self.input[span.start - 1])) and
                !(span.end < self.input.len and std.ascii.isAlphanumeric(self.input[span.end]));
        }
        fn canceled(_: *@This()) bool {
            return false;
        }
    };
    var input: [96]u8 = @splat(' ');
    @memcpy(input[30..34], "a!!!");
    var words: Words = .{ .input = &input };
    var punctuation = try Literal.init(std.testing.allocator, "!!", false);
    defer punctuation.deinit();
    try std.testing.expectEqual(@as(u64, 1), punctuation.count(&input, 0, &words, Words.accept, Words.canceled));
    try std.testing.expectEqual(@as(usize, 2), words.calls);
    const Stop = struct {
        accepted: usize = 0,
        fn accept(self: *@This(), _: Span) bool {
            self.accepted += 1;
            return true;
        }
        fn canceled(self: *@This()) bool {
            return self.accepted == 3;
        }
    };
    var stop: Stop = .{};
    var dense = try Literal.init(std.testing.allocator, "aa", false);
    defer dense.deinit();
    try std.testing.expectEqual(@as(u64, 3), dense.count("a" ** 160, 0, &stop, Stop.accept, Stop.canceled));
    try std.testing.expectEqual(@as(usize, 3), stop.accepted);
}

test "single literal count keeps find immutable and needs no allocation after initialization" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var literal = try Literal.init(failing.allocator(), "ABA", true);
    defer literal.deinit();
    const initialized = failing.alloc_index;
    failing.fail_index = initialized;
    const input = "aba ABA aBa " ** 32;
    const first = literal.find(input, 0);
    try std.testing.expectEqual(@as(u64, 96), literal.count(input, 0, {}, acceptAll, neverCanceled));
    try std.testing.expectEqual(first, literal.find(input, 0));
    try std.testing.expectEqual(initialized, failing.alloc_index);
}

test "literal set scans absent and dense patterns together and keeps source ties" {
    var set = try LiteralSet.init(std.testing.allocator, &.{ "absent", "needle", "need" }, false);
    defer set.deinit();
    const input = "needle\nneedle\n";
    const first = set.find(input, 0, {}, acceptAll).?;
    try std.testing.expectEqual(@as(usize, 1), first.pattern_index);
    try std.testing.expectEqual(Span{ .start = 0, .end = 6 }, first.span);
    try std.testing.expectEqual(Span{ .start = 7, .end = 13 }, set.find(input, 6, {}, acceptAll).?.span);
    try std.testing.expect(set.find(input, input.len, {}, acceptAll) == null);
}

test "literal set retries tied patterns after a rejected boundary and preserves empty priority" {
    const Accept = struct {
        fn long(_: void, span: Span) bool {
            return span.end - span.start == 2;
        }
    };
    var short = try LiteralSet.init(std.testing.allocator, &.{ "a", "ab" }, false);
    defer short.deinit();
    try std.testing.expectEqual(@as(usize, 1), short.find("ab", 0, {}, Accept.long).?.pattern_index);
    var empty = try LiteralSet.init(std.testing.allocator, &.{ "absent", "a", "" }, false);
    defer empty.deinit();
    try std.testing.expectEqual(@as(usize, 1), empty.find("a", 0, {}, acceptAll).?.pattern_index);
    try std.testing.expectEqual(@as(usize, 2), empty.find("a", 1, {}, acceptAll).?.pattern_index);
}

test "literal set preserves byte candidates and ASCII folding" {
    var set = try LiteralSet.init(std.testing.allocator, &.{ "\xff", "a" }, false);
    defer set.deinit();
    try std.testing.expectEqual(Span{ .start = 1, .end = 2 }, set.find("x\xffa", 0, {}, acceptAll).?.span);
    var folded = try LiteralSet.init(std.testing.allocator, &.{ "foo", "bar" }, true);
    defer folded.deinit();
    try std.testing.expectEqual(@as(usize, 0), folded.find("xFOO", 0, {}, acceptAll).?.pattern_index);
}

test "literal set overflows pair lanes into nibble groups" {
    const patterns = [_][]const u8{ "a0", "b0", "c0", "d0", "e0", "f0", "g0", "h0", "i0", "j0", "k0", "l0", "m0", "n0", "o0", "p0", "q0", "r0", "s0", "t0" };
    var set = try LiteralSet.init(std.testing.allocator, &patterns, false);
    defer set.deinit();
    try std.testing.expect(set.nibble.len != 0);
    const found = set.find("xxc0yy", 0, {}, acceptAll).?;
    try std.testing.expectEqual(@as(usize, 2), found.pattern_index);
    try std.testing.expectEqual(Span{ .start = 2, .end = 4 }, found.span);
    try std.testing.expect(set.find("zzzz", 0, {}, acceptAll) == null);
    const long = "x" ** 40 ++ "t0" ++ "y" ** 40;
    try std.testing.expectEqual(@as(usize, 19), set.find(long, 0, {}, acceptAll).?.pattern_index);
    try std.testing.expectEqual(Span{ .start = 40, .end = 42 }, set.find(long, 0, {}, acceptAll).?.span);
}

test "nibble third-byte filter preserves candidates and rejects misses" {
    const patterns = [_][]const u8{ "a0z", "b0z", "c0z", "d0z", "e0z", "f0z", "g0z", "h0z", "i0z", "j0z", "k0z", "l0z", "m0z", "n0z", "o0z", "p0z", "q0z", "r0z", "s0z", "t0z" };
    var set = try LiteralSet.init(std.testing.allocator, &patterns, false);
    defer set.deinit();
    try std.testing.expect(set.nibble.len != 0);
    try std.testing.expectEqual(@as(u8, 1), set.nibble_third_count);
    try std.testing.expect(set.find("c0x", 0, {}, acceptAll) == null);
    const found = set.find("yyc0zyy", 0, {}, acceptAll).?;
    try std.testing.expectEqual(@as(usize, 2), found.pattern_index);
    try std.testing.expectEqual(Span{ .start = 2, .end = 5 }, found.span);
    const long = "x" ** 40 ++ "t0z" ++ "y" ** 40;
    try std.testing.expectEqual(Span{ .start = 40, .end = 43 }, set.find(long, 0, {}, acceptAll).?.span);
}

test "literal set agrees with naive byte matching at every offset" {
    var random = std.Random.DefaultPrng.init(0x7365_745f_7267);
    var bytes: [193]u8 = undefined;
    for ([_][]const []const u8{
        &.{ "a", "ab", "abc", "missing", "\xff", "猫" },
        &.{ "a", "ab", "abc", "missing", "\xff", "猫", "" },
        &.{ "aa", "bb", "cc", "dd", "ee", "ff", "gg", "hh", "ii", "jj", "kk", "ll", "mm", "nn", "oo", "pp", "qq", "rr" },
    }) |patterns| {
        for ([_]bool{ false, true }) |insensitive| {
            var set = try LiteralSet.init(std.testing.allocator, patterns, insensitive);
            defer set.deinit();
            for (0..8) |_| {
                random.random().bytes(&bytes);
                @memcpy(bytes[31..34], "abc");
                @memcpy(bytes[64..67], "猫");
                @memcpy(bytes[128..130], "rr");
                for (0..bytes.len + 2) |from| {
                    var expected: ?LiteralSet.Found = null;
                    var at = from;
                    outer: while (at <= bytes.len) : (at += 1) {
                        for (patterns, 0..) |needle, index| {
                            if (needle.len > bytes.len - at) continue;
                            const candidate = bytes[at..][0..needle.len];
                            const equal = if (insensitive) std.ascii.eqlIgnoreCase(needle, candidate) else std.mem.eql(u8, needle, candidate);
                            if (equal) {
                                expected = .{ .span = .{ .start = at, .end = at + needle.len }, .pattern_index = index };
                                break :outer;
                            }
                        }
                    }
                    try std.testing.expectEqual(expected, set.find(&bytes, from, {}, acceptAll));
                }
            }
        }
    }
}

test "SIMD candidates preserve leftmost position and verify full literal" {
    var value = try Literal.init(std.testing.allocator, "abca", false);
    defer value.deinit();
    var input: [100]u8 = @splat('x');
    @memcpy(input[3..7], "azca"); // same first and last bytes, different middle
    @memcpy(input[31..35], "abca");
    @memcpy(input[64..68], "abca");
    try std.testing.expectEqual(@as(?usize, 31), value.find(&input, 0));
    try std.testing.expectEqual(@as(?usize, 64), value.find(&input, 32));
    try std.testing.expectEqual(@as(?usize, null), value.find(&input, 65));
}

test "literal search handles ASCII folding empty needles and short tails" {
    var value = try Literal.init(std.testing.allocator, "Foo", true);
    defer value.deinit();
    try std.testing.expectEqual(@as(?usize, 2), value.find("xxfOO", 0));
    try std.testing.expectEqual(@as(?usize, null), value.find("xxfOO", 3));
    var empty = try Literal.init(std.testing.allocator, "", false);
    defer empty.deinit();
    try std.testing.expectEqual(@as(?usize, 3), empty.find("abc", 3));
    try std.testing.expectEqual(@as(?usize, null), empty.find("abc", 4));
}

test "single literal candidate gaps retain full verification and the last valid start" {
    var value = try Literal.init(std.testing.allocator, "needle", false);
    defer value.deinit();
    var input: [4099]u8 = @splat('x');
    @memcpy(input[31..37], "nxxdle");
    @memcpy(input[2047..2053], "needle");
    @memcpy(input[4093..], "needle");
    try std.testing.expectEqual(@as(?usize, 2047), value.find(&input, 0));
    try std.testing.expectEqual(@as(?usize, 4093), value.find(&input, 2048));
    try std.testing.expectEqual(@as(?usize, 4093), value.find(&input, 4093));
    try std.testing.expect(value.find(&input, 4094) == null);
    try std.testing.expect(value.find(&input, std.math.maxInt(usize)) == null);
    // A first byte in the physical tail cannot fit the longer literal.
    input[input.len - 1] = 'z';
    var absent = try Literal.init(std.testing.allocator, "zgrep_absent_marker", false);
    defer absent.deinit();
    try std.testing.expect(absent.find(&input, 0) == null);
}

test "single literal dense candidates and repeated prefixes agree at every offset" {
    const samples = [_]struct { needle: []const u8, bytes: []const u8 }{
        .{ .needle = "alpha", .bytes = ("alpha " ** 96) ++ "alpha" },
        .{ .needle = "aaaaa", .bytes = ("aaaaX" ** 96) ++ "aaaaa" },
        .{ .needle = "aba", .bytes = ("ab" ** 96) ++ "a" },
    };
    for (samples) |sample| {
        var value = try Literal.init(std.testing.allocator, sample.needle, false);
        defer value.deinit();
        for (0..sample.bytes.len + 2) |from| {
            const expected = if (from <= sample.bytes.len) std.mem.indexOfPos(u8, sample.bytes, from, sample.needle) else null;
            try std.testing.expectEqual(expected, value.find(sample.bytes, from));
        }
    }
}

test "single literal candidate filters preserve ASCII folding arbitrary bytes and offsets" {
    var random = std.Random.DefaultPrng.init(0x6361_6e64_6964_6174);
    var baseline: [513]u8 = undefined;
    random.random().bytes(&baseline);
    const samples = [_]struct { needle: []const u8, insensitive: bool }{
        .{ .needle = "\x00Ab\xff", .insensitive = true },
        .{ .needle = "\xffA\x80", .insensitive = true },
        .{ .needle = "Éa", .insensitive = true },
        .{ .needle = "Foo", .insensitive = true },
        .{ .needle = "\x7f", .insensitive = true },
        .{ .needle = "A", .insensitive = true },
        .{ .needle = "\x00", .insensitive = false },
        .{ .needle = "é", .insensitive = false },
        .{ .needle = "", .insensitive = false },
    };
    for (samples) |sample| {
        var bytes = baseline;
        for ([_]usize{ 0, 31, 63, 127, 256, 508 }) |position| {
            for (sample.needle, 0..) |byte, index| {
                bytes[position + index] = if (sample.insensitive and index % 2 == 0) std.ascii.toUpper(byte) else byte;
            }
        }
        var value = try Literal.init(std.testing.allocator, sample.needle, sample.insensitive);
        defer value.deinit();
        for (0..bytes.len + 2) |from| {
            var expected: ?usize = null;
            if (from <= bytes.len and sample.needle.len <= bytes.len - from) {
                var at = from;
                while (at <= bytes.len - sample.needle.len) : (at += 1) {
                    const candidate = bytes[at..][0..sample.needle.len];
                    const equal = if (sample.insensitive) std.ascii.eqlIgnoreCase(sample.needle, candidate) else std.mem.eql(u8, sample.needle, candidate);
                    if (equal) {
                        expected = at;
                        break;
                    }
                }
            }
            try std.testing.expectEqual(expected, value.find(&bytes, from));
        }
    }
}

test "single literal cached filters own their pattern and allocate only during initialization" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var pattern = "Foo".*;
    var value = try Literal.init(failing.allocator(), &pattern, true);
    defer value.deinit();
    @memset(&pattern, 'x');
    const allocations = failing.alloc_index;
    failing.fail_index = allocations;
    var input: [513]u8 = @splat('x');
    @memcpy(input[510..], "FOO");
    try std.testing.expectEqual(@as(?usize, 510), value.find(&input, 0));
    try std.testing.expect(value.find(&input, 511) == null);
    try std.testing.expectEqual(allocations, failing.alloc_index);
}

test "SIMD scan agrees with standard literal search at every offset" {
    var random = std.Random.DefaultPrng.init(0x757a_6772_6570);
    const rng = random.random();
    var input: [193]u8 = undefined;
    for (1..42) |length| {
        rng.bytes(&input);
        var needle: [41]u8 = undefined;
        rng.bytes(needle[0..length]);
        const inserted = 125 - length;
        @memcpy(input[inserted..][0..length], needle[0..length]);
        var value = try Literal.init(std.testing.allocator, needle[0..length], false);
        defer value.deinit();
        for (0..input.len + 2) |from| {
            const expected = if (from <= input.len) std.mem.indexOfPos(u8, &input, from, needle[0..length]) else null;
            try std.testing.expectEqual(expected, value.find(&input, from));
        }
    }
}

test "short empty windows and false prefix candidates preserve every valid start" {
    var bytes: [513]u8 = @splat('x');
    @memcpy(bytes[96..102], "nZZZZe");
    @memcpy(bytes[223..229], "needle");
    @memcpy(bytes[400..406], "NEEDLE");
    for ([_]bool{ false, true }) |insensitive| {
        var literal = try Literal.init(std.testing.allocator, "needle", insensitive);
        defer literal.deinit();
        for (0..bytes.len + 2) |from| {
            const expected: ?usize = if (from <= 223) 223 else if (insensitive and from <= 400) 400 else null;
            try std.testing.expectEqual(expected, literal.find(&bytes, from));
        }
    }
}
