//! WHATWG labels from encoding_rs 0.8.44, for_label_no_replacement semantics.
//! Generated from LABELS_SORTED and ENCODINGS_IN_LABEL_SORT in src/lib.rs.
//! Keep aliases exact: ICU's punctuation-insensitive fromLabel is unsuitable.
// Copyright Mozilla Foundation
//
// Permission is hereby granted, free of charge, to any
// person obtaining a copy of this software and associated
// documentation files (the "Software"), to deal in the
// Software without restriction, including without
// limitation the rights to use, copy, modify, merge,
// publish, distribute, sublicense, and/or sell copies of
// the Software, and to permit persons to whom the Software
// is furnished to do so, subject to the following
// conditions:
//
// The above copyright notice and this permission notice
// shall be included in all copies or substantial portions
// of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF
// ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED
// TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A
// PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT
// SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY
// CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION
// OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR
// IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER
// DEALINGS IN THE SOFTWARE.
//
// Copyright © WHATWG (Apple, Google, Mozilla, Microsoft).
//
// Redistribution and use in source and binary forms, with or without
// modification, are permitted provided that the following conditions are met:
//
// 1. Redistributions of source code must retain the above copyright notice, this
//    list of conditions and the following disclaimer.
//
// 2. Redistributions in binary form must reproduce the above copyright notice,
//    this list of conditions and the following disclaimer in the documentation
//    and/or other materials provided with the distribution.
//
// 3. Neither the name of the copyright holder nor the names of its
//    contributors may be used to endorse or promote products derived from
//    this software without specific prior written permission.
//
// THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
// AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
// IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
// DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE
// FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
// DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
// SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER
// CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY,
// OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
// OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
const std = @import("std");
const charset = @import("icuz").charset;
const Kind = charset.Encoding;

pub const Error = error{UnknownEncoding};
pub const source_label_count: usize = 228;
pub const accepted_label_count: usize = 222;
pub const canonical_encoding_count: usize = 39;
pub const max_label_bytes: usize = 19;
/// SHA-256 of source-order `label\tENCODING_SYMBOL\n` records.
pub const source_mapping_sha256 = "d058f72101599e35a000bf3edb4c0f1a9dcebf7cbfe21e33e4d3ab6c3888a563";

pub const Encoding = struct {
    kind: Kind,

    /// Trim exactly WHATWG ASCII whitespace and match ASCII case-insensitively.
    /// Unknown/replacement labels are errors; auto/none are CLI controls.
    pub fn forLabel(label: []const u8) Error!Encoding {
        return lookup(label);
    }

    /// WHATWG canonical spelling, including GBK, Shift_JIS and gb18030.
    pub fn name(self: Encoding) []const u8 {
        return switch (self.kind) {
            .big5 => "Big5",
            .euc_jp => "EUC-JP",
            .euc_kr => "EUC-KR",
            .gb18030 => "gb18030",
            .gbk => "GBK",
            .ibm866 => "IBM866",
            .iso_2022_jp => "ISO-2022-JP",
            .iso_8859_10 => "ISO-8859-10",
            .iso_8859_13 => "ISO-8859-13",
            .iso_8859_14 => "ISO-8859-14",
            .iso_8859_15 => "ISO-8859-15",
            .iso_8859_16 => "ISO-8859-16",
            .iso_8859_2 => "ISO-8859-2",
            .iso_8859_3 => "ISO-8859-3",
            .iso_8859_4 => "ISO-8859-4",
            .iso_8859_5 => "ISO-8859-5",
            .iso_8859_6 => "ISO-8859-6",
            .iso_8859_7 => "ISO-8859-7",
            .iso_8859_8 => "ISO-8859-8",
            .iso_8859_8_i => "ISO-8859-8-I",
            .koi8_r => "KOI8-R",
            .koi8_u => "KOI8-U",
            .macintosh => "macintosh",
            .replacement => "replacement",
            .shift_jis => "Shift_JIS",
            .utf16_be => "UTF-16BE",
            .utf16_le => "UTF-16LE",
            .utf8 => "UTF-8",
            .windows_1250 => "windows-1250",
            .windows_1251 => "windows-1251",
            .windows_1252 => "windows-1252",
            .windows_1253 => "windows-1253",
            .windows_1254 => "windows-1254",
            .windows_1255 => "windows-1255",
            .windows_1256 => "windows-1256",
            .windows_1257 => "windows-1257",
            .windows_1258 => "windows-1258",
            .windows_874 => "windows-874",
            .x_mac_cyrillic => "x-mac-cyrillic",
            .x_user_defined => "x-user-defined",
            else => charset.encodingName(self.kind),
        };
    }

    pub fn canonicalName(self: Encoding) []const u8 {
        return self.name();
    }
};

