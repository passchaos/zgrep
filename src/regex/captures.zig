//! Borrowed capture views and metadata for an ordered pattern collection.
const std = @import("std");

pub const Span = struct { start: usize, end: usize };
pub const Name = struct {
    /// Borrowed from the compiled regex's owning arena/block.
    name: []const u8,
    index: usize,
    pattern_index: usize,
};

pub const CaptureMatch = struct {
    span: Span,
    pattern_index: usize,
    input: []const u8,
    /// Local regex slots, including local group zero. Empty for literals.
    /// This view is valid until the next Matcher.find/findCaptures call or
    /// Matcher.deinit. Consume captures before advancing a match iterator.
    slots: []const usize = &.{},
    /// Number of explicit groups in patterns preceding the winning pattern.
    group_offset: usize = 0,
    names: []const Name = &.{},

    /// Group zero is the complete match. Other indices use the collection's
    /// global numbering; groups of inactive patterns and unset groups are null.
    pub fn group(self: CaptureMatch, global_index: usize) ?[]const u8 {
        if (global_index == 0) {
            if (self.span.start > self.span.end or self.span.end > self.input.len) return null;
            return self.input[self.span.start..self.span.end];
        }
        if (global_index <= self.group_offset) return null;
        const local = global_index - self.group_offset;
        if (local >= self.slots.len / 2) return null;
        const start = self.slots[local * 2];
        const end = self.slots[local * 2 + 1];
        if (start == std.math.maxInt(usize) or end == std.math.maxInt(usize) or
            start > end or end > self.input.len) return null;
        return self.input[start..end];
    }

    pub fn namedGroup(self: CaptureMatch, name: []const u8) ?[]const u8 {
        for (self.names) |entry| {
            if (std.mem.eql(u8, entry.name, name)) {
                // regexz explicitly supports duplicate names in one pattern
                // under (?J). Preserve its first participating group behavior.
                if (self.group(entry.index)) |bytes| return bytes;
            }
        }
        return null;
    }
};

pub fn appendName(names: *std.ArrayList(Name), allocator: std.mem.Allocator, name: Name) !void {
    for (names.items) |previous| {
        if (previous.pattern_index != name.pattern_index and std.mem.eql(u8, previous.name, name.name))
            return error.DuplicateCaptureName;
    }
    try names.append(allocator, name);
}

test "capture views distinguish absent empty inactive and invalid groups" {
    const unset = std.math.maxInt(usize);
    const slots = [_]usize{ 1, 4, 1, 2, 2, 2, unset, unset };
    const match: CaptureMatch = .{
        .span = .{ .start = 1, .end = 4 },
        .pattern_index = 1,
        .input = "xabc",
        .slots = &slots,
        .group_offset = 2,
        .names = &.{ .{ .name = "letter", .index = 3, .pattern_index = 1 }, .{ .name = "optional", .index = 5, .pattern_index = 1 } },
    };
    try std.testing.expectEqualStrings("abc", match.group(0).?);
    try std.testing.expect(match.group(1) == null);
    try std.testing.expect(match.group(2) == null);
    try std.testing.expectEqualStrings("a", match.group(3).?);
    try std.testing.expectEqualStrings("", match.group(4).?);
    try std.testing.expect(match.group(5) == null);
    try std.testing.expect(match.group(std.math.maxInt(usize)) == null);
    try std.testing.expectEqualStrings("a", match.namedGroup("letter").?);
    try std.testing.expect(match.namedGroup("optional") == null);
    try std.testing.expect(match.namedGroup("unknown") == null);
}
