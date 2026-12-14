# Ignore rules and path globs

`src/ignore.zig` provides `Ignore.init(allocator)`, `deinit()`,
`addFile(contents, base)`, `checkpoint()`, `restore(position)`, and
`isIgnored(relative_path, is_dir)`. Both file contents and the containing
directory's `base` are copied. The caller may free or change its input buffers
after `addFile` returns. Addition is atomic: invalid ranges, dangling escapes,
or allocation failures leave the preceding stack intact. Checkpoints are opaque
file-stack positions; they are meaningful only for the instance and active
stack from which they were obtained.

The module parses the shared `.gitignore` and `.ignore` syntax. It handles blank
lines, comments beginning with `#`, escaped leading `\#` and `\!`, `!` negation,
directory-only trailing `/`, scope-anchored leading `/`, CRLF, a leading UTF-8
BOM, and trailing unescaped spaces. Leading spaces are significant. Bare `!`,
`/`, and `!/` do not add rules. A slashless unanchored pattern matches an entry's
basename at any depth within its scope. Patterns containing a slash match the
entire path relative to their ignore file's directory. Later matching rules
win, so deeper ignore files can override rules inherited from outer scopes.

`src/glob.zig` provides allocation-free `matches(pattern, path)` and
`validate(pattern)`. Matching is case-sensitive and consumes the whole path.
`*` matches any bytes within a component, `?` matches one byte, and bracket
classes support byte ranges, `!`/`^` negation, literal leading `]`, and literal
leading/trailing `-`. A slash cannot match a class, including a negated class.
Backslash escapes the next byte outside a class. An unclosed `[` is literal,
matching ripgrep's default ignore parser. A component exactly equal to `**`
matches zero or more whole components: `**/name`, `a/**/b`, and `foo/**` support
recursive matching. `foo/**` matches entries under `foo`, but leaves the
directory `foo` itself traversable. Repeated stars embedded in a component,
such as `a**b`, behave as `*`. Leading dots and newline bytes receive no special
treatment. The matcher uses iterative backtracking for stars and recursive
components, without recursive calls or temporary allocations.

Both arguments to `Ignore` must describe root-relative slash-separated paths.
An empty base or `.` denotes the root. Leading `./` and trailing `/` are removed;
interior `.`/`..`, repeated separators, absolute paths, and Windows backslash
separators must be normalized by the caller. The scope directory itself is not
matched by rules loaded from that directory.

A directory walker should save a checkpoint on entry, load `.gitignore` before
`.ignore` to give `.ignore` later-rule priority, check each child with
`isIgnored`, descend only into included directories, and restore the checkpoint
when it leaves the directory. A child negation cannot reopen an ignored parent:
for `build/` followed by `!build/keep.txt`, the walker skips `build` before it
could encounter `keep.txt`. `isIgnored` intentionally checks only the requested
entry. Calling it directly on the child reports the child negation and does
not reproduce ancestor pruning.

This module does not discover ignore files or enforce repository boundaries,
load `.git/info/exclude` or global Git configuration, distinguish the precedence
of rule sources beyond call order, handle hidden-file defaults, or apply command
line overrides. Those choices belong to the walker/CLI. POSIX named bracket
classes, brace alternatives, case-insensitive matching, and Unicode character
class ranges remain to be implemented. Ordinary UTF-8 literals match their
encoded bytes; `?` and ranges use byte semantics. Validation errors currently
reject the entire added file rather than returning ripgrep's per-line partial
diagnostics. There is no compiled glob set or indexing; matching scans rules in
reverse order and reparses their globs.

The implementation was checked against ripgrep's
`crates/ignore/src/gitignore.rs` (`add_line`, `matched_stripped`, and
`trim_trailing_unescaped_spaces`) and `crates/globset/src/glob.rs`
(`parse_star`, `parse_class`, and separator handling). Tests cover ownership and
rollback, nested scopes, checkpoint restoration, anchors, negation, directory
flags, comments/escapes/whitespace, bracket syntax, and recursive-star paths.