pub fn forLabel(label: []const u8) Error!Encoding {
    return Encoding.forLabel(label);
}

fn lookup(label: []const u8) Error!Encoding {
    const trimmed = std.mem.trim(u8, label, "\t\n\x0c\r ");
    if (trimmed.len == 0 or trimmed.len > max_label_bytes) return error.UnknownEncoding;
    var normalized: [max_label_bytes]u8 = undefined;
    for (trimmed, 0..) |byte, index| normalized[index] = std.ascii.toLower(byte);
    const key = normalized[0..trimmed.len];
    var first: usize = 0;
    var last = entries.len;
    while (first < last) {
        const middle = first + (last - first) / 2;
        const entry = entries[middle];
        switch (compare(entry.label, key)) {
            .lt => first = middle + 1,
            .gt => last = middle,
            .eq => return if (entry.kind == .replacement) error.UnknownEncoding else .{ .kind = entry.kind },
        }
    }
    return error.UnknownEncoding;
}

// encoding_rs sorts by length, then by reversed label bytes.
fn compare(a: []const u8, b: []const u8) std.math.Order {
    if (a.len < b.len) return .lt;
    if (a.len > b.len) return .gt;
    var index = a.len;
    while (index != 0) {
        index -= 1;
        if (a[index] < b[index]) return .lt;
        if (a[index] > b[index]) return .gt;
    }
    return .eq;
}

