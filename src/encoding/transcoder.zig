//! Incremental scalar transcoding using icuz's complete charset decoders.
//! Local adapters preserve encoding_rs consumption and state semantics; all
//! character mapping indexes remain owned by icuz.
const std = @import("std");
const charset = @import("icuz").charset;

const Step = union(enum) { scalar: u21, pair: [2]u21, skip, incomplete };

pub const Transcoder = struct {
    decoder: charset.Decoder,
    carry: [4]u8 = undefined,
    carry_len: u3 = 0,
    payload_start: bool = true,
    iso_output_flag: bool = false,

    pub fn init(kind: charset.Encoding) Transcoder {
        // encoding_rs uses the same GB18030 decoder for GBK, including its
        // four-byte sequences. The GBK restriction applies to encoding.
        return .{ .decoder = charset.Decoder.init(if (kind == .gbk) .gb18030 else kind) };
    }

    /// Append newly transcoded bytes. Pending input is bounded to one sequence;
    /// ISO-2022-JP's mode persists independently of the input buffer. On OOM,
    /// parsing state and the output length are restored for a retry.
    pub fn feed(self: *Transcoder, allocator: std.mem.Allocator, input: []const u8, eof: bool, output: *std.ArrayList(u8)) !void {
        const previous = self.*;
        const previous_length = output.items.len;
        errdefer {
            self.* = previous;
            output.items.len = previous_length;
        }
        var cursor: usize = 0;
        while (true) {
            if (self.carry_len != 0) {
                var consumed: usize = 0;
                const step = self.next(self.carry[0..self.carry_len], &consumed, eof and cursor == input.len);
                if (step == .incomplete) {
                    if (cursor == input.len) return;
                    std.debug.assert(self.carry_len < self.carry.len);
                    self.carry[self.carry_len] = input[cursor];
                    self.carry_len += 1;
                    cursor += 1;
                    continue;
                }
                const remaining = self.carry_len - consumed;
                std.mem.copyForwards(u8, self.carry[0..remaining], self.carry[consumed..self.carry_len]);
                self.carry_len = @intCast(remaining);
                try self.appendStep(allocator, output, step);
                continue;
            }
            if (cursor == input.len) return;
            if (self.asciiIdentity()) {
                const length = asciiRun(input[cursor..], self.decoder.encoding == .iso_2022_jp);
                if (length != 0) {
                    self.payload_start = false;
                    if (self.decoder.encoding == .iso_2022_jp) self.iso_output_flag = false;
                    try output.appendSlice(allocator, input[cursor..][0..length]);
                    cursor += length;
                    continue;
                }
            }
            const start = cursor;
            const step = self.next(input, &cursor, eof);
            if (step == .incomplete) {
                const tail = input[start..];
                std.debug.assert(tail.len <= self.carry.len);
                @memcpy(self.carry[0..tail.len], tail);
                self.carry_len = @intCast(tail.len);
                return;
            }
            std.debug.assert(cursor > start);
            try self.appendStep(allocator, output, step);
        }
    }

    fn asciiIdentity(self: *const Transcoder) bool {
        return switch (self.decoder.encoding) {
            .utf8, .ascii, .latin1, .ibm866, .iso_8859_2, .iso_8859_3, .iso_8859_4, .iso_8859_5, .iso_8859_6, .iso_8859_7, .iso_8859_8, .iso_8859_8_i, .iso_8859_10, .iso_8859_13, .iso_8859_14, .iso_8859_15, .iso_8859_16, .koi8_r, .koi8_u, .macintosh, .windows_874, .windows_1250, .windows_1251, .windows_1252, .windows_1253, .windows_1254, .windows_1255, .windows_1256, .windows_1257, .windows_1258, .x_mac_cyrillic, .x_user_defined, .gbk, .gb18030, .big5, .shift_jis, .euc_jp, .euc_kr => true,
            .iso_2022_jp => self.decoder.state.mode == .ascii,
            else => false,
        };
    }

    fn appendStep(self: *Transcoder, allocator: std.mem.Allocator, output: *std.ArrayList(u8), step: Step) !void {
        switch (step) {
            .scalar => |codepoint| try self.appendScalar(allocator, output, codepoint),
            .pair => |pair| for (pair) |codepoint| try self.appendScalar(allocator, output, codepoint),
            .skip => {},
            .incomplete => unreachable,
        }
    }

    fn appendScalar(self: *Transcoder, allocator: std.mem.Allocator, output: *std.ArrayList(u8), codepoint: u21) !void {
        if (self.payload_start) {
            self.payload_start = false;
            if (codepoint == 0xfeff and switch (self.decoder.encoding) {
                .utf8, .utf16_le, .utf16_be => true,
                else => false,
            }) return;
        }
        var encoded: [4]u8 = undefined;
        const length = std.unicode.utf8Encode(codepoint, &encoded) catch unreachable;
        try output.appendSlice(allocator, encoded[0..length]);
    }

    fn next(self: *Transcoder, input: []const u8, index: *usize, eof: bool) Step {
        const start = index.*;
        const bytes = input[start..];
        const kind = self.decoder.encoding;
        if (kind == .utf8) return self.nextUtf8(input, index, eof);
        if (kind == .iso_2022_jp) return self.nextIso2022Jp(input, index, eof);
        // icuz includes ICU's Shift_JIS private-use extensions; WHATWG treats
        // these four bytes as errors while retaining the 0x80 control mapping.
        if (kind == .shift_jis and (bytes[0] == 0xa0 or bytes[0] >= 0xfd)) {
            index.* += 1;
            return .{ .scalar = 0xfffd };
        }
        if (kind == .big5 and bytes.len >= 2 and bytes[0] >= 0x81 and bytes[0] <= 0xfe) {
            const offset: u8 = if (bytes[1] >= 0x40 and bytes[1] <= 0x7e) 0x40 else if (bytes[1] >= 0xa1 and bytes[1] <= 0xfe) 0x62 else 0;
            if (offset != 0) {
                const pointer = (@as(u32, bytes[0]) - 0x81) * 157 + bytes[1] - offset;
                const combination: ?[2]u21 = switch (pointer) {
                    1133 => .{ 0x00ca, 0x0304 },
                    1135 => .{ 0x00ca, 0x030c },
                    1164 => .{ 0x00ea, 0x0304 },
                    1166 => .{ 0x00ea, 0x030c },
                    else => null,
                };
                if (combination) |pair| {
                    index.* += 2;
                    return .{ .pair = pair };
                }
            }
        }

        switch (self.decoder.next(input, index)) {
            .codepoint => |codepoint| return .{ .scalar = codepoint },
            .incomplete => {
                if (!eof) return .incomplete;
                index.* = input.len;
                return .{ .scalar = 0xfffd };
            },
            .end => return .skip,
            .malformed => {
                // A malformed multibyte sequence reconsumes an ASCII trail;
                // non-ASCII trails belong to the error and are consumed.
                switch (kind) {
                    .big5, .euc_kr => if (bytes[0] >= 0x81 and bytes[0] <= 0xfe and bytes.len >= 2) {
                        index.* = start + if (bytes[1] < 0x80) @as(usize, 1) else 2;
                    },
                    .shift_jis => if (((bytes[0] >= 0x81 and bytes[0] <= 0x9f) or (bytes[0] >= 0xe0 and bytes[0] <= 0xfc)) and bytes.len >= 2) {
                        index.* = start + if (bytes[1] < 0x80) @as(usize, 1) else 2;
                    },
                    .gb18030 => if (bytes[0] >= 0x81 and bytes[0] <= 0xfe and bytes.len >= 2) {
                        if (bytes[1] >= 0x30 and bytes[1] <= 0x39) {
                            // Bad third/fourth bytes reconsume the sequence
                            // after its lead. A valid but unmapped pointer is
                            // a single four-byte error.
                            if (bytes.len >= 4 and bytes[2] >= 0x81 and bytes[2] <= 0xfe and bytes[3] >= 0x30 and bytes[3] <= 0x39) index.* = start + 4;
                        } else index.* = start + if (bytes[1] < 0x80) @as(usize, 1) else 2;
                    },
                    .euc_jp => if (bytes.len >= 2) {
                        if (bytes[0] == 0x8f) {
                            if (bytes[1] >= 0xa1 and bytes[1] <= 0xfe and bytes.len >= 3) {
                                index.* = start + if (bytes[2] < 0x80) @as(usize, 2) else 3;
                            } else index.* = start + if (bytes[1] < 0x80) @as(usize, 1) else 2;
                        } else if (bytes[0] == 0x8e or (bytes[0] >= 0xa1 and bytes[0] <= 0xfe)) {
                            index.* = start + if (bytes[1] < 0x80) @as(usize, 1) else 2;
                        }
                    },
                    else => {},
                }
                return .{ .scalar = 0xfffd };
            },
        }
    }

    fn nextUtf8(self: *Transcoder, input: []const u8, index: *usize, eof: bool) Step {
        const start = index.*;
        const bytes = input[start..];
        // utf8ByteSequenceLength classifies bit patterns, including C0/C1
        // and F5..F7. Reject invalid leaders before icuz's scalar decoder so
        // optimized builds cannot decode overlong or out-of-range values.
        if (bytes[0] >= 0x80 and (bytes[0] < 0xc2 or bytes[0] > 0xf4)) {
            index.* += 1;
            return .{ .scalar = 0xfffd };
        }
        const length = std.unicode.utf8ByteSequenceLength(bytes[0]) catch {
            index.* += 1;
            return .{ .scalar = 0xfffd };
        };
        var offset: usize = 1;
        while (offset < @min(bytes.len, length)) : (offset += 1) {
            const byte = bytes[offset];
            if (byte < 0x80 or byte > 0xbf or (offset == 1 and
                ((bytes[0] == 0xe0 and byte < 0xa0) or (bytes[0] == 0xed and byte > 0x9f) or
                    (bytes[0] == 0xf0 and byte < 0x90) or (bytes[0] == 0xf4 and byte > 0x8f))))
            {
                index.* = start + offset;
                return .{ .scalar = 0xfffd };
            }
        }
        if (bytes.len < length) {
            if (!eof) return .incomplete;
            index.* = input.len;
            return .{ .scalar = 0xfffd };
        }
        return switch (self.decoder.next(input, index)) {
            .codepoint => |codepoint| .{ .scalar = codepoint },
            else => unreachable,
        };
    }

    fn nextIso2022Jp(self: *Transcoder, input: []const u8, index: *usize, eof: bool) Step {
        const start = index.*;
        const bytes = input[start..];
        if (bytes[0] == 0x1b) {
            if (bytes.len == 1 or ((bytes[1] == 0x24 or bytes[1] == 0x28) and bytes.len == 2)) {
                if (!eof) return .incomplete;
            } else if (bytes[1] == 0x28 and (bytes[2] == 0x42 or bytes[2] == 0x4a or bytes[2] == 0x49)) {
                self.decoder.state.mode = switch (bytes[2]) {
                    0x42 => .ascii,
                    0x4a => .roman,
                    else => .katakana,
                };
                index.* += 3;
                const previous = self.iso_output_flag;
                self.iso_output_flag = true;
                return if (previous) .{ .scalar = 0xfffd } else .skip;
            } else if (bytes[1] == 0x24 and (bytes[2] == 0x40 or bytes[2] == 0x42)) {
                self.decoder.state.mode = .jis0208;
                index.* += 3;
                const previous = self.iso_output_flag;
                self.iso_output_flag = true;
                return if (previous) .{ .scalar = 0xfffd } else .skip;
            }
            index.* += 1;
            self.iso_output_flag = false;
            return .{ .scalar = 0xfffd };
        }
        if (self.decoder.state.mode == .jis0208 and bytes[0] >= 0x21 and bytes[0] <= 0x7e) {
            if (bytes.len < 2) {
                if (!eof) return .incomplete;
                index.* += 1;
                self.iso_output_flag = false;
                return .{ .scalar = 0xfffd };
            }
            if (bytes[1] == 0x1b) {
                index.* += 1;
                self.iso_output_flag = false;
                return .{ .scalar = 0xfffd };
            }
        }
        self.iso_output_flag = false;
        switch (self.decoder.next(input, index)) {
            .codepoint => |codepoint| return .{ .scalar = codepoint },
            .malformed => {
                if (self.decoder.state.mode == .jis0208 and bytes[0] >= 0x21 and bytes[0] <= 0x7e) index.* = start + 2;
                return .{ .scalar = 0xfffd };
            },
            .incomplete => unreachable,
            .end => return .skip,
        }
    }
};

