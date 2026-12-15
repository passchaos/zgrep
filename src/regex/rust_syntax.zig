//! Check Rust source syntax before names/Unicode lowering generates regexz
//! extensions. regexz remains the parser and compiler: this scanner only
//! excludes syntax its PCRE mode accepts and checks escaped Unicode scalars.
//! It does not parse repetitions, ranges, property names or capture names.
//! In particular, Rust permits nested repetitions such as `a++` and `a**`.
const std = @import("std");

pub const Error = std.mem.Allocator.Error || error{InvalidRegex};
pub const Inspection = struct {
    has_anchors: bool = false,
    has_crlf_anchors: bool = false,
    has_absolute_anchors: bool = false,
};

/// Validate the original, non-fixed-string pattern, before any adapter adds
/// lookaround/atomic groups or rewrites names. The initial `x` state is off,
/// as in Matcher.Options; inline flags can enable it in any group scope.
/// Most patterns allocate nothing. Only nesting beyond 64 groups needs the
/// allocator, and all temporary storage is released on success or failure.
pub fn validate(allocator: std.mem.Allocator, pattern: []const u8) Error!void {
    _ = try inspect(allocator, pattern);
}

/// Inspect source assertions while performing the same syntax validation.
/// Generated regexz guards never enter this scanner.
pub fn inspect(allocator: std.mem.Allocator, pattern: []const u8) Error!Inspection {
    return inspectWithCRLF(allocator, pattern, false);
}

pub fn inspectWithCRLF(allocator: std.mem.Allocator, pattern: []const u8, crlf: bool) Error!Inspection {
    if (!std.unicode.utf8ValidateSlice(pattern)) return error.InvalidRegex;
    var scanner: Scanner = .{ .allocator = allocator, .pattern = pattern, .crlf = crlf };
    defer scanner.scopes.overflow.deinit(allocator);
    try scanner.run();
    return scanner.inspection;
}

const Scope = struct { extended: bool, crlf: bool, multiline: bool };
const Scopes = struct {
    local: [64]Scope = undefined,
    overflow: std.ArrayList(Scope) = .empty,
    depth: usize = 0,

    fn push(self: *Scopes, allocator: std.mem.Allocator, scope: Scope) Error!void {
        if (self.depth < self.local.len) {
            self.local[self.depth] = scope;
        } else {
            try self.overflow.append(allocator, scope);
        }
        self.depth += 1;
    }

    fn pop(self: *Scopes) Error!Scope {
        if (self.depth == 0) return error.InvalidRegex;
        self.depth -= 1;
        return if (self.depth < self.local.len) self.local[self.depth] else self.overflow.pop().?;
    }
};

