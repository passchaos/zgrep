//! Shared search configuration and borrowed sink events.
const std = @import("std");
const Span = @import("../matcher.zig").Span;

/// Monotonic cooperative cancellation, shared by a bounded search batch.
/// Keep it alive throughout every search; do not replace it while in use.
pub const CancellationToken = struct {
    flag: std.atomic.Value(bool) = .init(false),
    parent: ?*const CancellationToken = null,
    pub const init: CancellationToken = .{};

    pub fn cancel(self: *CancellationToken) void {
        self.flag.store(true, .release);
    }

    pub fn isCanceled(self: *const CancellationToken) bool {
        return self.flag.load(.acquire) or if (self.parent) |parent| parent.isCanceled() else false;
    }
};

pub const Options = struct {
    before_context: usize = 0,
    after_context: usize = 0,
    invert: bool = false,
    crlf: bool = false,
    terminator: u8 = '\n',
    binary: enum { quit, text, convert } = .text,
    binary_byte: u8 = 0,
    max_count: ?u64 = null,
    count_matches: bool = false,
    line_number: bool = true,
    multiline: bool = false,
    encoding: ?@import("../encoding/labels.zig").Encoding = null,
    bom_sniffing: bool = true,
    cancellation: ?*const CancellationToken = null,
};

pub const GroupRange = struct { start: u64, end: u64 };
pub const MatchContext = struct {
    /// Borrowed source buffer containing the event line. Valid only while the
    /// sink callback runs; start is the line's byte offset within this buffer.
    buffer: []const u8,
    start: usize,
};
pub const Event = struct {
    kind: enum { match, context, context_break, binary },
    bytes: []const u8 = "",
    line_number: u64 = 0,
    byte_offset: u64 = 0,
    /// First match relative to bytes; absent for inverted matches.
    span: ?Span = null,
    /// Complete, possibly adjacent source line range for one multiline sink
    /// group, relative to the full decoded input. Printers may split it into
    /// records according to actual crossing submatches. Absent on ordinary
    /// lines and context events.
    group: ?GroupRange = null,
    /// Preserve preceding bytes when printers rediscover matches in a line.
    /// Null permits callers to construct independent single-line events.
    matching: ?MatchContext = null,
};

pub const Sink = struct {
    context: ?*anyopaque,
    emit: *const fn (?*anyopaque, Event) anyerror!bool,
};

pub const Stats = struct {
    matched_lines: u64 = 0,
    match_groups: u64 = 0,
    matches: u64 = 0,
    bytes_searched: u64 = 0,
    binary_offset: ?u64 = null,
    stopped: bool = false,
};

pub const ReaderOptions = struct {
    /// Read once per fill; do not wait to fill this buffer before searching.
    buffer_size: usize = 64 * 1024,
    /// Maximum bytes in a single decoded line, including its terminator.
    max_line_bytes: ?usize = null,
    /// Limit raw input read. An early sink/max-count stop avoids further reads.
    max_bytes: std.Io.Limit = .unlimited,
};
