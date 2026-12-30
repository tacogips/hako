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
(
  set -e
  work="$(mktemp -d)"
  trap 'rm -rf -- "$work"' EXIT
  odin build vendor/hako/examples/embedded -collection:hako=vendor/hako -o:none -out:"$work/embedded"
  "$work/embedded"
)
```

Use `import "hako:search"` with the same collection flag in your app.
The [example](examples/embedded/main.odin) indexes the same document in
two scopes and searches just one. Set a positive limit. Free query results
with `search.free_hits` and close the index after use.

## Build and verification

The build works offline once dependencies and tools are installed. It
generates the SQLite [amalgamation](https://sqlite.org/amalgamation.html)
and compiles a static library under `lib/`. See `lib/sqlite-build.json` for
the source revision, flags, compiler and SHA-256 hashes. Concurrent builds
of the same checkout use one advisory lock from cache validation through
publication. A waiting builder checks all three artifact hashes after acquiring
the lock. The builder uses
relative paths in a disposable export of the pinned SQLite tree so volumes
with spaces work. Only the generation scripts in the export are adjusted. See also
[embedded dependencies](THIRD_PARTY.md) and [API contract](search/design.md).

A recursive clone fetches SQLite and the public Raven verification tools.
The full test task builds `bin/raven` and `lib/` before running the checks.

```sh
git clone --recurse-submodules https://github.com/tacogips/hako.git
cd hako
mise run test
mise exec -- bin/raven verify --list
```

Use `mise run test:public` for the native tests, embedding examples and linkage
checks, or `mise run verify:formal` for proofs, simulation and replay. In an
idle older checkout, run `mise run builds:migrate` once. It finishes with
`raven builds unlink` to remove the old `.raven` link.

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
agree after writes. Raven simulates 1000 samples of up to 60 steps and
replays 100 sampled histories against fresh in-memory Hako indexes, checking
scoped queries after each step. It also replays the checked-in hit-ID trace.