const Entry = struct { label: []const u8, kind: Kind };
const entries = [_]Entry{
    .{ .label = "l1", .kind = .windows_1252 },
    .{ .label = "l2", .kind = .iso_8859_2 },
    .{ .label = "l3", .kind = .iso_8859_3 },
    .{ .label = "l4", .kind = .iso_8859_4 },
    .{ .label = "l5", .kind = .windows_1254 },
    .{ .label = "l6", .kind = .iso_8859_10 },
    .{ .label = "l9", .kind = .iso_8859_15 },
    .{ .label = "866", .kind = .ibm866 },
    .{ .label = "mac", .kind = .macintosh },
    .{ .label = "koi", .kind = .koi8_r },
    .{ .label = "gbk", .kind = .gbk },
    .{ .label = "big5", .kind = .big5 },
    .{ .label = "utf8", .kind = .utf8 },
    .{ .label = "koi8", .kind = .koi8_r },
    .{ .label = "sjis", .kind = .shift_jis },
    .{ .label = "ucs-2", .kind = .utf16_le },
    .{ .label = "ms932", .kind = .shift_jis },
    .{ .label = "cp866", .kind = .ibm866 },
    .{ .label = "utf-8", .kind = .utf8 },
    .{ .label = "cp819", .kind = .windows_1252 },
    .{ .label = "ascii", .kind = .windows_1252 },
    .{ .label = "x-gbk", .kind = .gbk },
    .{ .label = "greek", .kind = .iso_8859_7 },
    .{ .label = "cp1250", .kind = .windows_1250 },
    .{ .label = "cp1251", .kind = .windows_1251 },
    .{ .label = "latin1", .kind = .windows_1252 },
    .{ .label = "gb2312", .kind = .gbk },
    .{ .label = "cp1252", .kind = .windows_1252 },
    .{ .label = "latin2", .kind = .iso_8859_2 },
    .{ .label = "cp1253", .kind = .windows_1253 },
    .{ .label = "latin3", .kind = .iso_8859_3 },
    .{ .label = "cp1254", .kind = .windows_1254 },
    .{ .label = "latin4", .kind = .iso_8859_4 },
    .{ .label = "cp1255", .kind = .windows_1255 },
    .{ .label = "csbig5", .kind = .big5 },
    .{ .label = "latin5", .kind = .windows_1254 },
    .{ .label = "utf-16", .kind = .utf16_le },
    .{ .label = "cp1256", .kind = .windows_1256 },
    .{ .label = "ibm866", .kind = .ibm866 },
    .{ .label = "latin6", .kind = .iso_8859_10 },
    .{ .label = "cp1257", .kind = .windows_1257 },
    .{ .label = "cp1258", .kind = .windows_1258 },
    .{ .label = "greek8", .kind = .iso_8859_7 },
    .{ .label = "ibm819", .kind = .windows_1252 },
    .{ .label = "arabic", .kind = .iso_8859_6 },
    .{ .label = "visual", .kind = .iso_8859_8 },
    .{ .label = "korean", .kind = .euc_kr },
    .{ .label = "euc-jp", .kind = .euc_jp },
    .{ .label = "koi8-r", .kind = .koi8_r },
    .{ .label = "koi8_r", .kind = .koi8_r },
    .{ .label = "euc-kr", .kind = .euc_kr },
    .{ .label = "x-sjis", .kind = .shift_jis },
    .{ .label = "koi8-u", .kind = .koi8_u },
    .{ .label = "hebrew", .kind = .iso_8859_8 },
    .{ .label = "tis-620", .kind = .windows_874 },
    .{ .label = "gb18030", .kind = .gb18030 },
    .{ .label = "ksc5601", .kind = .euc_kr },
    .{ .label = "gb_2312", .kind = .gbk },
    .{ .label = "dos-874", .kind = .windows_874 },
    .{ .label = "cn-big5", .kind = .big5 },
    .{ .label = "unicode", .kind = .utf16_le },
    .{ .label = "chinese", .kind = .gbk },
    .{ .label = "logical", .kind = .iso_8859_8_i },
    .{ .label = "cskoi8r", .kind = .koi8_r },
    .{ .label = "cseuckr", .kind = .euc_kr },
    .{ .label = "koi8-ru", .kind = .koi8_u },
    .{ .label = "x-cp1250", .kind = .windows_1250 },
    .{ .label = "ksc_5601", .kind = .euc_kr },
    .{ .label = "x-cp1251", .kind = .windows_1251 },
    .{ .label = "iso88591", .kind = .windows_1252 },
    .{ .label = "csgb2312", .kind = .gbk },
    .{ .label = "x-cp1252", .kind = .windows_1252 },
    .{ .label = "iso88592", .kind = .iso_8859_2 },
    .{ .label = "x-cp1253", .kind = .windows_1253 },
    .{ .label = "iso88593", .kind = .iso_8859_3 },
    .{ .label = "ecma-114", .kind = .iso_8859_6 },
    .{ .label = "x-cp1254", .kind = .windows_1254 },
    .{ .label = "iso88594", .kind = .iso_8859_4 },
    .{ .label = "x-cp1255", .kind = .windows_1255 },
    .{ .label = "iso88595", .kind = .iso_8859_5 },
    .{ .label = "x-x-big5", .kind = .big5 },
    .{ .label = "x-cp1256", .kind = .windows_1256 },
    .{ .label = "csibm866", .kind = .ibm866 },
    .{ .label = "iso88596", .kind = .iso_8859_6 },
    .{ .label = "x-cp1257", .kind = .windows_1257 },
    .{ .label = "iso88597", .kind = .iso_8859_7 },
    .{ .label = "asmo-708", .kind = .iso_8859_6 },
    .{ .label = "ecma-118", .kind = .iso_8859_7 },
    .{ .label = "elot_928", .kind = .iso_8859_7 },
    .{ .label = "x-cp1258", .kind = .windows_1258 },
    .{ .label = "iso88598", .kind = .iso_8859_8 },
    .{ .label = "iso88599", .kind = .windows_1254 },
    .{ .label = "cyrillic", .kind = .iso_8859_5 },
    .{ .label = "utf-16be", .kind = .utf16_be },
    .{ .label = "utf-16le", .kind = .utf16_le },
    .{ .label = "us-ascii", .kind = .windows_1252 },
    .{ .label = "ms_kanji", .kind = .shift_jis },
    .{ .label = "x-euc-jp", .kind = .euc_jp },
    .{ .label = "iso885910", .kind = .iso_8859_10 },
    .{ .label = "iso8859-1", .kind = .windows_1252 },
    .{ .label = "iso885911", .kind = .windows_874 },
    .{ .label = "iso8859-2", .kind = .iso_8859_2 },
    .{ .label = "iso8859-3", .kind = .iso_8859_3 },
    .{ .label = "iso885913", .kind = .iso_8859_13 },
    .{ .label = "iso8859-4", .kind = .iso_8859_4 },
    .{ .label = "iso885914", .kind = .iso_8859_14 },
    .{ .label = "iso8859-5", .kind = .iso_8859_5 },
    .{ .label = "iso885915", .kind = .iso_8859_15 },
    .{ .label = "iso8859-6", .kind = .iso_8859_6 },
    .{ .label = "iso8859-7", .kind = .iso_8859_7 },
    .{ .label = "iso8859-8", .kind = .iso_8859_8 },
    .{ .label = "iso-ir-58", .kind = .gbk },
    .{ .label = "iso8859-9", .kind = .windows_1254 },
    .{ .label = "csunicode", .kind = .utf16_le },
    .{ .label = "macintosh", .kind = .macintosh },
    .{ .label = "shift-jis", .kind = .shift_jis },
    .{ .label = "shift_jis", .kind = .shift_jis },
    .{ .label = "iso-ir-100", .kind = .windows_1252 },
    .{ .label = "iso8859-10", .kind = .iso_8859_10 },
    .{ .label = "iso-ir-110", .kind = .iso_8859_4 },
    .{ .label = "gb_2312-80", .kind = .gbk },
    .{ .label = "iso-8859-1", .kind = .windows_1252 },
    .{ .label = "iso_8859-1", .kind = .windows_1252 },
    .{ .label = "iso-ir-101", .kind = .iso_8859_2 },
    .{ .label = "iso8859-11", .kind = .windows_874 },
    .{ .label = "iso-8859-2", .kind = .iso_8859_2 },
    .{ .label = "iso_8859-2", .kind = .iso_8859_2 },
    .{ .label = "hz-gb-2312", .kind = .replacement },
    .{ .label = "iso-8859-3", .kind = .iso_8859_3 },
    .{ .label = "iso_8859-3", .kind = .iso_8859_3 },
    .{ .label = "iso8859-13", .kind = .iso_8859_13 },
    .{ .label = "iso-8859-4", .kind = .iso_8859_4 },
    .{ .label = "iso_8859-4", .kind = .iso_8859_4 },
    .{ .label = "iso8859-14", .kind = .iso_8859_14 },
    .{ .label = "iso-ir-144", .kind = .iso_8859_5 },
    .{ .label = "iso-8859-5", .kind = .iso_8859_5 },
    .{ .label = "iso_8859-5", .kind = .iso_8859_5 },
    .{ .label = "iso8859-15", .kind = .iso_8859_15 },
    .{ .label = "iso-8859-6", .kind = .iso_8859_6 },
    .{ .label = "iso_8859-6", .kind = .iso_8859_6 },
    .{ .label = "iso-ir-126", .kind = .iso_8859_7 },
    .{ .label = "iso-8859-7", .kind = .iso_8859_7 },
    .{ .label = "iso_8859-7", .kind = .iso_8859_7 },
    .{ .label = "iso-ir-127", .kind = .iso_8859_6 },
    .{ .label = "iso-ir-157", .kind = .iso_8859_10 },
    .{ .label = "iso-8859-8", .kind = .iso_8859_8 },
    .{ .label = "iso_8859-8", .kind = .iso_8859_8 },
    .{ .label = "iso-ir-138", .kind = .iso_8859_8 },
    .{ .label = "iso-ir-148", .kind = .windows_1254 },
    .{ .label = "iso-8859-9", .kind = .windows_1254 },
    .{ .label = "iso_8859-9", .kind = .windows_1254 },
    .{ .label = "iso-ir-109", .kind = .iso_8859_3 },
    .{ .label = "iso-ir-149", .kind = .euc_kr },
    .{ .label = "big5-hkscs", .kind = .big5 },
    .{ .label = "csshiftjis", .kind = .shift_jis },
    .{ .label = "iso-8859-10", .kind = .iso_8859_10 },
    .{ .label = "iso-8859-11", .kind = .windows_874 },
    .{ .label = "csisolatin1", .kind = .windows_1252 },
    .{ .label = "csisolatin2", .kind = .iso_8859_2 },
    .{ .label = "iso-8859-13", .kind = .iso_8859_13 },
    .{ .label = "csisolatin3", .kind = .iso_8859_3 },
    .{ .label = "iso-8859-14", .kind = .iso_8859_14 },
    .{ .label = "windows-874", .kind = .windows_874 },
    .{ .label = "csisolatin4", .kind = .iso_8859_4 },
    .{ .label = "iso-8859-15", .kind = .iso_8859_15 },
    .{ .label = "iso_8859-15", .kind = .iso_8859_15 },
    .{ .label = "csisolatin5", .kind = .windows_1254 },
    .{ .label = "iso-8859-16", .kind = .iso_8859_16 },
    .{ .label = "csisolatin6", .kind = .iso_8859_10 },
    .{ .label = "windows-949", .kind = .euc_kr },
    .{ .label = "csisolatin9", .kind = .iso_8859_15 },
    .{ .label = "csiso88596e", .kind = .iso_8859_6 },
    .{ .label = "csiso88598e", .kind = .iso_8859_8 },
    .{ .label = "unicodefffe", .kind = .utf16_be },
    .{ .label = "unicodefeff", .kind = .utf16_le },
    .{ .label = "csmacintosh", .kind = .macintosh },
    .{ .label = "csiso88596i", .kind = .iso_8859_6 },
    .{ .label = "csiso88598i", .kind = .iso_8859_8_i },
    .{ .label = "windows-31j", .kind = .shift_jis },
    .{ .label = "x-mac-roman", .kind = .macintosh },
    .{ .label = "iso-2022-cn", .kind = .replacement },
    .{ .label = "iso-2022-jp", .kind = .iso_2022_jp },
    .{ .label = "csiso2022jp", .kind = .iso_2022_jp },
    .{ .label = "iso-2022-kr", .kind = .replacement },
    .{ .label = "csiso2022kr", .kind = .replacement },
    .{ .label = "replacement", .kind = .replacement },
    .{ .label = "windows-1250", .kind = .windows_1250 },
    .{ .label = "windows-1251", .kind = .windows_1251 },
    .{ .label = "windows-1252", .kind = .windows_1252 },
    .{ .label = "windows-1253", .kind = .windows_1253 },
    .{ .label = "windows-1254", .kind = .windows_1254 },
    .{ .label = "windows-1255", .kind = .windows_1255 },
    .{ .label = "windows-1256", .kind = .windows_1256 },
    .{ .label = "windows-1257", .kind = .windows_1257 },
    .{ .label = "windows-1258", .kind = .windows_1258 },
    .{ .label = "iso-8859-6-e", .kind = .iso_8859_6 },
    .{ .label = "iso-8859-8-e", .kind = .iso_8859_8 },
    .{ .label = "iso-8859-6-i", .kind = .iso_8859_6 },
    .{ .label = "iso-8859-8-i", .kind = .iso_8859_8_i },
    .{ .label = "sun_eu_greek", .kind = .iso_8859_7 },
    .{ .label = "csksc56011987", .kind = .euc_kr },
    .{ .label = "unicode20utf8", .kind = .utf8 },
    .{ .label = "unicode11utf8", .kind = .utf8 },
    .{ .label = "ks_c_5601-1987", .kind = .euc_kr },
    .{ .label = "ansi_x3.4-1968", .kind = .windows_1252 },
    .{ .label = "ks_c_5601-1989", .kind = .euc_kr },
    .{ .label = "x-mac-cyrillic", .kind = .x_mac_cyrillic },
    .{ .label = "x-user-defined", .kind = .x_user_defined },
    .{ .label = "csiso58gb231280", .kind = .gbk },
    .{ .label = "iso-10646-ucs-2", .kind = .utf16_le },
    .{ .label = "iso_8859-1:1987", .kind = .windows_1252 },
    .{ .label = "iso_8859-2:1987", .kind = .iso_8859_2 },
    .{ .label = "iso_8859-6:1987", .kind = .iso_8859_6 },
    .{ .label = "iso_8859-7:1987", .kind = .iso_8859_7 },
    .{ .label = "iso_8859-3:1988", .kind = .iso_8859_3 },
    .{ .label = "iso_8859-4:1988", .kind = .iso_8859_4 },
    .{ .label = "iso_8859-5:1988", .kind = .iso_8859_5 },
    .{ .label = "iso_8859-8:1988", .kind = .iso_8859_8 },
    .{ .label = "x-unicode20utf8", .kind = .utf8 },
    .{ .label = "iso_8859-9:1989", .kind = .windows_1254 },
    .{ .label = "csisolatingreek", .kind = .iso_8859_7 },
    .{ .label = "x-mac-ukrainian", .kind = .x_mac_cyrillic },
    .{ .label = "iso-2022-cn-ext", .kind = .replacement },
    .{ .label = "csisolatinarabic", .kind = .iso_8859_6 },
    .{ .label = "csisolatinhebrew", .kind = .iso_8859_8 },
    .{ .label = "unicode-1-1-utf-8", .kind = .utf8 },
    .{ .label = "csisolatincyrillic", .kind = .iso_8859_5 },
    .{ .label = "cseucpkdfmtjapanese", .kind = .euc_jp },
};