fn asciiRun(input: []const u8, stateful: bool) usize {
    const Vector = @Vector(32, u8);
    var offset: usize = 0;
    while (offset + 32 <= input.len) : (offset += 32) {
        const bytes: Vector = input[offset..][0..32].*;
        var mask: u32 = @bitCast(bytes >= @as(Vector, @splat(0x80)));
        if (stateful) {
            mask |= @as(u32, @bitCast(bytes == @as(Vector, @splat(0x1b)))) |
                @as(u32, @bitCast(bytes == @as(Vector, @splat(0x0e)))) |
                @as(u32, @bitCast(bytes == @as(Vector, @splat(0x0f))));
        }
        if (mask != 0) return offset + @ctz(mask);
    }
    while (offset < input.len) : (offset += 1) {
        const byte = input[offset];
        if (byte >= 0x80 or (stateful and (byte == 0x1b or byte == 0x0e or byte == 0x0f))) break;
    }
    return offset;
}

test "ASCII batches retain mapped scalars and CJK pending sequences" {
    const allocator = std.testing.allocator;
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(allocator);
    var latin = Transcoder.init(.windows_1252);
    try latin.feed(allocator, "a" ** 63 ++ "\x80" ++ "b" ** 65, true, &output);
    try std.testing.expectEqualStrings("a" ** 63 ++ "€" ++ "b" ** 65, output.items);
    output.clearRetainingCapacity();
    var japanese = Transcoder.init(.shift_jis);
    try japanese.feed(allocator, "a" ** 33 ++ "\x82", false, &output);
    try japanese.feed(allocator, "\xa0" ++ "b" ** 64, true, &output);
    try std.testing.expectEqualStrings("a" ** 33 ++ "あ" ++ "b" ** 64, output.items);
    output.clearRetainingCapacity();
    var utf8 = Transcoder.init(.utf8);
    try utf8.feed(allocator, "a" ** 32 ++ "\xc0\x81" ++ "b" ** 64, true, &output);
    try std.testing.expectEqualStrings("a" ** 32 ++ "��" ++ "b" ** 64, output.items);
}

