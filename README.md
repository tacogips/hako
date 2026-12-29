# Hako

Hako is an embedded full-text search engine library for Odin. It links SQLite
FTS5 into the application and stores the index in memory or a local file.
The current build target is macOS with Odin dev-2026-12.

## Embed in an Odin application

Install Odin dev-2026-12, Python 3.13, Git, make and the Xcode Command Line
Tools. Add Hako and initialize its pinned dependencies from your application
root.

```sh
git submodule add https://github.com/tacogips/hako.git vendor/hako
git -C vendor/hako submodule update --init --depth 1 vendor/sqlite vendor/raven
python3 -B vendor/hako/scripts/build_raven.py
python3 -B vendor/hako/scripts/sqlite.py --raven vendor/hako/.raven/raven
vendor/hako/.raven/raven builds prepare --project .
odin build vendor/hako/examples/embedded -collection:hako=vendor/hako -out:.raven/embedded
.raven/embedded
```

Raven's pinned CLI is required even for native builds. It prepares each
project's `.raven` output, so Odin never creates it. Use `import "hako:search"` with the same collection flag in your app.
The [example](examples/embedded/main.odin) indexes the same document in
two scopes and searches just one. Set a positive limit. Free query results
with `search.free_hits` and close the index after use.

## Build and verification

The build works offline once dependencies and tools are installed. It
generates the SQLite [amalgamation](https://sqlite.org/amalgamation.html)
and compiles a static library under `.raven`. See `.raven/sqlite-build.json`
for source revision, flags, compiler and SHA-256 hashes. Concurrent builds
sharing a Raven home use one advisory lock from cache validation through
publication. A waiting builder checks all three artifact hashes after acquiring
the lock. The builder uses
relative paths in a disposable export of the pinned SQLite tree so volumes
with spaces work. Only the generation scripts in the export are adjusted. See also
[embedded dependencies](THIRD_PARTY.md) and [API contract](search/design.md).

A recursive clone fetches SQLite and the public Raven verification tools.
Run the native tests, embedding examples and linkage checks first.

```sh
git clone --recurse-submodules https://github.com/tacogips/hako.git
cd hako
mise run test:public
```

Run the full suite for Lean proofs and Quint replays. Older clones that
skipped Raven can fetch it with the explicit checkout command below.

```sh
git submodule update --init --checkout vendor/raven
mise run test
```

## Search behavior

- Identify a record by its scope, kind and id. Use `.Document` for general
  text. Index titles, body, tags and context. Metadata is returned verbatim.
- Terms are literal. The first stage combines terms with AND and ranks them
  with BM25 weights of 3 for titles, 2 for tags and 1 for body and context.
  Set `relaxed = true` to include partial matches.
- Japanese substrings of three or more Unicode scalars use the FTS5 trigram
  index. One- and two-scalar queries scan the filtered rows. Narrow the scope
  or apply a page filter to limit that cost. This is substring search without
  morphological analysis or kana conversion.
- Highlight spans are half-open byte offsets into the selected original
  field. Use them before freeing the hits. The match count covers the field,
  including matches outside the displayed snippet.
- `open_file` creates a new index or reopens a compatible Hako database.
  Close the handle only after its callers finish. A rebuild replaces one
  scope and kind in a transaction.

The [Lean model](search/Query.lean) covers phrase quoting and staged result
merging. The native tests exercise SQLite, ranking, Japanese matches,
file persistence, rollback, allocation ownership and caller-visible results.

Run `mise run test:consumer` to exercise the public API against a file
with a Japanese name. Six separate processes check 検, 検索 and 検索語
across insertion, replacement, rebuild, rejected rebuilds, deletion and
reopening. The test checks UTF-8 highlight offsets and verifies that records
with the same ID in another scope or kind stay unchanged.

The [Quint model](search/index.qnt) checks that postings and stored records
agree after writes. Raven replays 100 sampled histories of up to 60 steps
against fresh in-memory Hako indexes, checking scoped queries after each step.
The finite model has over 7.7 billion reachable configurations of stored rows
alone. The regular test task uses the Rust simulator and replay. Run the
exhaustive check separately with a ready Veil installation.

```sh
mise run build:raven
mise exec -- .raven/raven veil install --check
mise exec -- .raven/raven quint verify search/index.qnt --invariant safe
```