// This serialization links the target enum to the source table fingerprint.
fn sourceSymbol(kind: Kind) []const u8 {
    return switch (kind) {
        .big5 => "BIG5",
        .euc_jp => "EUC_JP",
        .euc_kr => "EUC_KR",
        .gb18030 => "GB18030",
        .gbk => "GBK",
        .ibm866 => "IBM866",
        .iso_2022_jp => "ISO_2022_JP",
        .iso_8859_10 => "ISO_8859_10",
        .iso_8859_13 => "ISO_8859_13",
        .iso_8859_14 => "ISO_8859_14",
        .iso_8859_15 => "ISO_8859_15",
        .iso_8859_16 => "ISO_8859_16",
        .iso_8859_2 => "ISO_8859_2",
        .iso_8859_3 => "ISO_8859_3",
        .iso_8859_4 => "ISO_8859_4",
        .iso_8859_5 => "ISO_8859_5",
        .iso_8859_6 => "ISO_8859_6",
        .iso_8859_7 => "ISO_8859_7",
        .iso_8859_8 => "ISO_8859_8",
        .iso_8859_8_i => "ISO_8859_8_I",
        .koi8_r => "KOI8_R",
        .koi8_u => "KOI8_U",
        .macintosh => "MACINTOSH",
        .replacement => "REPLACEMENT",
        .shift_jis => "SHIFT_JIS",
        .utf16_be => "UTF_16BE",
        .utf16_le => "UTF_16LE",
        .utf8 => "UTF_8",
        .windows_1250 => "WINDOWS_1250",
        .windows_1251 => "WINDOWS_1251",
        .windows_1252 => "WINDOWS_1252",
        .windows_1253 => "WINDOWS_1253",
        .windows_1254 => "WINDOWS_1254",
        .windows_1255 => "WINDOWS_1255",
        .windows_1256 => "WINDOWS_1256",
        .windows_1257 => "WINDOWS_1257",
        .windows_1258 => "WINDOWS_1258",
        .windows_874 => "WINDOWS_874",
        .x_mac_cyrillic => "X_MAC_CYRILLIC",
        .x_user_defined => "X_USER_DEFINED",
        else => unreachable,
    };
}