test "ASCII batches preserve ISO roman mode and forbidden shift controls" {
    const allocator = std.testing.allocator;
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(allocator);
    var japanese = Transcoder.init(.iso_2022_jp);
    try japanese.feed(allocator, "a" ** 64 ++ "\x1b(J\\~\x1b(B" ++ "b" ** 64 ++ "\x0e\x0f", true, &output);
    try std.testing.expectEqualStrings("a" ** 64 ++ "¥‾" ++ "b" ** 64 ++ "��", output.items);
}

const Case = struct { kind: charset.Encoding, input: []const u8, expected: []const u8 };

// Curated scalar/recovery outputs measured against ripgrep 16.0.0.
const cases = [_]Case{
    .{ .kind = .ibm866, .input = "\xa1\xd0\xff", .expected = "\u{431}\u{2568}\u{a0}" },
    .{ .kind = .iso_8859_2, .input = "\xa1\xd0\xff", .expected = "\u{104}\u{110}\u{2d9}" },
    .{ .kind = .iso_8859_3, .input = "\xa1\xd0\xff", .expected = "\u{126}\u{fffd}\u{2d9}" },
    .{ .kind = .iso_8859_4, .input = "\xa1\xd0\xff", .expected = "\u{104}\u{110}\u{2d9}" },
    .{ .kind = .iso_8859_5, .input = "\xa1\xd0\xff", .expected = "\u{401}\u{430}\u{45f}" },
    .{ .kind = .iso_8859_6, .input = "\xa1\xd0\xff", .expected = "\u{fffd}\u{630}\u{fffd}" },
    .{ .kind = .iso_8859_7, .input = "\xa1\xd0\xff", .expected = "\u{2018}\u{3a0}\u{fffd}" },
    .{ .kind = .iso_8859_8, .input = "\xa1\xd0\xff", .expected = "\u{fffd}\u{fffd}\u{fffd}" },
    .{ .kind = .iso_8859_8_i, .input = "\xa1\xd0\xff", .expected = "\u{fffd}\u{fffd}\u{fffd}" },
    .{ .kind = .iso_8859_10, .input = "\xa1\xd0\xff", .expected = "\u{104}\u{d0}\u{138}" },
    .{ .kind = .iso_8859_13, .input = "\xa1\xd0\xff", .expected = "\u{201d}\u{160}\u{2019}" },
    .{ .kind = .iso_8859_14, .input = "\xa1\xd0\xff", .expected = "\u{1e02}\u{174}\u{ff}" },
    .{ .kind = .iso_8859_15, .input = "\xa1\xd0\xff", .expected = "\u{a1}\u{d0}\u{ff}" },
    .{ .kind = .iso_8859_16, .input = "\xa1\xd0\xff", .expected = "\u{104}\u{110}\u{ff}" },
    .{ .kind = .koi8_r, .input = "\xa1\xd0\xff", .expected = "\u{2551}\u{43f}\u{42a}" },
    .{ .kind = .koi8_u, .input = "\xa1\xd0\xff", .expected = "\u{2551}\u{43f}\u{42a}" },
    .{ .kind = .macintosh, .input = "\xa1\xd0\xff", .expected = "\u{b0}\u{2013}\u{2c7}" },
    .{ .kind = .windows_874, .input = "\xa1\xd0\xff", .expected = "\u{e01}\u{e30}\u{fffd}" },
    .{ .kind = .windows_1250, .input = "\xa1\xd0\xff", .expected = "\u{2c7}\u{110}\u{2d9}" },
    .{ .kind = .windows_1251, .input = "\xa1\xd0\xff", .expected = "\u{40e}\u{420}\u{44f}" },
    .{ .kind = .windows_1252, .input = "\xa1\xd0\xff", .expected = "\u{a1}\u{d0}\u{ff}" },
    .{ .kind = .windows_1253, .input = "\xa1\xd0\xff", .expected = "\u{385}\u{3a0}\u{fffd}" },
    .{ .kind = .windows_1254, .input = "\xa1\xd0\xff", .expected = "\u{a1}\u{11e}\u{ff}" },
    .{ .kind = .windows_1255, .input = "\xa1\xd0\xff", .expected = "\u{a1}\u{5c0}\u{fffd}" },
    .{ .kind = .windows_1256, .input = "\xa1\xd0\xff", .expected = "\u{60c}\u{630}\u{6d2}" },
    .{ .kind = .windows_1257, .input = "\xa1\xd0\xff", .expected = "\u{fffd}\u{160}\u{2d9}" },
    .{ .kind = .windows_1258, .input = "\xa1\xd0\xff", .expected = "\u{a1}\u{110}\u{ff}" },
    .{ .kind = .x_mac_cyrillic, .input = "\xa1\xd0\xff", .expected = "\u{b0}\u{2013}\u{20ac}" },
    .{ .kind = .utf8, .input = "\xc3\xa9\xf0\x9f\x98\x80", .expected = "\u{e9}\u{1f600}" },
    .{ .kind = .utf16_le, .input = "\x41\x00\xe9\x00\x3d\xd8\x00\xde", .expected = "A\u{e9}\u{1f600}" },
    .{ .kind = .utf16_be, .input = "\x00\x41\x00\xe9\xd8\x3d\xde\x00", .expected = "A\u{e9}\u{1f600}" },
    .{ .kind = .gbk, .input = "\xd6\xd0\x81\x30\x81\x30", .expected = "\u{4e2d}\u{80}" },
    .{ .kind = .gb18030, .input = "\xd6\xd0\x90\x30\x81\x30", .expected = "\u{4e2d}\u{10000}" },
    .{ .kind = .big5, .input = "\xa4\xa4\x88\x62\x88\x64\x88\xa3\x88\xa5", .expected = "\u{4e2d}\u{ca}\u{304}\u{ca}\u{30c}\u{ea}\u{304}\u{ea}\u{30c}" },
    .{ .kind = .euc_jp, .input = "\xa4\xb3\x8e\xb6", .expected = "\u{3053}\u{ff76}" },
    .{ .kind = .iso_2022_jp, .input = "\x1b\x24\x42\x24\x33\x1b\x28\x42\x41", .expected = "\u{3053}A" },
    .{ .kind = .shift_jis, .input = "\x82\xb1\x80\xa0\xfd\xfe\xff", .expected = "\u{3053}\u{80}\u{fffd}\u{fffd}\u{fffd}\u{fffd}" },
    .{ .kind = .euc_kr, .input = "\xb0\xa1", .expected = "\u{ac00}" },
    .{ .kind = .x_user_defined, .input = "\x80\xff", .expected = "\u{f780}\u{f7ff}" },
    .{ .kind = .utf8, .input = "\xe1\x80\x41\xf1\x80\x80", .expected = "\u{fffd}A\u{fffd}" },
    .{ .kind = .utf8, .input = "\xe0\x80\x80\xed\xa0\x80\xf4\x90\x80\x80", .expected = "\u{fffd}\u{fffd}\u{fffd}\u{fffd}\u{fffd}\u{fffd}\u{fffd}\u{fffd}\u{fffd}\u{fffd}" },
    .{ .kind = .utf8, .input = "\xc0\x81", .expected = "\u{fffd}\u{fffd}" },
    .{ .kind = .utf8, .input = "\xc1\xbf", .expected = "\u{fffd}\u{fffd}" },
    .{ .kind = .utf8, .input = "\xf5\x80\x80\x80", .expected = "\u{fffd}\u{fffd}\u{fffd}\u{fffd}" },
    .{ .kind = .utf8, .input = "\xf6\x80\x80\x80", .expected = "\u{fffd}\u{fffd}\u{fffd}\u{fffd}" },
    .{ .kind = .utf8, .input = "\xf7\xbf\xbf\xbf", .expected = "\u{fffd}\u{fffd}\u{fffd}\u{fffd}" },
    .{ .kind = .gb18030, .input = "\x81\x30\x81", .expected = "\u{fffd}" },
    .{ .kind = .gb18030, .input = "\x81\x30\x20", .expected = "\u{fffd}0 " },
    .{ .kind = .gb18030, .input = "\x84\x31\xa5\x30\xfe\x39\xfe\x39", .expected = "\u{fffd}\u{fffd}" },
    .{ .kind = .big5, .input = "\x81\x20\x81\x80\x81\x7f\x81\xff", .expected = "\u{fffd} \u{fffd}\u{fffd}\u{7f}\u{fffd}" },
    .{ .kind = .euc_jp, .input = "\x8f\xa1\x20\x8f\xa1\x80", .expected = "\u{fffd} \u{fffd}" },
    .{ .kind = .euc_kr, .input = "\x81\x80\x81\x40\x81\xff", .expected = "\u{fffd}\u{fffd}@\u{fffd}" },
    .{ .kind = .iso_2022_jp, .input = "\x1b\x28\x42\x1b\x28\x42\x41", .expected = "\u{fffd}A" },
    .{ .kind = .iso_2022_jp, .input = "\x1b\x28", .expected = "\u{fffd}(" },
    .{ .kind = .iso_2022_jp, .input = "\x1b\x24\x42\x21\x1b\x28\x42\x41", .expected = "\u{fffd}A" },
    .{ .kind = .iso_2022_jp, .input = "\x1b\x24\x42\x21\x0a\x41", .expected = "\u{fffd}\u{fffd}" },
    .{ .kind = .utf16_le, .input = "\x00\xd8\x41", .expected = "\u{fffd}" },
    .{ .kind = .utf16_be, .input = "\xdc\x00\x41", .expected = "\u{fffd}\u{fffd}" },
};

