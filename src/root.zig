//! Compiled pattern matching, line search and recursive file discovery.
//! Matchers own their memory. Events borrow the searched buffer and are valid
//! during the sink callback. Use a separate Matcher for each concurrent worker.
pub const matcher = @import("matcher.zig");
pub const Matcher = matcher.Matcher;
pub const MatchOptions = matcher.Options;
pub const Span = matcher.Span;
pub const CaptureMatch = matcher.CaptureMatch;
pub const printer = @import("printer/root.zig");
pub const searcher = @import("searcher.zig");
pub const parallel = @import("search/parallel.zig");
pub const Searcher = searcher.Searcher;
pub const SearchOptions = searcher.Options;
pub const ReaderOptions = searcher.ReaderOptions;
pub const SearchWorkspace = searcher.Workspace;
pub const Sink = searcher.Sink;
pub const Event = searcher.Event;
pub const GroupRange = searcher.GroupRange;
pub const MatchContext = searcher.MatchContext;
pub const CancellationToken = searcher.CancellationToken;
pub const Stats = searcher.Stats;
pub const glob = @import("glob.zig");
pub const ignore = @import("ignore.zig");
pub const Ignore = ignore.Ignore;
pub const types = @import("types.zig");
pub const Types = types.Types;
pub const walk = @import("walk.zig");
pub const file_identity = @import("fsz_identity");
pub const FileIdentity = file_identity.Identity;
pub const encoding = @import("encoding.zig");
pub const Encoding = encoding.Encoding;
pub const input = @import("input.zig");
pub const Input = input.Input;
pub const stream_decoder = @import("stream_decoder.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
