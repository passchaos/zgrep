# File type filtering

`src/types.zig` implements ripgrep's file type definitions and ordered `-t` /
`-T` selections. It reuses zgrep's glob matcher and icuz's Unicode properties;
the sibling audit found no standalone file type selection component to reuse.

The complete built-in table comes from
[`crates/ignore/src/default_types.rs`](https://github.com/BurntSushi/ripgrep/blob/3e85c6c148fdce38a99ceeb9d2780dc7b03b4a4f/crates/ignore/src/default_types.rs)
at revision `3e85c6c148fdce38a99ceeb9d2780dc7b03b4a4f` (the current ripgrep 16.0.0 reference).
It contains all 231 names and aliases and all 647 glob entries. The imported
table retains the upstream source notice and complete MIT license in
`src/filter/default_types.zig`. Built-in names and globs borrow static storage;
custom definitions and selection names own their storage.

Initialize `Types` only when type options or a type list are requested. Apply
`add`, `clear`, and `select` in their original command-line order, then call
`validateSelections` before matching files. `deinit` releases every owned
definition, selection, and container. Matching does not allocate.

```zig
var types = try Types.init(allocator);
defer types.deinit();
try types.select("project", false);
try types.add("project:include:rust,zig");
try types.validateSelections();
if (types.matches("src/main.zig")) {
    // Search this file.
}
```

An ordinary definition is `name:glob`. An include is
`name:include:type1,type2`; it copies those existing definitions immediately.
Changes to an included source later do not change the copy. Names contain
Unicode letters or numbers, and the name `all` is reserved. Malformed
definitions and missing include sources return `InvalidDefinition`. Adding
globs is atomic on allocation failure.

`select(name, false)` adds a positive selection, and `select(name, true)` adds
an exclusion. The last selection matching a file name wins. With any positive
selection, unmatched files are rejected; with exclusions alone, unmatched
files pass. Patterns are case-sensitive and apply to the basename, so a glob
containing a path separator cannot match a file merely because its parent
directory has that name. Callers apply this filter to files and continue
traversing directories independently.

`matched(path)` returns `Types.Decision`: `whitelist` for a matching positive
selection, `ignore` for a matching exclusion or a file unmatched by positive
selections, and `none` otherwise. The caller can use `whitelist` to admit
`.hidden.rs` when Rust files are explicitly selected. With exclusions alone,
an accepted file of another type yields `none`, so normal hidden-file
filtering still applies. `matches(path)` wraps this same single scan and
returns whether the decision permits the file.

`select("all", ...)` expands to the type names present at that moment. It does
not include types added later. `clear` deletes one whole type definition;
unknown names, including `all`, are successful no-ops. Selections remain
recorded after a clear. Unknown selections are checked after all operations:
selecting a type before adding it succeeds, while selecting `all` and then
clearing `rust` returns `UnrecognizedFileType` during validation. Clearing
`rust` before selecting `all` succeeds. Only selected definitions have their
glob syntax checked, returning `InvalidGlob` for malformed patterns.
Selected type globs require closed bracket classes, as globset's type matcher
does, and ignore empty brace alternatives. They reuse the glob library's
checked options rather than its permissive Gitignore defaults.

Type selections do not override an ignore-file rejection. In the reference
`ignore/src/dir.rs`, explicit glob overrides are checked first, then ignore
rules, then types; an ignore rejection returns before the type check. A type
whitelist therefore cannot restore a file rejected by an ignore rule.

`writeList` validates selections and writes all definitions in name order,
with sorted globs and duplicates retained, using `name: glob, glob\n`. The
canonical current-reference list has SHA-256
`3572841b91c4ae3e95f35a4673952f4bb6b897c02e66eeb3796cc0cdb00e1602`.
The imported Rust source has SHA-256
`36fa9973724472c6ee66d2a1e9867b4c6c8946f66bb9ec5e154ef11cbedf4ae4`.

The older local ripgrep 15.0.0 list was checked against its matching tag and
contains 217 names and 601 globs. The current reference adds `c3`, `container`,
`hurl`, `mojo`, `ninja`, `pkgbuild`, `powershell`, `proto`, `pwsh`, `rego`,
`rocq`, `scheme`, `ssa`, and `toit`; it also changes `lisp`, `lock`, `msbuild`,
and `ps`. The implementation uses the complete current reference table.

Focused tests cover positive and negative selections, overlapping types,
`all` snapshots, Unicode names, include copies, repeated self-includes, clear
and delayed validation, list ordering and its full-table digest, borrowed and
owned storage, and allocation failure cleanup. The repository's serialized Debug and
ReleaseFast gates passed, and the complete type list agrees with the reference
in the 611-case differential suite.
