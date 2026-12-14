# Ignore rules and path globs

`src/ignore.zig` provides `Ignore.init(allocator)`, `deinit()`,
`addFile(contents, base)`, `addFileWithSource(contents, base, source)`,
`addFileWithSourceReport(contents, base, source)`,
`checkpoint()`, `restore(position)`, `matched(path, is_dir)`,
`matchedWithGit(path, is_dir, git_base)`, and `isIgnored(path, is_dir)`.
Both file contents and the containing
directory's `base` are copied. The caller may free or change its input buffers
after `addFile` returns. Addition is atomic: invalid ranges, dangling escapes,
or allocation failures leave the preceding stack intact. Checkpoints are opaque
file-stack positions; they are meaningful only for the instance and active
stack from which they were obtained. `addFile` remains a shorthand for the
`.ignore` source.

`addFileWithSourceReport` provides ripgrep-style partial parsing while leaving
the strict addition methods intact. It retains valid rules and returns an
owned `AddReport` with `invalid_lines`, each containing a one-based `line`
number and `err`. Free the diagnostic array with `report.deinit()`. The report
does not borrow rule storage and may outlive checkpoint restoration.
Allocation failures roll back the complete addition and release both rules
and diagnostics. The caller attaches the filename when displaying line errors.
Every physical input line must be valid UTF-8, including comment lines.
Invalid encoding produces `error.InvalidUtf8`: the report method records that
line and continues with subsequent rules, while strict methods roll back the
complete addition. A leading BOM and CRLF retain their usual handling and
diagnostic line numbers remain one-based. This validation applies only to
ignore-file contents; filesystem candidate paths remain opaque byte strings.

`Source` distinguishes `git_global`, `git_exclude`, `gitignore`, `ignore`,
`custom`, and `explicit`. Their priority from highest to lowest is custom
ignore filenames such as `.rgignore`, `.ignore`, `.gitignore`, Git
`.git/info/exclude`, Git global excludes, then explicit `--ignore-file` files.
Explicit ignore files use ordinary ignore syntax; they are separate from
command-line `-g` overrides, which the walker handles before ignore files.
Source priority wins before scope depth. Within the same source, a deeper
scope wins, followed by the later-added file and later matching line. Thus
a parent `.ignore` can override a child `.gitignore`, independently of file
loading order.

`matched` returns `Decision.none`, `.ignore`, or `.whitelist`. A whitelist is
distinct from having no matching rule: the walker may bypass the default
hidden-file filter for a whitelist, while unmatched hidden entries still use
the default. `isIgnored` is equivalent to `matched(...) == .ignore`.
`matched` considers all loaded sources without imposing a repository barrier,
which supports callers that disable Git's repository requirement.

`matchedWithGit` accepts the nearest Git repository root in the same lexical
path representation as the candidate and rule bases. A null root disables
all three Git sources. A non-null root permits Git rules only for entries at
or below that root, and removes `.gitignore` and Git exclude rules whose own
bases are above or outside it. Git global rules may retain a base in the
current directory or an ancestor; they are enabled for candidates inside the
repository. Non-Git sources remain eligible across repository boundaries.
The caller discovers Git roots, chooses the nearest root, resolves worktree
metadata, and manages which global/exclude files are loaded.
Global and explicit ignore sources follow ripgrep's path fallback: when a
candidate is outside the file's matcher base, the complete candidate is still
matched. Slashless patterns can therefore apply outside the current directory;
anchored patterns retain their current-directory-relative scope. Automatic
directory-local sources continue to require a candidate below their own base.

The module parses the shared `.gitignore` and `.ignore` syntax. It handles blank
lines, comments beginning with `#`, escaped leading `\#` and `\!`, `!` negation,
directory-only trailing `/`, scope-anchored leading `/`, CRLF, a leading UTF-8
BOM, and trailing unescaped spaces. Leading spaces are significant. Bare `!`,
`/`, and `!/` do not add rules. A slashless unanchored pattern matches an entry's
basename at any depth within its scope. Patterns containing a slash match the
entire path relative to their ignore file's directory. Within the same source,
deeper matching rules override rules inherited from outer scopes.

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

`Ignore` accepts slash-separated root-relative or absolute lexical paths;
rule bases and candidates must use the same representation. An empty base or
`.` denotes a relative root. `/` remains the absolute filesystem root and
correctly scopes anchored patterns such as `/etc/secret`. Leading `./` and
trailing `/` are removed, preserving the single root slash. Interior `.`/`..`,
repeated separators and Windows backslash separators must be normalized by the
caller. The scope directory itself is not matched by rules loaded from that
directory.

Set `Ignore.ignore_file_case_insensitive = true` before loading files to match
`git_global` and directory-local `git_exclude`, `gitignore`, `ignore`, and
`custom` sources case-insensitively through the glob module's
`matchesWithOptions` API. Only `explicit` sources remain case-sensitive. Loading uses
`validateOptions` with the same source-specific case option and
`allow_unclosed_class = true`, so pattern validation and matching share Git
ignore syntax and limits. Scope paths still use exact lexical comparison.
The default is case-sensitive for every source.

A directory walker should save a checkpoint on entry, load files with their
corresponding sources, check each child with the appropriate `matched` method,
descend only into included directories, and restore the checkpoint
when it leaves the directory. A child negation cannot reopen an ignored parent:
for `build/` followed by `!build/keep.txt`, the walker skips `build` before it
could encounter `keep.txt`. `isIgnored` intentionally checks only the requested
entry. Calling it directly on the child reports the child negation and does
not reproduce ancestor pruning.

This module does not discover ignore files or load `.git/info/exclude` and
global Git configuration, find repository boundaries, handle hidden-file
defaults, or apply command-line overrides. Those choices belong to the
walker/CLI. Glob syntax capabilities are defined by `src/glob.zig`; ordinary
UTF-8 literals match their encoded bytes and `?` uses byte semantics.
The strict addition methods reject the complete file on invalid globs; callers
wanting valid lines plus per-line diagnostics use `addFileWithSourceReport`.
There is no compiled glob set or indexing; matching scans rules in
reverse order and reparses their globs.

The implementation was checked against ripgrep's
`crates/ignore/src/dir.rs` (`matched`, `matched_ignore`, and Git barrier tests),
`crates/ignore/src/gitignore.rs` (`add_line`, `matched_stripped`, and
`trim_trailing_unescaped_spaces`) and `crates/globset/src/glob.rs`
(`parse_star`, `parse_class`, and separator handling). Tests cover ownership and
rollback under all allocation failures, source priority, nested scopes,
checkpoint restoration, absolute roots, Git barriers, tri-state decisions,
anchors, negation, directory flags, comments/escapes/whitespace, bracket syntax,
and recursive-star paths.
