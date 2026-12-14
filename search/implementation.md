# Search implementation

Implements `search/design.md` for Odin dev-2026-12 on macOS. Public package `search`,
API exactly as designed (`open_memory`, `open_file`, `close`, `upsert`, `remove`,
`rebuild`, `get`, `query`, `free_record`, `free_hits`).

## Verification

Run `mise run test` from the Hako root. The native tests use memory tracking.
The consumer checks include a file reopen and link inspection. Raven checks
the Lean model and replays sampled Quint histories against SQLite.

## Files

| File | Role |
|---|---|
| `sqlite.odin` | `foreign import sqlite "../.raven/libhako_sqlite.a"`, checked wrappers (prepare, bind with explicit length and `SQLITE_TRANSIENT`, column copy, single finalize). |
| `types.odin` | Public types from the design. |
| `text.odin` | UTF-8/NUL validation, one-to-one lowercase folding, term splitting, FTS5 phrase quoting, tie order. |
| `index.odin` | Handles, file safety, schema, atomic upsert/remove/rebuild, `get`, ownership helpers. |
| `search.odin` | Strict, relaxed and substring stages, merge, hydration under one read snapshot. |
| `highlight.odin` | Counted spans with byte offsets on scalar boundaries. |
| `search_test.odin` | Offline tests (`odin test search -vet -out:.raven/search-tests`). |
| `Query.lean` | Model of quoting, strict conjunction and merge, with proofs. |
| `index.qnt` | Independent model of mutation visibility and scoping. |
| `replay/main.odin` | Replays Quint traces on a fresh real memory index. |

## Behavior decisions

- **Schema.** `records` (unique `scope, kind, id`, integer rowid) plus two contentful FTS5
  tables keyed by that rowid: `words` (`unicode61 remove_diacritics 0`) and `grams`
  (`trigram`), columns title, body, tags, context_text. Application id `HAKO`, user
  version 1. Existing files must match the exact table definitions.
- **Mutations** run inside `BEGIN IMMEDIATE ... COMMIT`. A replace deletes old postings,
  updates the row and inserts new postings. Failure rolls back, including after a failed
  commit. If rollback fails the handle is retired and returns `Closed`.
- **Rebuild** deletes the `(scope, kind)` partition from all three tables and inserts the
  batch. Validation of the whole batch happens before the transaction.
- **Strict** is `bm25(words, 3, 1, 2, 1)` with LIMIT bound to the query limit. A term with
  no letters or decimal digits (punctuation, emoji) would vanish from an AND, so such a
  query skips strict and relies on literal containment. The token test is deliberately
  conservative: other number classes are also treated as tokenless, which only moves them
  to the substring path.
- **Relaxed** fetches `50 + admitted` rows per usable term, skips admitted keys, keeps 50,
  then fuses by distinct list count and reciprocal rank (k = 60).
- **Substring gate**: runs when room is left and the query has non-ASCII or nothing was
  found before it. Needles of 3+ scalars use a quoted trigram MATCH on the scoped join
  and verify folded containment per field. 1 and 2 scalar needles stream the scoped
  partition and compare folded runes with reusable buffers.
- **Ties**: numeric page for pages, then binary id. Rowid is never used for order.
- **Memory.** Query internals use a per-call dynamic arena. Results use the caller's
  `context.allocator`. `free_hits` frees records and spans.
- **Files.** Rejects blank, NUL, `:`-prefixed, `file:` paths, symlinks (`readlink` on the
  final component) and non-regular files. New files are created with exclusive create and
  removed again only if initialization fails. Existing files are verified read-only, then
  again under `BEGIN IMMEDIATE`. Busy timeout is 200 ms.
- **Test hook.** `Index.fault_after` fails the n-th write statement. It is for tests only.
  `Index` fields are not hidden by the language, so callers must treat the type as opaque.

## Known limits and risks

- Folding is simple one-to-one Unicode lowercase. SQLite's trigram tokenizer folds
  independently, so an exotic scalar may be found by one and not the other. A trigram miss
  hides the row from the substring stage for needles of 3+ scalars.
- Statements are prepared per call. Hydration loads each winner with one keyed query.
- The 1 to 2 scalar path scans the filtered partition. It is linear in partition size.

## Proof and model scope

`Query.lean` proves, for the model only: quote round trip, well-formed quoting, that the
closing quote is the only unpaired quote (so a term cannot end its phrase or inject an
operator), one phrase per term, exactly n-1 AND tokens, blank query builds nothing, merge
bound, uniqueness, zero limit, eligibility soundness (scope/page predicate), earlier-stage
priority and that the incremental `admit` loop equals the specification. It does not
cover SQLite tokenization, BM25 or float order, relaxed fusion arithmetic, C memory safety
or the link between the model and the Odin source.

`index.qnt` states `safe`: one posting per row with current page and word, no orphans,
and equal filtered word membership via rows and via postings for every scope, kind, word
and page probe. Replay compares real `get` and `query` results with the trace for all keys
and probes after every step. Bounded sampled traces are evidence, not proof.
