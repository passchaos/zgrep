//! Map Rust capture-name punctuation to names accepted by regexz.
const std = @import("std");
const regexz = @import("regexz");
const unicode = regexz.model.unicode;

const Alias = struct {
    original: []const u8,
    internal: [48]u8,
    len: usize,
};
pub const Mapped = struct {
    source: []const u8,
    owned: ?[]u8 = null,
    aliases: []Alias = &.{},

    pub fn deinit(self: *Mapped, allocator: std.mem.Allocator) void {
        if (self.owned) |bytes| allocator.free(bytes);
        allocator.free(self.aliases);
    }

    pub fn restore(self: Mapped, regex: *regexz.Regex) !void {
        for (@constCast(regex.program.group_names)) |*name| {
            for (self.aliases) |alias| {
                if (std.mem.eql(u8, name.name, alias.internal[0..alias.len])) {
                    if (!validName(alias.original)) return error.InvalidRegex;
                    name.name = try regex.arena.allocator().dupe(u8, alias.original);
                    break;
                }
            }
        }
    }
};

pub fn lower(allocator: std.mem.Allocator, pattern: []const u8) !Mapped {
    var aliases: std.ArrayList(Alias) = .empty;
    errdefer aliases.deinit(allocator);
    var at: usize = 0;
    while (at < pattern.len) {
        if (header(pattern, at, false)) |span| {
            const original = pattern[span.start..span.end];
            if (std.mem.indexOfAny(u8, original, ".[]") != null and findAlias(aliases.items, original) == null) {
                var alias: Alias = .{ .original = original, .internal = undefined, .len = 0 };
                var index = aliases.items.len;
                while (true) : (index += 1) {
                    const generated = try std.fmt.bufPrint(&alias.internal, "zgrep_internal_capture_{d}", .{index});
                    alias.len = generated.len;
                    if (std.mem.indexOf(u8, pattern, generated) == null) break;
                }
                try aliases.append(allocator, alias);
            }
            at = span.end + 1;
            continue;
        }
        at = skipToken(pattern, at);
    }
    if (aliases.items.len == 0) return .{ .source = pattern };

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    at = 0;
    var copied: usize = 0;
    while (at < pattern.len) {
        if (header(pattern, at, true)) |span| {
            if (findAlias(aliases.items, pattern[span.start..span.end])) |alias| {
                try out.appendSlice(allocator, pattern[copied..span.start]);
                try out.appendSlice(allocator, alias.internal[0..alias.len]);
                copied = span.end;
            }
            at = span.end + 1;
            continue;
        }
        at = skipToken(pattern, at);
    }
    try out.appendSlice(allocator, pattern[copied..]);
    const owned = try out.toOwnedSlice(allocator);
    errdefer allocator.free(owned);
    return .{ .source = owned, .owned = owned, .aliases = try aliases.toOwnedSlice(allocator) };
}

const Span = struct { start: usize, end: usize };
fn header(pattern: []const u8, at: usize, references: bool) ?Span {
    const rest = pattern[at..];
    var start: usize = undefined;
    var close: u8 = '>';
    if (std.mem.startsWith(u8, rest, "(?P<")) start = at + 4 else if (std.mem.startsWith(u8, rest, "(?<") and rest.len > 3 and rest[3] != '=' and rest[3] != '!') start = at + 3 else if (std.mem.startsWith(u8, rest, "(?'")) {
        start = at + 3;
        close = '\'';
    } else if (references and std.mem.startsWith(u8, rest, "(?P=")) {
        start = at + 4;
        close = ')';
    } else if (references and rest.len >= 3 and rest[0] == '\\' and (rest[1] == 'k' or rest[1] == 'g') and (rest[2] == '<' or rest[2] == '\'')) {
        start = at + 3;
        close = if (rest[2] == '<') '>' else '\'';
    } else return null;
    const end = std.mem.indexOfScalarPos(u8, pattern, start, close) orelse return null;
    return .{ .start = start, .end = end };
}

fn findAlias(aliases: []const Alias, name: []const u8) ?Alias {
    for (aliases) |alias| if (std.mem.eql(u8, alias.original, name)) return alias;
    return null;
}

fn skipToken(pattern: []const u8, at: usize) usize {
    if (pattern[at] == '\\') return @min(at + 2, pattern.len);
    if (pattern[at] != '[') return at + 1;
    var depth: usize = 1;
    var end = at + 1;
    while (end < pattern.len) : (end += 1) {
        if (pattern[end] == '\\') {
            end += 1;
            continue;
        }
        if (pattern[end] == '[') depth += 1;
        if (pattern[end] == ']') {
            depth -= 1;
            if (depth == 0) return end + 1;
        }
    }
    return pattern.len;
}

fn inSet(set: anytype, rune: u21) bool {
    for (0..set.count) |index| {
        const range = set.range(index);
        if (rune >= range.first and rune <= range.last) return true;
    }
    return false;
}

fn validName(name: []const u8) bool {
    var at: usize = 0;
    while (at < name.len) {
        const first = at == 0;
        const len = std.unicode.utf8ByteSequenceLength(name[at]) catch return false;
        if (len > name.len - at) return false;
        const rune = std.unicode.utf8Decode(name[at..][0..len]) catch return false;
        const valid = if (rune < 128)
            std.ascii.isAlphabetic(@intCast(rune)) or rune == '_' or (!first and (std.ascii.isDigit(@intCast(rune)) or rune == '.' or rune == '[' or rune == ']'))
        else
            inSet(unicode.lookupProperty("Alphabetic").?, rune) or (!first and inSet(unicode.lookup("N").?, rune));
        if (!valid) return false;
        at += len;
    }
    return at != 0;
}
