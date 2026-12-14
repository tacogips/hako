# Hako

Hako is an embedded full-text search engine library for Odin. It links SQLite
FTS5 into the application and stores the index in memory or a local file.
The current build target is macOS with Odin dev-2026-12.

## Embed in an Odin application

Install Python 3.13, Git, make and the Xcode Command Line Tools. Add Hako
and initialize its pinned SQLite source from your application root.

```sh
git submodule add https://github.com/tacogips/hako.git vendor/hako
git -C vendor/hako submodule update --init --depth 1 vendor/sqlite
python3 vendor/hako/scripts/sqlite.py
mkdir -p .raven
odin build vendor/hako/examples/embedded -collection:hako=vendor/hako -out:.raven/embedded
.raven/embedded
```

Use `import "hako:search"` with the same collection flag in your app.
The [example](examples/embedded/main.odin) indexes the same document in
two scopes and searches just one. Set a positive limit. Free query results
with `search.free_hits` and close the index after use.

## Build and verification

The build works offline once dependencies and tools are installed. It
generates the SQLite [amalgamation](https://sqlite.org/amalgamation.html)
and compiles a static library under `.raven`. See `.raven/sqlite-build.json`
for source revision, flags, compiler and SHA-256 hashes. See also
[embedded dependencies](THIRD_PARTY.md) and [API contract](search/design.md).

From a Hako checkout, run `mise run test:sqlite` for the engine and link
checks or `mise run test:embedded` for the example. For verification with
Raven, also initialize `vendor/raven` and run `mise run test`.
