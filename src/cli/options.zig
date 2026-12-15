const std = @import("std");
const zgrep = @import("zgrep");
pub const TypeChange = union(enum) { add: []const u8, clear: []const u8, select: []const u8, negate: []const u8 };
pub const PatternSource = union(enum) { pattern: []const u8, file: []const u8 };

fn selectEncoding(options: *zgrep.SearchOptions, label: []const u8) !void {
    // These CLI modes are exact lowercase keywords. Named encodings use the
    // WHATWG registry's independent ASCII trimming and case folding.
    if (std.mem.eql(u8, label, "auto")) {
        options.encoding = null;
        options.bom_sniffing = true;
    } else if (std.mem.eql(u8, label, "none")) {
        options.encoding = null;
        options.bom_sniffing = false;
    } else {
        options.encoding = try zgrep.Encoding.forLabel(label);
        options.bom_sniffing = true;
    }
}

pub const Options = struct {
    allocator: std.mem.Allocator,
    patterns: std.ArrayList([]const u8) = .empty,
    pattern_files: std.ArrayList([]const u8) = .empty,
    pattern_sources: std.ArrayList(PatternSource) = .empty,
    paths: std.ArrayList([]const u8) = .empty,
    globs: std.ArrayList([]const u8) = .empty,
    iglobs: std.ArrayList([]const u8) = .empty,
    glob_cases: std.ArrayList(bool) = .empty,
    ignore_files: std.ArrayList([]const u8) = .empty,
    type_changes: std.ArrayList(TypeChange) = .empty,
    type_list: bool = false,
    glob_case_insensitive: bool = false,
    no_ignore_vcs: bool = false,
    unrestricted: usize = 0,
    match: zgrep.MatchOptions = .{},
    search: zgrep.SearchOptions = .{ .binary = .quit },
    input: zgrep.input.Options = .{ .mmap = .auto },
    binary_explicit: ?@FieldType(zgrep.SearchOptions, "binary") = null,
    walk: zgrep.walk.Options = .{ .custom_ignore_filenames = &.{".rgignore"} },
    mode: enum { lines, json, count, count_matches, files_with, files_without, files } = .lines,
    quiet: bool = false,
    statistics: bool = false,
    json_line_number: bool = true,
    replacement: ?[]const u8 = null,
    filename: ?bool = null,
    line_number: bool = false,
    byte_offset: bool = false,
    column: bool = false,
    only_matching: bool = false,
    null_filename: bool = false,
    no_messages: bool = false,
    help: bool = false,
    version: bool = false,
    threads: usize = 0,
    sort_path: bool = false,
    context_separator: ?[]const u8 = "--",
    owned_context_separator: ?[]u8 = null,

    pub fn init(allocator: std.mem.Allocator) Options {
        return .{ .allocator = allocator };
    }
    pub fn deinit(self: *Options) void {
        if (self.owned_context_separator) |bytes| self.allocator.free(bytes);
        self.patterns.deinit(self.allocator);
        self.pattern_files.deinit(self.allocator);
        self.pattern_sources.deinit(self.allocator);
        self.paths.deinit(self.allocator);
        self.globs.deinit(self.allocator);
        self.iglobs.deinit(self.allocator);
        self.glob_cases.deinit(self.allocator);
        self.ignore_files.deinit(self.allocator);
        self.type_changes.deinit(self.allocator);
    }
    pub fn addPattern(self: *Options, pattern: []const u8) !void {
        if (!std.unicode.utf8ValidateSlice(pattern)) return error.InvalidPatternUtf8;
        try self.patterns.ensureUnusedCapacity(self.allocator, 1);
        try self.pattern_sources.ensureUnusedCapacity(self.allocator, 1);
        self.patterns.appendAssumeCapacity(pattern);
        self.pattern_sources.appendAssumeCapacity(.{ .pattern = pattern });
    }
    pub fn addPatternFile(self: *Options, path: []const u8) !void {
        try self.pattern_files.ensureUnusedCapacity(self.allocator, 1);
        try self.pattern_sources.ensureUnusedCapacity(self.allocator, 1);
        self.pattern_files.appendAssumeCapacity(path);
        self.pattern_sources.appendAssumeCapacity(.{ .file = path });
    }
    pub fn parse(self: *Options, args: *std.process.Args.Iterator) !void {
        var positional = false;
        while (args.next()) |arg| {
            if (!positional and std.mem.eql(u8, arg, "--")) {
                positional = true;
                continue;
            }
            if (!positional and std.mem.startsWith(u8, arg, "--")) {
                const split = std.mem.indexOfScalar(u8, arg, '=');
                const name = arg[2..(split orelse arg.len)];
                const inline_value = if (split) |i| arg[i + 1 ..] else null;
                if (std.mem.eql(u8, name, "json")) {
                    self.mode = .json;
                    continue;
                }
                if (std.mem.eql(u8, name, "no-json")) {
                    if (self.mode == .json) self.mode = .lines;
                    continue;
                }
                if (std.mem.eql(u8, name, "stats")) {
                    self.statistics = true;
                    continue;
                }
                if (std.mem.eql(u8, name, "no-stats")) {
                    self.statistics = false;
                    continue;
                }
                if (std.mem.eql(u8, name, "no-config")) {
                    if (inline_value != null) return error.UnsupportedOption;
                    // This CLI does not load a ripgrep configuration file.
                    continue;
                }
                if (std.mem.eql(u8, name, "quiet")) {
                    self.quiet = true;
                    continue;
                }
                if (std.mem.eql(u8, name, "no-quiet")) {
                    self.quiet = false;
                    continue;
                }
                if (std.mem.eql(u8, name, "replace")) {
                    self.replacement = try value(args, inline_value);
                    continue;
                }
                if (std.mem.eql(u8, name, "context-separator")) {
                    try self.setContextSeparator(try value(args, inline_value));
                    continue;
                }
                if (std.mem.eql(u8, name, "no-context-separator")) {
                    if (self.owned_context_separator) |bytes| self.allocator.free(bytes);
                    self.owned_context_separator = null;
                    self.context_separator = null;
                    continue;
                }
                if (std.mem.eql(u8, name, "line-number")) {
                    self.line_number = true;
                    self.json_line_number = true;
                    continue;
                }
                if (std.mem.eql(u8, name, "no-line-number")) {
                    self.line_number = false;
                    self.json_line_number = false;
                    continue;
                }
                if (std.mem.eql(u8, name, "encoding")) {
                    try selectEncoding(&self.search, try value(args, inline_value));
                    continue;
                }
                if (std.mem.eql(u8, name, "no-encoding")) {
                    try selectEncoding(&self.search, "auto");
                    continue;
                }
                if (std.mem.eql(u8, name, "ignore-file")) {
                    try self.ignore_files.append(self.allocator, try value(args, inline_value));
                    continue;
                }
                if (std.mem.eql(u8, name, "iglob")) {
                    try self.iglobs.append(self.allocator, try value(args, inline_value));
                    continue;
                }
                if (std.mem.eql(u8, name, "glob-case-insensitive")) {
                    self.glob_case_insensitive = true;
                    continue;
                }
                if (std.mem.eql(u8, name, "no-glob-case-insensitive")) {
                    self.glob_case_insensitive = false;
                    continue;
                }
                if (std.mem.eql(u8, name, "ignore-file-case-insensitive")) {
                    self.walk.ignore_file_case_insensitive = true;
                    continue;
                }
                if (std.mem.eql(u8, name, "no-ignore-file-case-insensitive")) {
                    self.walk.ignore_file_case_insensitive = false;
                    continue;
                }
                if (std.mem.eql(u8, name, "no-ignore-parent")) {
                    self.walk.parents = false;
                    continue;
                }
                if (std.mem.eql(u8, name, "ignore-parent")) {
                    self.walk.parents = true;
                    continue;
                }
                if (std.mem.eql(u8, name, "no-ignore-dot")) {
                    self.walk.ignore = false;
                    self.walk.custom_ignore_filenames = &.{};
                    continue;
                }
                if (std.mem.eql(u8, name, "ignore-dot")) {
                    self.walk.ignore = true;
                    self.walk.custom_ignore_filenames = &.{".rgignore"};
                    continue;
                }
                if (std.mem.eql(u8, name, "no-ignore-vcs")) {
                    self.no_ignore_vcs = true;
                    continue;
                }
                if (std.mem.eql(u8, name, "ignore-vcs")) {
                    self.no_ignore_vcs = false;
                    continue;
                }
                if (std.mem.eql(u8, name, "no-ignore-global")) {
                    self.walk.git_global = false;
                    continue;
                }
                if (std.mem.eql(u8, name, "ignore-global")) {
                    self.walk.git_global = true;
                    continue;
                }
                if (std.mem.eql(u8, name, "no-ignore-exclude")) {
                    self.walk.git_exclude = false;
                    continue;
                }
                if (std.mem.eql(u8, name, "ignore-exclude")) {
                    self.walk.git_exclude = true;
                    continue;
                }
                if (std.mem.eql(u8, name, "no-require-git")) {
                    self.walk.require_git = false;
                    continue;
                }
                if (std.mem.eql(u8, name, "require-git")) {
                    self.walk.require_git = true;
                    continue;
                }
                if (std.mem.eql(u8, name, "ignore")) {
                    self.walk.no_ignore = false;
                    continue;
                }
                if (std.mem.eql(u8, name, "type-list")) {
                    self.type_list = true;
                    continue;
                }
                if (std.mem.eql(u8, name, "type-add")) {
                    try self.type_changes.append(self.allocator, .{ .add = try value(args, inline_value) });
                    continue;
                }
                if (std.mem.eql(u8, name, "type-clear")) {
                    try self.type_changes.append(self.allocator, .{ .clear = try value(args, inline_value) });
                    continue;
                }
                if (std.mem.eql(u8, name, "type")) {
                    try self.type_changes.append(self.allocator, .{ .select = try value(args, inline_value) });
                    continue;
                }
                if (std.mem.eql(u8, name, "type-not")) {
                    try self.type_changes.append(self.allocator, .{ .negate = try value(args, inline_value) });
                    continue;
                }
                if (std.mem.eql(u8, name, "no-mmap")) {
                    self.input.mmap = .never;
                    continue;
                }
                if (std.mem.eql(u8, name, "mmap")) {
                    self.input.mmap = .always;
                    continue;
                }
                if (std.mem.eql(u8, name, "binary")) {
                    self.search.binary = .convert;
                    self.binary_explicit = .convert;
                    continue;
                }
                if (std.mem.eql(u8, name, "no-binary") or std.mem.eql(u8, name, "no-text")) {
                    self.search.binary = .quit;
                    self.binary_explicit = null;
                    continue;
                }
                if (std.mem.eql(u8, name, "text")) {
                    self.search.binary = .text;
                    self.binary_explicit = .text;
                    continue;
                }
                if (std.mem.eql(u8, name, "help")) self.help = true else if (std.mem.eql(u8, name, "version")) self.version = true else if (std.mem.eql(u8, name, "fixed-strings")) self.match.fixed_strings = true else if (std.mem.eql(u8, name, "ignore-case")) {
                    self.match.case_insensitive = true;
                    self.match.smart_case = false;
                } else if (std.mem.eql(u8, name, "case-sensitive")) {
                    self.match.case_insensitive = false;
                    self.match.smart_case = false;
                } else if (std.mem.eql(u8, name, "smart-case")) {
                    self.match.case_insensitive = false;
                    self.match.smart_case = true;
                } else if (std.mem.eql(u8, name, "word-regexp")) {
                    self.match.word = true;
                    self.match.whole_line = false;
                } else if (std.mem.eql(u8, name, "line-regexp")) {
                    self.match.whole_line = true;
                    self.match.word = false;
                } else if (std.mem.eql(u8, name, "invert-match")) self.search.invert = true else if (std.mem.eql(u8, name, "line-number")) self.line_number = true else if (std.mem.eql(u8, name, "no-line-number")) self.line_number = false else if (std.mem.eql(u8, name, "byte-offset")) self.byte_offset = true else if (std.mem.eql(u8, name, "column")) {
                    self.column = true;
                    self.line_number = true;
                } else if (std.mem.eql(u8, name, "count")) self.mode = .count else if (std.mem.eql(u8, name, "count-matches")) self.mode = .count_matches else if (std.mem.eql(u8, name, "quiet")) self.quiet = true else if (std.mem.eql(u8, name, "files-with-matches")) self.mode = .files_with else if (std.mem.eql(u8, name, "files-without-match")) self.mode = .files_without else if (std.mem.eql(u8, name, "files")) self.mode = .files else if (std.mem.eql(u8, name, "with-filename")) self.filename = true else if (std.mem.eql(u8, name, "no-filename")) self.filename = false else if (std.mem.eql(u8, name, "only-matching")) self.only_matching = true else if (std.mem.eql(u8, name, "null")) self.null_filename = true else if (std.mem.eql(u8, name, "hidden")) self.walk.hidden = true else if (std.mem.eql(u8, name, "no-ignore")) self.walk.no_ignore = true else if (std.mem.eql(u8, name, "follow")) self.walk.follow = true else if (std.mem.eql(u8, name, "text")) self.search.binary = .text else if (std.mem.eql(u8, name, "crlf")) {
                    self.search.crlf = true;
                    self.match.crlf = true;
                } else if (std.mem.eql(u8, name, "null-data")) self.search.terminator = 0 else if (std.mem.eql(u8, name, "multiline")) {
                    self.match.multiline = true;
                    self.search.multiline = true;
                } else if (std.mem.eql(u8, name, "multiline-dotall")) self.match.dotall = true else if (std.mem.eql(u8, name, "no-unicode")) self.match.unicode = false else if (std.mem.eql(u8, name, "no-messages")) self.no_messages = true else if (std.mem.eql(u8, name, "no-heading")) {} else if (std.mem.eql(u8, name, "regexp")) {
                    try self.addPattern(try value(args, inline_value));
                } else if (std.mem.eql(u8, name, "file")) {
                    try self.addPatternFile(try value(args, inline_value));
                } else if (std.mem.eql(u8, name, "glob")) try self.globs.append(self.allocator, try value(args, inline_value)) else if (std.mem.eql(u8, name, "after-context")) self.search.after_context = try number(try value(args, inline_value)) else if (std.mem.eql(u8, name, "before-context")) self.search.before_context = try number(try value(args, inline_value)) else if (std.mem.eql(u8, name, "context")) {
                    const n = try number(try value(args, inline_value));
                    self.search.before_context = n;
                    self.search.after_context = n;
                } else if (std.mem.eql(u8, name, "max-count")) self.search.max_count = try number(try value(args, inline_value)) else if (std.mem.eql(u8, name, "max-depth") or std.mem.eql(u8, name, "maxdepth")) self.walk.max_depth = try number(try value(args, inline_value)) else if (std.mem.eql(u8, name, "color")) {
                    if (!std.mem.eql(u8, try value(args, inline_value), "never")) return error.UnsupportedOption;
                } else if (std.mem.eql(u8, name, "threads")) {
                    self.threads = try number(try value(args, inline_value));
                } else if (std.mem.eql(u8, name, "sort")) {
                    const order = try value(args, inline_value);
                    if (std.mem.eql(u8, order, "path")) self.sort_path = true else if (std.mem.eql(u8, order, "none")) self.sort_path = false else return error.UnsupportedOption;
                } else return error.UnsupportedOption;
            } else if (!positional and arg.len > 1 and arg[0] == '-') {
                var i: usize = 1;
                while (i < arg.len) : (i += 1) {
                    switch (arg[i]) {
                        'F' => self.match.fixed_strings = true,
                        'i' => {
                            self.match.case_insensitive = true;
                            self.match.smart_case = false;
                        },
                        's' => {
                            self.match.case_insensitive = false;
                            self.match.smart_case = false;
                        },
                        'S' => {
                            self.match.case_insensitive = false;
                            self.match.smart_case = true;
                        },
                        'w' => {
                            self.match.word = true;
                            self.match.whole_line = false;
                        },
                        'x' => {
                            self.match.whole_line = true;
                            self.match.word = false;
                        },
                        'v' => self.search.invert = true,
                        'n' => {
                            self.line_number = true;
                            self.json_line_number = true;
                        },
                        'N' => {
                            self.line_number = false;
                            self.json_line_number = false;
                        },
                        'b' => self.byte_offset = true,
                        'c' => self.mode = .count,
                        'q' => self.quiet = true,
                        'l' => self.mode = .files_with,
                        'L' => self.walk.follow = true,
                        'h' => self.help = true,
                        'H' => self.filename = true,
                        'I' => self.filename = false,
                        'o' => self.only_matching = true,
                        '0' => self.null_filename = true,
                        'a' => {
                            self.search.binary = .text;
                            self.binary_explicit = .text;
                        },
                        'u' => {
                            self.unrestricted += 1;
                            self.walk.no_ignore = true;
                            if (self.unrestricted >= 2) self.walk.hidden = true;
                            if (self.unrestricted >= 3) {
                                self.search.binary = .text;
                                self.binary_explicit = .text;
                            }
                        },
                        'U' => {
                            self.search.multiline = true;
                            self.match.multiline = true;
                        },
                        'e', 'f', 'g', 't', 'T', 'E', 'r', 'A', 'B', 'C', 'm', 'j' => |flag| {
                            const v = try value(args, if (i + 1 < arg.len) arg[i + 1 ..] else null);
                            switch (flag) {
                                'e' => {
                                    try self.addPattern(v);
                                },
                                'f' => {
                                    try self.addPatternFile(v);
                                },
                                'g' => try self.globs.append(self.allocator, v),
                                't' => try self.type_changes.append(self.allocator, .{ .select = v }),
                                'T' => try self.type_changes.append(self.allocator, .{ .negate = v }),
                                'E' => try selectEncoding(&self.search, v),
                                'r' => self.replacement = v,
                                'A' => self.search.after_context = try number(v),
                                'B' => self.search.before_context = try number(v),
                                'C' => {
                                    const n = try number(v);
                                    self.search.after_context = n;
                                    self.search.before_context = n;
                                },
                                'm' => self.search.max_count = try number(v),
                                'j' => self.threads = try number(v),
                                else => unreachable,
                            }
                            break;
                        },
                        else => return error.UnsupportedOption,
                    }
                }
            } else {
                try self.paths.append(self.allocator, arg);
            }
        }
        // Any explicit source, even after a positional argument, makes every
        // positional a path. Decide the implicit pattern only after parsing.
        if (self.mode != .files and self.pattern_sources.items.len == 0 and self.paths.items.len > 0) {
            try self.addPattern(self.paths.items[0]);
            _ = self.paths.orderedRemove(0);
        }
        for (self.globs.items) |_| try self.glob_cases.append(self.allocator, self.glob_case_insensitive);
        for (self.iglobs.items) |pattern| {
            try self.globs.append(self.allocator, pattern);
            try self.glob_cases.append(self.allocator, true);
        }
        self.walk.globs = self.globs.items;
        self.walk.glob_case_insensitive = self.glob_cases.items;
        self.walk.ignore_files = self.ignore_files.items;
        if (self.no_ignore_vcs) {
            self.walk.git_ignore = false;
            self.walk.git_exclude = false;
            self.walk.git_global = false;
        }
        if (self.search.crlf) self.search.terminator = '\n';
        if (self.search.terminator == 0) {
            self.search.binary = .text;
            self.binary_explicit = .text;
        }
        self.match.terminator = self.search.terminator;
        self.match.banned_byte = if (self.search.binary == .text) null else 0;
        if (self.replacement) |template| {
            if (!std.unicode.utf8ValidateSlice(template)) return error.InvalidReplacementUtf8;
        }
        self.search.count_matches = self.mode == .count_matches or (self.mode == .count and self.only_matching) or self.statistics or self.mode == .json;
        self.search.line_number = self.line_number or self.mode == .json or self.search.before_context > 0 or self.search.after_context > 0;
        if (!self.statistics and self.mode != .json and (self.quiet or self.mode == .files_with)) {
            self.search.max_count = @min(self.search.max_count orelse 1, 1);
            self.search.before_context = 0;
            self.search.after_context = 0;
        }
        if (self.mode == .files_without) {
            self.search.before_context = 0;
            self.search.after_context = 0;
        }
    }

    fn setContextSeparator(self: *Options, source: []const u8) !void {
        if (!std.unicode.utf8ValidateSlice(source)) return error.InvalidContextSeparatorUtf8;
        const owned = try self.allocator.alloc(u8, source.len);
        var from: usize = 0;
        var end: usize = 0;
        while (from < source.len) {
            if (source[from] == '\\' and from + 1 < source.len) {
                const escaped: ?u8 = switch (source[from + 1]) {
                    '\\' => '\\',
                    '0' => 0,
                    'n' => '\n',
                    'r' => '\r',
                    't' => '\t',
                    else => null,
                };
                if (escaped) |byte| {
                    owned[end] = byte;
                    end += 1;
                    from += 2;
                    continue;
                }
                if (source[from + 1] == 'x' and from + 3 < source.len) {
                    const high: ?u8 = std.fmt.charToDigit(source[from + 2], 16) catch null;
                    const low: ?u8 = std.fmt.charToDigit(source[from + 3], 16) catch null;
                    if (high != null and low != null) {
                        owned[end] = high.? * 16 + low.?;
                        end += 1;
                        from += 4;
                        continue;
                    }
                }
            }
            owned[end] = source[from];
            end += 1;
            from += 1;
        }
        if (self.owned_context_separator) |bytes| self.allocator.free(bytes);
        self.owned_context_separator = owned;
        self.context_separator = owned[0..end];
    }
};

