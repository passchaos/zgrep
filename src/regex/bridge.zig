//! Compose typed Rust atoms with matcher options without adding VM syntax.
const std = @import("std");
const regexz = @import("regexz");
const flags = @import("unicode_flags.zig");

pub const Options = struct {
    insensitive: bool,
    word: bool,
    whole_line: bool,
    unicode: bool,
    crlf: bool,
    terminator: u8,
};

/// Rust regex-syntax accepts u32 counted repetitions, 249 source groups under
/// RG's synthetic wrapper, and flat alternations far beyond the PCRE defaults.
/// Resource limits stay finite: the native IR byte cap mirrors RG's 100 MiB
/// NFA budget, and the same number bounds the estimated byte expansion of
/// ordinary rune programs so compact rune IR does not accept repetitions that
/// ripgrep's byte-expanded NFA rejects. Instruction/node counts are explicit
/// policy bounds, not byte-identical to regex-automata's layout.
pub fn compileLimits(native: bool) regexz.Limits {
    _ = native;
    return .{
        .syntax = .rust,
        .unicode_perl_classes = true,
        .dollar_endonly = true,
        .max_pattern_bytes = 16 * 1024 * 1024,
        .max_nodes = 1 << 20,
        .max_instructions = 1 << 24,
        .max_native_program_bytes = 100 * 1024 * 1024,
        .max_depth = 249,
        .max_repeat = std.math.maxInt(u32),
        .max_ranges = 1 << 16,
    };
}

pub const Source = struct {
    bytes: []u8,
    atoms: []regexz.AtomSpan,

    pub fn deinit(self: *Source, allocator: std.mem.Allocator) void {
        allocator.free(self.bytes);
        allocator.free(self.atoms);
    }

    pub fn bridge(self: Source, config: regexz.source_bridge.Config) regexz.SourceBridge {
        return .{ .source = self.bytes, .atoms = self.atoms, .config = config };
    }
};

pub fn init(allocator: std.mem.Allocator, lowered: flags.Bridged, options: Options) !Source {
    var source: std.ArrayList(u8) = .empty;
    errdefer source.deinit(allocator);
    var atoms: std.ArrayList(regexz.AtomSpan) = .empty;
    errdefer atoms.deinit(allocator);
    try source.appendSlice(allocator, "(?m)");
    if (options.insensitive) try source.appendSlice(allocator, "(?i)");
    const word = options.word and !options.whole_line;
    if (options.whole_line) try assertion(allocator, &source, &atoms, .{
        .kind = if (options.crlf) .start_crlf else .start_line,
        .terminator = options.terminator,
    }) else if (word) try assertion(allocator, &source, &atoms, .{
        .kind = if (options.unicode) .word_start_half_unicode else .word_start_half_ascii,
    });
    const wrapped = word or options.whole_line;
    if (wrapped) try source.appendSlice(allocator, "(?:");
    const shift = source.items.len;
    try source.appendSlice(allocator, lowered.bytes);
    for (lowered.atoms) |atom| try atoms.append(allocator, .{
        .start = shift + atom.start,
        .end = shift + atom.end,
        .atom = atom.atom,
    });
    if (wrapped) try source.append(allocator, ')');
    if (options.whole_line) try assertion(allocator, &source, &atoms, .{
        .kind = if (options.crlf) .end_crlf else .end_line,
        .terminator = options.terminator,
    }) else if (word) try assertion(allocator, &source, &atoms, .{
        .kind = if (options.unicode) .word_end_half_unicode else .word_end_half_ascii,
    });
    const bytes = try source.toOwnedSlice(allocator);
    errdefer allocator.free(bytes);
    return .{ .bytes = bytes, .atoms = try atoms.toOwnedSlice(allocator) };
}

fn assertion(allocator: std.mem.Allocator, source: *std.ArrayList(u8), atoms: *std.ArrayList(regexz.AtomSpan), value: regexz.native_types.Assertion) !void {
    const start = source.items.len;
    try source.append(allocator, '.');
    try atoms.append(allocator, .{ .start = start, .end = start + 1, .atom = .{ .assertion = value } });
}

test "bridge matcher prefixes shift exact typed atoms without changing capture numbers" {
    var lowered = try flags.lowerBridged(std.testing.allocator, "(?-u:(?P<raw>\\xFF))(?P<tail>a)", .{ .unicode = true, .insensitive = true, .dotall = false, .crlf = false });
    defer lowered.deinit(std.testing.allocator);
    var source = try init(std.testing.allocator, lowered, .{ .insensitive = true, .word = true, .whole_line = false, .unicode = true, .crlf = false, .terminator = '\n' });
    defer source.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.startsWith(u8, source.bytes, "(?m)(?i)"));
    for (source.atoms) |atom| try std.testing.expectEqualStrings(".", source.bytes[atom.start..atom.end]);
    try std.testing.expectEqual(regexz.native_types.Kind.word_start_half_unicode, source.atoms[0].atom.assertion.kind);
    try std.testing.expectEqual(regexz.native_types.Kind.word_end_half_unicode, source.atoms[source.atoms.len - 1].atom.assertion.kind);
    var regex = try regexz.Regex.initBridged(std.testing.allocator, source.bridge(.{ .line_ban = .{ .first = '\n' } }), .{ .unicode_perl_classes = true });
    defer regex.deinit();
    try std.testing.expect(regex.program.linear_bytes and !regex.program.extended);
    try std.testing.expect(regex.program.ucp_word == null);
    var captures = try regexz.Captures.init(std.testing.allocator, regex.program);
    defer captures.deinit(std.testing.allocator);
    const found = (try regex.findFrom(std.testing.allocator, "!\xffA!", 0, &captures)).?;
    try std.testing.expectEqual(@as(usize, 1), found.start);
    try std.testing.expectEqual(@as(usize, 3), found.end);
    try std.testing.expectEqualStrings("\xff", captures.group("!\xffA!", 1).?);
    try std.testing.expectEqualStrings("A", captures.group("!\xffA!", 2).?);
}

fn allocationScenario(allocator: std.mem.Allocator) !void {
    var lowered = try flags.lowerBridged(allocator, "(?-u:(?P<raw>\\xFF+))", .{ .unicode = true, .insensitive = false, .dotall = false, .crlf = false });
    defer lowered.deinit(allocator);
    var source = try init(allocator, lowered, .{ .insensitive = false, .word = true, .whole_line = true, .unicode = true, .crlf = true, .terminator = '\n' });
    defer source.deinit(allocator);
    var regex = try regexz.Regex.initBridged(allocator, source.bridge(.{ .line_ban = .{ .first = '\r', .second = '\n' } }), .{});
    defer regex.deinit();
    var captures = try regexz.Captures.init(allocator, regex.program);
    defer captures.deinit(allocator);
    const found = (try regex.findFrom(allocator, "\xff\xff\r\n", 0, &captures)).?;
    try std.testing.expectEqual(@as(usize, 2), found.end);
    try std.testing.expectEqualStrings("\xff\xff", captures.group("\xff\xff\r\n", 1).?);
}

test "bridge matcher owns shifted spans and typed line wrappers on every allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationScenario, .{});
}
