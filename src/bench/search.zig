//! In-process search timings: file I/O, matcher compilation and JSON output
//! are outside every sample. Prepared bytes are already UTF-8, without a BOM.
const std = @import("std");
const zgrep = @import("zgrep");

const Parameters = struct {
    patterns: []const []const u8,
    fixed_strings: bool = true,
    case_insensitive: bool = false,
};
const Counts = struct { matched_lines: u64, matches: u64 };
const Sample = struct { ns: u64, matched_lines: u64, matches: u64 };

fn parameters(mode: []const u8) !Parameters {
    if (std.mem.eql(u8, mode, "literal-rare")) return .{ .patterns = &.{"needle"} };
    if (std.mem.eql(u8, mode, "literal-dense")) return .{ .patterns = &.{"alpha"} };
    if (std.mem.eql(u8, mode, "literal-absent")) return .{ .patterns = &.{"zgrep_absent_marker"} };
    if (std.mem.eql(u8, mode, "literal-multi")) return .{ .patterns = &.{ "needle", "token" } };
    if (std.mem.eql(u8, mode, "multi-absent-first")) return .{ .patterns = &.{ "__absent_marker__", "needle" } };
    if (std.mem.eql(u8, mode, "regex-dense")) return .{ .patterns = &.{"token[0-9]+"}, .fixed_strings = false };
    if (std.mem.eql(u8, mode, "unicode-literal")) return .{ .patterns = &.{"猫"} };
    if (std.mem.eql(u8, mode, "unicode-regex")) return .{ .patterns = &.{"猫|café"}, .fixed_strings = false };
    if (std.mem.eql(u8, mode, "unicode-fold")) return .{ .patterns = &.{ "élan", "σ", "k" }, .case_insensitive = true };
    return error.UnknownMode;
}

fn expectedCounts(init: std.process.Init) !?Counts {
    const lines = init.environ_map.get("ZGREP_BENCH_EXPECTED_LINES");
    const matches = init.environ_map.get("ZGREP_BENCH_EXPECTED_MATCHES");
    if (lines == null and matches == null) return null;
    return .{
        .matched_lines = try std.fmt.parseInt(u64, lines orelse return error.IncompleteOracle, 10),
        .matches = try std.fmt.parseInt(u64, matches orelse return error.IncompleteOracle, 10),
    };
}

fn sameCounts(left: Counts, right: Counts) bool {
    return left.matched_lines == right.matched_lines and left.matches == right.matches;
}

pub fn main(init: std.process.Init) void {
    const status = run(init) catch |err| blk: {
        var message_buffer: [256]u8 = undefined;
        const message = std.fmt.bufPrint(&message_buffer, "zgrep-library-bench: {s}\n", .{@errorName(err)}) catch "zgrep-library-bench: error\n";
        std.Io.File.stderr().writeStreamingAll(init.io, message) catch {};
        break :blk @as(u8, 2);
    };
    std.process.exit(status);
}

fn run(init: std.process.Init) !u8 {
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
    defer args.deinit();
    _ = args.next();
    const path = args.next() orelse return error.MissingFile;
    var output_buffer: [4096]u8 = undefined;
    var output = std.Io.File.stdout().writerStreaming(init.io, &output_buffer);
    if (std.mem.eql(u8, path, "--version")) {
        if (args.next() != null) return error.UnexpectedArgument;
        try output.interface.writeAll("zgrep-library-bench 0.1.0 (Zig 0.16)\n");
        try output.interface.flush();
        return 0;
    }
    const mode = args.next() orelse return error.MissingMode;
    const iterations = try std.fmt.parseInt(usize, args.next() orelse return error.MissingIterations, 10);
    if (iterations < 5) return error.TooFewIterations;
    if (args.next() != null) return error.UnexpectedArgument;
    const params = try parameters(mode);
    const oracle = try expectedCounts(init);

    const input = try std.Io.Dir.cwd().readFileAlloc(init.io, path, init.gpa, .unlimited);
    defer init.gpa.free(input);
    var matcher = try zgrep.Matcher.init(init.gpa, params.patterns, .{
        .fixed_strings = params.fixed_strings,
        .case_insensitive = params.case_insensitive,
        .unicode = true,
    });
    defer matcher.deinit();
    const searcher = zgrep.Searcher.init(init.gpa, .{
        .count_matches = true,
        .binary = .text,
        .bom_sniffing = false,
        .line_number = false,
    });
    const samples = try init.gpa.alloc(Sample, iterations);
    defer init.gpa.free(samples);

    const warmup_stats = try searcher.searchDecodedSlice(&matcher, input, null);
    const warmup: Counts = .{ .matched_lines = warmup_stats.matched_lines, .matches = warmup_stats.matches };
    const expected = oracle orelse warmup;
    var mismatch = !sameCounts(warmup, expected);
    var completed: usize = 0;
    while (!mismatch and completed < iterations) {
        std.mem.doNotOptimizeAway(input);
        const started = std.Io.Clock.awake.now(init.io);
        const stats = try searcher.searchDecodedSlice(&matcher, input, null);
        const elapsed = started.durationTo(std.Io.Clock.awake.now(init.io)).nanoseconds;
        std.mem.doNotOptimizeAway(stats);
        samples[completed] = .{
            .ns = @intCast(@max(0, elapsed)),
            .matched_lines = stats.matched_lines,
            .matches = stats.matches,
        };
        completed += 1;
        mismatch = !sameCounts(.{ .matched_lines = stats.matched_lines, .matches = stats.matches }, expected);
    }
    try std.json.Stringify.value(.{
        .mode = mode,
        .bytes = input.len,
        .samples = samples[0..completed],
        .warmup = warmup,
        .expected = expected,
        .@"error" = @as(?[]const u8, if (mismatch) "count_mismatch" else null),
    }, .{}, &output.interface);
    try output.interface.writeByte('\n');
    try output.interface.flush();
    return if (mismatch) 2 else 0;
}