fn value(args: *std.process.Args.Iterator, inline_value: ?[]const u8) ![]const u8 {
    return inline_value orelse args.next() orelse error.MissingOptionValue;
}
fn number(s: []const u8) !usize {
    return std.fmt.parseInt(usize, s, 10) catch error.InvalidNumber;
}

test "context separators decode ripgrep byte escapes and preserve malformed references" {
    var options = Options.init(std.testing.allocator);
    defer options.deinit();
    for ([_]struct { source: []const u8, expected: []const u8 }{
        .{ .source = "@@CUT@@", .expected = "@@CUT@@" },
        .{ .source = "", .expected = "" },
        .{ .source = "\\tX\\n\\r\\0", .expected = "\tX\n\r\x00" },
        .{ .source = "\\xFF", .expected = "\xff" },
        .{ .source = "\\\\xFF", .expected = "\\xFF" },
        .{ .source = "\\a\\x\\xA\\xzz", .expected = "\\a\\x\\xA\\xzz" },
        .{ .source = "\\u0041", .expected = "\\u0041" },
    }) |example| {
        try options.setContextSeparator(example.source);
        try std.testing.expectEqualStrings(example.expected, options.context_separator.?);
    }
    try std.testing.expectError(error.InvalidContextSeparatorUtf8, options.setContextSeparator("\xff"));
    try std.testing.expectEqualStrings("\\u0041", options.context_separator.?);
}