test "WHATWG label table count order and source mapping fingerprint" {
    try std.testing.expectEqual(source_label_count, entries.len);
    var accepted: usize = 0;
    var replacement: usize = 0;
    var seen: [@typeInfo(Kind).@"enum".fields.len]bool = @splat(false);
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    for (entries, 0..) |entry, index| {
        if (index != 0) try std.testing.expect(compare(entries[index - 1].label, entry.label) == .lt);
        try std.testing.expect(entry.label.len <= max_label_bytes);
        hash.update(entry.label);
        hash.update("\t");
        hash.update(sourceSymbol(entry.kind));
        hash.update("\n");
        if (entry.kind == .replacement) {
            replacement += 1;
        } else {
            accepted += 1;
            seen[@intFromEnum(entry.kind)] = true;
        }
    }
    try std.testing.expectEqual(accepted_label_count, accepted);
    try std.testing.expectEqual(@as(usize, 6), replacement);
    var kinds: usize = 0;
    for (seen) |present| if (present) {
        kinds += 1;
    };
    try std.testing.expectEqual(canonical_encoding_count, kinds);
    var actual: [32]u8 = undefined;
    hash.final(&actual);
    const expected = [_]u8{ 0xd0, 0x58, 0xf7, 0x21, 0x01, 0x59, 0x9e, 0x35, 0xa0, 0x00, 0xbf, 0x3e, 0xdb, 0x4c, 0x0f, 0x1a, 0x9d, 0xce, 0xbf, 0x7c, 0xbf, 0xe2, 0x1e, 0x33, 0xe4, 0xd3, 0xab, 0x6c, 0x38, 0x88, 0xa5, 0x63 };
    try std.testing.expectEqualSlices(u8, &expected, &actual);
}