fn checkPartition(allocator: std.mem.Allocator, sample: Case, cuts: usize, eof_on_last: bool) !void {
    var transcoder = Transcoder.init(sample.kind);
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(allocator);
    var actual: std.ArrayList(u8) = .empty;
    defer actual.deinit(std.testing.allocator);
    var start: usize = 0;
    for (1..sample.input.len + 1) |end| {
        const last = end == sample.input.len;
        if (!last and cuts & (@as(usize, 1) << @intCast(end - 1)) == 0) continue;
        output.clearRetainingCapacity();
        try transcoder.feed(allocator, "", false, &output);
        try std.testing.expectEqualStrings("", output.items);
        try transcoder.feed(allocator, sample.input[start..end], last and eof_on_last, &output);
        try actual.appendSlice(std.testing.allocator, output.items);
        start = end;
    }
    if (!eof_on_last) {
        output.clearRetainingCapacity();
        try transcoder.feed(allocator, "", true, &output);
        try actual.appendSlice(std.testing.allocator, output.items);
    }
    try std.testing.expectEqualStrings(sample.expected, actual.items);
}

test "transcoder all WHATWG encodings and recovery cases match reference under every partition" {
    for (cases) |sample| {
        std.debug.assert(sample.input.len <= 10);
        const partitions = @as(usize, 1) << @intCast(sample.input.len - 1);
        for (0..partitions) |cuts| {
            inline for (.{ false, true }) |eof_on_last| {
                try checkPartition(std.testing.allocator, sample, cuts, eof_on_last);
            }
        }
    }
}