const Scanner = struct {
    allocator: std.mem.Allocator,
    pattern: []const u8,
    at: usize = 0,
    extended: bool = false,
    crlf: bool = false,
    multiline: bool = true,
    inspection: Inspection = .{},
    class_depth: usize = 0,
    scopes: Scopes = .{},

    fn peek(self: *const Scanner) ?u8 {
        return if (self.at < self.pattern.len) self.pattern[self.at] else null;
    }

    fn runeLength(self: *const Scanner) usize {
        return std.unicode.utf8ByteSequenceLength(self.pattern[self.at]) catch unreachable;
    }

    fn run(self: *Scanner) Error!void {
        while (self.at < self.pattern.len) {
            self.skipIgnored();
            const byte = self.peek() orelse break;
            switch (byte) {
                '\\' => try self.escape(),
                '[' => self.classOpen(),
                ']' => {
                    if (self.class_depth != 0) self.class_depth -= 1;
                    self.at += 1;
                },
                '(' => if (self.class_depth == 0) try self.groupOpen() else {
                    self.at += 1;
                },
                ')' => if (self.class_depth == 0) {
                    const scope = try self.scopes.pop();
                    self.extended = scope.extended;
                    self.crlf = scope.crlf;
                    self.multiline = scope.multiline;
                    self.at += 1;
                } else {
                    self.at += 1;
                },
                '^', '$' => {
                    if (self.class_depth == 0) {
                        self.inspection.has_anchors = true;
                        self.inspection.has_crlf_anchors = self.inspection.has_crlf_anchors or (self.crlf and self.multiline);
                        self.inspection.has_absolute_anchors = self.inspection.has_absolute_anchors or !self.multiline;
                    }
                    self.at += 1;
                },
                else => self.at += self.runeLength(),
            }
        }
        if (self.class_depth != 0 or self.scopes.depth != 0) return error.InvalidRegex;
    }

    /// Rust's x mode also ignores whitespace/comments in character classes
    /// and between hex digits. Comments end only at LF or end of pattern.
    fn skipIgnored(self: *Scanner) void {
        if (!self.extended) return;
        while (self.at < self.pattern.len) {
            if (self.pattern[self.at] == '#') {
                self.at = if (std.mem.indexOfScalarPos(u8, self.pattern, self.at, '\n')) |end| end + 1 else self.pattern.len;
                continue;
            }
            const len = self.runeLength();
            const rune = std.unicode.utf8Decode(self.pattern[self.at..][0..len]) catch unreachable;
            if (!whitespace(rune)) return;
            self.at += len;
        }
    }

    /// Consume the special prefix of each nested class. A leading ] is a
    /// literal unless leading - characters have already supplied an item.
    /// POSIX classes are balanced by the same bracket counter; parentheses
    /// and inline-flag-looking text inside a class remain literal characters.
    fn classOpen(self: *Scanner) void {
        self.class_depth += 1;
        self.at += 1;
        self.skipIgnored();
        if (self.peek() == '^') {
            self.at += 1;
            self.skipIgnored();
        }
        var has_dash = false;
        while (self.peek() == '-') {
            has_dash = true;
            self.at += 1;
            self.skipIgnored();
        }
        if (!has_dash and self.peek() == ']') self.at += 1;
    }

    fn groupOpen(self: *Scanner) Error!void {
        self.at += 1;
        // Rust permits ignored text immediately after an opening parenthesis,
        // but not inside the contiguous ?P< / ?< prefix or flag list.
        self.skipIgnored();
        const first = self.peek() orelse return error.InvalidRegex;
        if (first != '?') {
            if (first == '*') return error.InvalidRegex; // PCRE control verbs.
            try self.pushScope();
            return;
        }
        self.at += 1;
        if (self.peek() == 'P') {
            self.at += 1;
            if (self.peek() != '<') return error.InvalidRegex; // (?P=...) / (?P>...).
            self.at += 1;
            try self.captureName();
            try self.pushScope();
            return;
        }
        if (self.peek() == '<') {
            self.at += 1;
            if (self.peek() == '=' or self.peek() == '!' or self.peek() == '*') return error.InvalidRegex;
            try self.captureName();
            try self.pushScope();
            return;
        }
        try self.flags();
    }

    /// Name contents belong to the existing name adapter/parser. Skipping
    /// them as one token preserves legal names such as foo.bar[0] and avoids
    /// interpreting their brackets as classes. The name cannot be empty.
    fn captureName(self: *Scanner) Error!void {
        const end = std.mem.indexOfScalarPos(u8, self.pattern, self.at, '>') orelse return error.InvalidRegex;
        if (end == self.at) return error.InvalidRegex;
        self.at = end + 1;
    }

    fn pushScope(self: *Scanner) Error!void {
        try self.scopes.push(self.allocator, .{ .extended = self.extended, .crlf = self.crlf, .multiline = self.multiline });
    }

    /// Only Rust flags are accepted. This also rejects lookaround, atomic,
    /// conditional, branch-reset, recursion, comment and single-quote groups.
    /// (?R) is a valid Rust CRLF flag, even though PCRE uses it for recursion.
    fn flags(self: *Scanner) Error!void {
        var seen: u8 = 0;
        var negative = false;
        var dangling = false;
        var extended = self.extended;
        var crlf = self.crlf;
        var multiline = self.multiline;
        while (self.peek()) |byte| {
            if (byte == ':' or byte == ')') {
                if (dangling or (byte == ')' and seen == 0)) return error.InvalidRegex;
                if (byte == ':') try self.pushScope();
                self.extended = extended;
                self.crlf = crlf;
                self.multiline = multiline;
                self.at += 1;
                return;
            }
            self.at += 1;
            if (byte == '-') {
                if (negative) return error.InvalidRegex;
                negative = true;
                dangling = true;
                continue;
            }
            const bit: u8 = switch (byte) {
                'i' => 1 << 0,
                'm' => 1 << 1,
                's' => 1 << 2,
                'U' => 1 << 3,
                'u' => 1 << 4,
                'R' => 1 << 5,
                'x' => 1 << 6,
                else => return error.InvalidRegex,
            };
            if (seen & bit != 0) return error.InvalidRegex;
            seen |= bit;
            dangling = false;
            if (byte == 'x') extended = !negative;
            if (byte == 'R') crlf = !negative;
            if (byte == 'm') multiline = !negative;
        }
        return error.InvalidRegex;
    }

    fn escape(self: *Scanner) Error!void {
        self.at += 1;
        const byte = self.peek() orelse return error.InvalidRegex;
        self.at += 1;
        switch (byte) {
            'x', 'u', 'U' => try self.hex(byte),
            'p', 'P' => try self.property(),
            'A', 'z', 'b', 'B', '<', '>' => {
                // Rust assertions cannot be used as class elements. regexz
                // accepts [\b] as a PCRE backspace literal instead.
                if (self.class_depth != 0) return error.InvalidRegex;
                if (byte == 'A' or byte == 'z') {
                    self.inspection.has_anchors = true;
                    self.inspection.has_absolute_anchors = true;
                }
            },
            'a', 'f', 't', 'n', 'r', 'v', 'd', 'D', 's', 'S', 'w', 'W' => {},
            else => {
                // Rust reserves every other ASCII letter/digit and all
                // non-ASCII escapes. This excludes backreferences, \Q/\E,
                // \K, \C, \R, \G, \Z, \N, \h, \e and \c extensions.
                if (byte >= 128 or std.ascii.isAlphanumeric(byte)) return error.InvalidRegex;
            },
        }
    }

    fn hex(self: *Scanner, kind: u8) Error!void {
        self.skipIgnored();
        const braced = self.peek() == '{';
        if (braced) self.at += 1;
        const digits: usize = switch (kind) {
            'x' => 2,
            'u' => 4,
            'U' => 8,
            else => unreachable,
        };
        var count: usize = 0;
        var value: u32 = 0;
        while (true) {
            self.skipIgnored();
            const byte = self.peek() orelse return error.InvalidRegex;
            if (braced and byte == '}') {
                if (count == 0) return error.InvalidRegex;
                self.at += 1;
                break;
            }
            const digit = std.fmt.charToDigit(byte, 16) catch return error.InvalidRegex;
            // A scalar can never grow back into range, so this also bounds
            // arbitrarily long braced escapes without integer overflow.
            value = value * 16 + digit;
            if (value > 0x10ffff) return error.InvalidRegex;
            self.at += 1;
            count += 1;
            if (!braced and count == digits) break;
        }
        if (value >= 0xd800 and value <= 0xdfff) return error.InvalidRegex;
    }

    /// Property contents have their own grammar in regexz. Consume the token
    /// so punctuation in a property cannot change the surrounding scope.
    fn property(self: *Scanner) Error!void {
        self.skipIgnored();
        const byte = self.peek() orelse return error.InvalidRegex;
        if (byte != '{') {
            if (byte == '\\') return error.InvalidRegex;
            const len = std.unicode.utf8ByteSequenceLength(byte) catch unreachable;
            self.at += len;
            return;
        }
        self.at += 1;
        while (true) {
            self.skipIgnored();
            const current = self.peek() orelse return error.InvalidRegex;
            self.at += self.runeLength();
            if (current == '}') return;
        }
    }
};