test "every WHATWG label accepts ASCII case and only surrounding ASCII whitespace" {
    for (entries) |entry| {
        var padded: [max_label_bytes + 5]u8 = undefined;
        padded[0] = ' ';
        padded[1] = '\t';
        for (entry.label, 0..) |byte, index| padded[index + 2] = std.ascii.toUpper(byte);
        @memcpy(padded[entry.label.len + 2 ..][0..3], "\r\n ");
        const mixed = padded[0 .. entry.label.len + 5];
        if (entry.kind == .replacement) {
            try std.testing.expectError(error.UnknownEncoding, forLabel(entry.label));
            try std.testing.expectError(error.UnknownEncoding, Encoding.forLabel(mixed));
        } else {
            try std.testing.expectEqual(entry.kind, (try forLabel(entry.label)).kind);
            const resolved = try Encoding.forLabel(mixed);
            try std.testing.expectEqual(entry.kind, resolved.kind);
            try std.testing.expectEqual(entry.kind, (try forLabel(resolved.name())).kind);
        }
    }
}

test "WHATWG ambiguous aliases and canonical names differ from ICU aliases" {
    for ([_][]const u8{ "ascii", "US-ASCII", "latin1", "iso-8859-1", "iso88591", "cp819" }) |label| {
        const resolved = try forLabel(label);
        try std.testing.expectEqual(Kind.windows_1252, resolved.kind);
        try std.testing.expectEqualStrings("windows-1252", resolved.canonicalName());
    }
    try std.testing.expectEqual(Kind.utf16_le, (try forLabel("utf-16")).kind);
    try std.testing.expectEqual(Kind.x_user_defined, (try forLabel("x-user-defined")).kind);
    try std.testing.expectEqualStrings("Shift_JIS", (try forLabel("ms932")).name());
    try std.testing.expectEqualStrings("gb18030", (try forLabel("gb18030")).name());
    try std.testing.expectEqualStrings("Big5", (try forLabel("big5-hkscs")).name());
}

test "replacement reserved controls and punctuation-normalized ICU aliases are rejected" {
    for ([_][]const u8{
        "auto",            "none",        "AUTO",        " NONE ",    "",          " \t\r\n",        "UTF_8",             "utf 8",       "windows1252", "latin-1",
        "iso_8859_1",      "utf-32",      "utf-32le",    "utf-32be",  "utf-7",     "x_user_defined", "unicode-2-0-utf-8", "replacement", "hz-gb-2312",  "iso-2022-cn",
        "iso-2022-cn-ext", "iso-2022-kr", "csiso2022kr", "\x0butf-8", "utf-8\x0b", "\xc2\xa0utf-8",  "utf-8\xc2\xa0",     "utf-8\x00",   "utf-8,",
    }) |label| try std.testing.expectError(error.UnknownEncoding, forLabel(label));
    try std.testing.expectEqual(Kind.utf8, (try forLabel("\x0cUTF-8\x0c")).kind);
}
