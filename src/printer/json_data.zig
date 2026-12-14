//! Lossless JSON representation of arbitrary bytes using std.json/base64.
const std = @import("std");

pub const Context = struct {
    allocator: std.mem.Allocator,
    base64: std.ArrayList(u8) = .empty,

    pub fn deinit(self: *Context) void {
        self.base64.deinit(self.allocator);
    }
};

pub const Data = struct {
    bytes: []const u8,
    context: *Context,

    pub fn jsonStringify(self: Data, stringify: *std.json.Stringify) std.Io.Writer.Error!void {
        try stringify.beginObject();
        if (std.unicode.utf8ValidateSlice(self.bytes)) {
            try stringify.objectField("text");
            try stringify.write(self.bytes);
        } else {
            const encoder = std.base64.standard.Encoder;
            const length = encoder.calcSize(self.bytes.len);
            self.context.base64.ensureTotalCapacity(self.context.allocator, length) catch return error.WriteFailed;
            self.context.base64.items.len = length;
            const encoded = encoder.encode(self.context.base64.items, self.bytes);
            try stringify.objectField("bytes");
            try stringify.write(encoded);
        }
        try stringify.endObject();
    }
};