/// Unicode White_Space, matching Rust char::is_whitespace for x mode.
fn whitespace(rune: u21) bool {
    return switch (rune) {
        0x09...0x0d, 0x20, 0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => true,
        else => false,
    };
}

test "Rust source excludes PCRE groups and escapes even in byte scopes" {
    const patterns = [_][]const u8{
        "(?=foo)foo",     "(?!foo)bar",  "(?<=a)foo",        "(?<!a)foo",     "(?<*a)foo",       "(?*a)foo",
        "(foo)\\1",       "\\0",         "[\\7]",            "(?<x>a)\\k<x>", "(?<x>a)\\g{x}",   "(?<x>a)(?P=x)",
        "(?>foo)",        "(?|(a)|(b))", "(a)?(?(1)b|c)",    "(?(DEFINE)a)",  "(?0)",            "(?1)",
        "(?-1)",          "(?+1)",       "(?&x)",            "(?P>x)",        "foo\\Kbar",       "\\Qfoo\\E",
        "(?#comment)foo", "(?'x'a)",     "(*SKIP)foo",       "(*UTF)foo",     "(?C1)foo",        "(?[a])",
        "(?J:a)",         "(?n:a)",      "(?r:a)",           "(?xx:a)",       "(?ii:a)",         "(?i-i:a)",
        "(?i-:a)",        "(?--i:a)",    "(?)",              "(?-)",          "\\C",             "\\R",
        "\\G",            "\\Z",         "\\N{U+0041}",      "\\h",           "\\e",             "\\cA",
        "\\q",            "[\\b]",       "(?-u:(?=foo)foo)", "(?-u:(a)\\1)",  "(?x)(?-x:(?#a))", "(?x)(?-x:\\Qfoo\\E)",
    };
    for (patterns) |pattern| try std.testing.expectError(error.InvalidRegex, validate(std.testing.allocator, pattern));
}

