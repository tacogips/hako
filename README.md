# Hako

An embedded full-text search library for Odin. Hako builds a static SQLite
FTS5 archive for in-process search on macOS. It needs no database server.
The first integration target is Bukko.

## Build the embedded engine

Use a recursive checkout and Odin dev-2026-12, Python 3.13, Git, make and
the Xcode Command Line Tools. The SQLite build uses the checked-in submodule
pin and works offline after checkout and tool installation.

```sh
git submodule update --init --recursive
mise run test:sqlite
```

The link probe checks FTS5 trigram search, short Japanese substrings and
transaction visibility. It runs in memory. Inspect the source revision,
compiler, flags and artifact hashes in `.raven/sqlite-build.json`.
The generated [amalgamation](https://sqlite.org/amalgamation.html) and native
archive stay under `.raven`. See [embedded dependencies](THIRD_PARTY.md).

The [Odin API design](search/design.md) describes the search interface under
development. The link probe covers the underlying SQLite engine.