test "pattern positional arguments wait for all explicit sources and final files mode" {
    if (@import("builtin").os.tag == .windows or @import("builtin").os.tag == .wasi) return error.SkipZigTest;
    for ([_]struct { args: []const [*:0]const u8, pattern: ?[]const u8, paths: []const []const u8 }{
        .{ .args = &.{ "foo", "hay" }, .pattern = "foo", .paths = &.{"hay"} },
        .{ .args = &.{ "foo", "-e", "bar", "hay" }, .pattern = "bar", .paths = &.{ "foo", "hay" } },
        .{ .args = &.{ "foo", "--regexp=bar", "hay" }, .pattern = "bar", .paths = &.{ "foo", "hay" } },
        .{ .args = &.{ "foo", "-f", "-", "hay" }, .pattern = null, .paths = &.{ "foo", "hay" } },
        .{ .args = &.{ "foo", "--file=patterns" }, .pattern = null, .paths = &.{"foo"} },
        .{ .args = &.{ "foo", "--files" }, .pattern = null, .paths = &.{"foo"} },
        .{ .args = &.{ "--files", "foo", "-f", "missing" }, .pattern = null, .paths = &.{"foo"} },
        .{ .args = &.{ "--", "-e", "bar" }, .pattern = "-e", .paths = &.{"bar"} },
    }) |example| {
        var args = try std.process.Args.Iterator.initAllocator(.{ .vector = example.args }, std.testing.allocator);
        defer args.deinit();
        var options: Options = .init(std.testing.allocator);
        defer options.deinit();
        try options.parse(&args);
        try std.testing.expectEqual(example.paths.len, options.paths.items.len);
        for (example.paths, options.paths.items) |want, actual| try std.testing.expectEqualStrings(want, actual);
        if (example.pattern) |pattern| {
            try std.testing.expectEqual(@as(usize, 1), options.patterns.items.len);
            try std.testing.expectEqualStrings(pattern, options.patterns.items[0]);
        } else try std.testing.expectEqual(@as(usize, 0), options.patterns.items.len);
    }
}

test "pattern word and line flags use the last CLI occurrence" {
    if (@import("builtin").os.tag == .windows or @import("builtin").os.tag == .wasi) return error.SkipZigTest;
    for ([_]struct { args: []const [*:0]const u8, word: bool }{
        .{ .args = &.{ "-wx", "foo" }, .word = false },
        .{ .args = &.{ "-xw", "foo" }, .word = true },
        .{ .args = &.{ "-x", "--word-regexp", "foo" }, .word = true },
        .{ .args = &.{ "-w", "--line-regexp", "foo" }, .word = false },
    }) |example| {
        var args = try std.process.Args.Iterator.initAllocator(.{ .vector = example.args }, std.testing.allocator);
        defer args.deinit();
        var options: Options = .init(std.testing.allocator);
        defer options.deinit();
        try options.parse(&args);
        try std.testing.expectEqual(example.word, options.match.word);
        try std.testing.expectEqual(!example.word, options.match.whole_line);
    }
}
