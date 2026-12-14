//! Per-search/aggregate JSON statistics and RG16 duration representation.
const std = @import("std");

pub const JsonStats = struct {
    elapsed_ns: u64 = 0,
    searches: u64 = 0,
    searches_with_match: u64 = 0,
    bytes_searched: u64 = 0,
    bytes_printed: u64 = 0,
    matched_lines: u64 = 0,
    matches: u64 = 0,

    pub fn add(self: *JsonStats, other: JsonStats) void {
        inline for (std.meta.fields(JsonStats)) |field| @field(self.*, field.name) += @field(other, field.name);
    }
};

pub const Duration = struct {
    nanoseconds: u64,
    sorted: bool = false,

    pub fn jsonStringify(self: Duration, stringify: *std.json.Stringify) std.Io.Writer.Error!void {
        const secs = self.nanoseconds / 1_000_000_000;
        const nanos = self.nanoseconds % 1_000_000_000;
        var buffer: [64]u8 = undefined;
        const human = std.fmt.bufPrint(&buffer, "{d:.6}s", .{
            @as(f64, @floatFromInt(secs)) + @as(f64, @floatFromInt(nanos)) / 1_000_000_000,
        }) catch unreachable;
        if (self.sorted) {
            try stringify.write(.{ .human = human, .nanos = nanos, .secs = secs });
        } else try stringify.write(.{ .secs = secs, .nanos = nanos, .human = human });
    }
};

pub const WireStats = struct {
    stats: JsonStats,
    sorted: bool = false,

    pub fn jsonStringify(self: WireStats, stringify: *std.json.Stringify) std.Io.Writer.Error!void {
        const stats = self.stats;
        const elapsed = Duration{ .nanoseconds = stats.elapsed_ns, .sorted = self.sorted };
        if (self.sorted) {
            try stringify.write(.{
                .bytes_printed = stats.bytes_printed,
                .bytes_searched = stats.bytes_searched,
                .elapsed = elapsed,
                .matched_lines = stats.matched_lines,
                .matches = stats.matches,
                .searches = stats.searches,
                .searches_with_match = stats.searches_with_match,
            });
        } else try stringify.write(.{
            .elapsed = elapsed,
            .searches = stats.searches,
            .searches_with_match = stats.searches_with_match,
            .bytes_searched = stats.bytes_searched,
            .bytes_printed = stats.bytes_printed,
            .matched_lines = stats.matched_lines,
            .matches = stats.matches,
        });
    }
};