test "transcoder rejects invalid UTF8 leaders before buffering continuations" {
    for ([_]u8{ 0xc0, 0xc1, 0xf5, 0xf6, 0xf7 }) |lead| {
        var transcoder = Transcoder.init(.utf8);
        var output: std.ArrayList(u8) = .empty;
        defer output.deinit(std.testing.allocator);
        try transcoder.feed(std.testing.allocator, &.{lead}, false, &output);
        try std.testing.expectEqualStrings("�", output.items);
        output.clearRetainingCapacity();
        try transcoder.feed(std.testing.allocator, "\x80", true, &output);
        try std.testing.expectEqualStrings("�", output.items);
    }
}

fn allocationTest(allocator: std.mem.Allocator, sample: Case) !void {
    const cuts = (@as(usize, 1) << @intCast(sample.input.len - 1)) - 1;
    try checkPartition(allocator, sample, cuts, false);
}

fn allocationGrowthTest(allocator: std.mem.Allocator) !void {
    var transcoder = Transcoder.init(.utf8);
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(allocator);
    try transcoder.feed(allocator, "é" ** 512, true, &output);
    try std.testing.expectEqualStrings("é" ** 512, output.items);
}

test "transcoder allocation failures release output and pending data" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationTest, .{Case{
        .kind = .big5,
        .input = "\x88\x62\x88\xa3",
        .expected = "Ê\u{304}ê\u{304}",
    }});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationTest, .{Case{
        .kind = .iso_2022_jp,
        .input = "\x1b$B$3\x1b(BA",
        .expected = "こA",
    }});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationGrowthTest, .{});
}

test "transcoder allocation failure restores stateful and partial sequences" {
    const samples = [_]struct { kind: charset.Encoding, prefix: []const u8, tail: []const u8, expected: []const u8 }{
        .{ .kind = .iso_2022_jp, .prefix = "\x1b$B", .tail = "$3", .expected = "こ" },
        .{ .kind = .gb18030, .prefix = "\x81\x30", .tail = "\x81\x30", .expected = "\u{80}" },
        .{ .kind = .utf8, .prefix = "\xe1\x80", .tail = "A", .expected = "�A" },
    };
    for (samples) |sample| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
        const allocator = failing.allocator();
        var transcoder = Transcoder.init(sample.kind);
        var output: std.ArrayList(u8) = .empty;
        defer output.deinit(allocator);
        try transcoder.feed(allocator, sample.prefix, false, &output);
        try std.testing.expectEqualStrings("", output.items);
        try std.testing.expectError(error.OutOfMemory, transcoder.feed(allocator, sample.tail, true, &output));
        try std.testing.expectEqualStrings("", output.items);
        failing.fail_index = std.math.maxInt(usize);
        try transcoder.feed(allocator, sample.tail, true, &output);
        try std.testing.expectEqualStrings(sample.expected, output.items);
    }
}