test "Rust escaped scalars reject surrogate and out-of-range values" {
    const patterns = [_][]const u8{
        "\\x{D800}", "\\x{dfff}", "[\\x{DABC}]", "(?-u:\\x{D800})",                 "\\uD800",               "\\U0000DFFF",
        "\\u{D800}", "\\U{D800}", "\\x{110000}", "\\U00110000",                     "\\x{FFFFFFFFFFFFFFFF}", "\\x{}",
        "\\xG0",     "\\u123",    "\\U1234567",  "(?x)\\x{d # (?=ignored)\n8 0 0}", "(?x)[\\u{d 8 0 0}]",
    };
    for (patterns) |pattern| try std.testing.expectError(error.InvalidRegex, validate(std.testing.allocator, pattern));
    const valid = [_][]const u8{
        "\\x00",                       "\\xFF",       "\\uD7FF",          "\\uE000",               "\\U0010FFFF", "\\x{10ffff}", "[\\x{d7ff}-\\x{e000}]",
        "\\x{0000000000000000000041}", "(?x)\\x 4 1", "(?x)\\u{d 7 f f}", "(?x)\\x{4#ignored\n1}",
    };
    for (valid) |pattern| try validate(std.testing.allocator, pattern);
}

test "Rust classes names comments and scoped flags preserve legal syntax" {
    const patterns = [_][]const u8{
        "(?R)a",                           "(?imsUuRx:a)",                     "(?-imsUuRx:a)",               "a++",                       "a**",                    "a?+",                "a{2}{3}",                     "(?:)",                         "()",
        "\\(\\?=a\\)",                     "\\\\Q",                            "\\\\x\\{D800\\}",             "[()(?=a)]",                 "[]()(?=a)]",             "[-()(?=a)]",         "[^]()(?=a)]",                 "[[a-z]&&[()(?=a)]]",           "[[:alpha:]()(?=a)]",
        "[\\[\\]()(?=a)]",                 "(?<foo.bar[0]>a)",
        "(?P<名字.甲[0]>a)",
        "(?x)a#(?=foo) \\Q \\x{D800}\n b", "(?x)[a# (?=foo) \\Q \\x{D800}\n]", "(?x)\\#(?-x:#)(?x:b#\\K\n)c", "(?x)( #ignored \\Q\n ?:a)", "(?x:[a#\\Q\n])#literal", "(?x:[a])\\#(?-x:#)", "(?x)[\u{a0}a\u{2003}#\\K\n]", "(?x)\\p{A l p h a b e t i c}", "\\<a\\>",
        "\\b{start}a\\b{end}",             "[(?x)#a]",
        "(?x)名字(?:a)",
    };
    var storage: [0]u8 = .{};
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    for (patterns) |pattern| try validate(fixed.allocator(), pattern);
    try std.testing.expectError(error.InvalidRegex, validate(fixed.allocator(), "(?x:a)(?=b)"));
    try std.testing.expectError(error.InvalidRegex, validate(fixed.allocator(), "(?x:[a#ignored\n])\\Q"));
    try std.testing.expectError(error.InvalidRegex, validate(fixed.allocator(), "(?x:(?-x:a))\\Q"));
    try std.testing.expectError(error.InvalidRegex, validate(fixed.allocator(), "(?x)( #ignored\n ?=a)"));
    try std.testing.expectError(error.InvalidRegex, validate(fixed.allocator(), "\xed\xa0\x80"));
}

fn allocationScenario(allocator: std.mem.Allocator) !void {
    try validate(allocator, "(" ** 192 ++ "(?x)a#ignored (?=b)\\Q\n" ++ ")" ** 192);
    validate(allocator, "(" ** 192 ++ "\\x{D800}" ++ ")" ** 192) catch |err| switch (err) {
        error.InvalidRegex => return,
        error.OutOfMemory => return err,
    };
    return error.TestExpectedError;
}

test "Rust source nesting releases overflow storage on allocation and syntax errors" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationScenario, .{});
}

test "Rust source inspection distinguishes anchors from classes escapes and x comments" {
    for ([_][]const u8{ "^a$", "\\Afoo\\z", "(?x:a# ignored ^ $\n)(?-x:^b)", "(?-u:a$)" }) |pattern| {
        try std.testing.expect((try inspect(std.testing.allocator, pattern)).has_anchors);
    }
    for ([_][]const u8{ "[a^$]", "[\\^\\$]", "\\^a\\$", "\\bfoo\\B", "(?x:a# ^ $ \\A \\z\n b)" }) |pattern| {
        try std.testing.expect(!(try inspect(std.testing.allocator, pattern)).has_anchors);
    }
    for ([_][]const u8{ "(?Rm:^a$)", "(?R:^a$)(?-R:^b$)" }) |pattern| {
        try std.testing.expect((try inspect(std.testing.allocator, pattern)).has_crlf_anchors);
    }
    for ([_][]const u8{ "(?R-m:^a$)", "(?R:\\Afoo\\z)", "(?R:a)(?-R:^b$)" }) |pattern| {
        const value = try inspect(std.testing.allocator, pattern);
        try std.testing.expect(value.has_anchors);
        try std.testing.expect(!value.has_crlf_anchors);
    }
    try std.testing.expect((try inspectWithCRLF(std.testing.allocator, "^a$", true)).has_crlf_anchors);
    try std.testing.expect(!(try inspectWithCRLF(std.testing.allocator, "(?-R:^a$)", true)).has_crlf_anchors);
}

test "Rust source inspection records absolute anchors and restores m scopes" {
    for ([_][]const u8{ "\\Afoo", "foo\\z", "(?-m:^foo$)", "(?m:foo)(?-m:^bar)", "(?-m:^foo)(?m:bar$)" }) |pattern| {
        try std.testing.expect((try inspect(std.testing.allocator, pattern)).has_absolute_anchors);
    }
    for ([_][]const u8{ "^foo$", "(?Rm:^foo$)", "(?-m:foo)(?m:^bar$)", "(?-m:foo)^bar", "[a^$]", "\\^foo\\$", "(?x:foo# \\A \\z ^ $\n)" }) |pattern| {
        try std.testing.expect(!(try inspect(std.testing.allocator, pattern)).has_absolute_anchors);
    }
}
