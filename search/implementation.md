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

## Round 2 repairs

Each item answers a finding of `search/review.md`. The regression tests are in
`search/repair_test.odin` and were written so that the earlier code fails them.

| Finding | Repair | Test |
|---|---|---|
| 1. Allocation failure | Every `make`, `append`, string copy and builder in `text.odin`, `highlight.odin` and `search.odin` is checked and reported as `Allocation`. `fold_runes` and `rune_offsets` count scalars with the same loop that fills them and never hand back a short slice. Hidden growth in built-in maps is gone: `table.odin` is an insertion-ordered table whose growth and insert report failure and stay consistent. `rebuild` finds duplicate ids by sorting a checked copy instead of a map. `fts_phrase` and `fts_and` compute the exact size first and make one allocation. `open_memory` now closes its connection if the handle cannot be allocated. | `test_query_survives_failure_of_every_result_allocation`, `..._scratch_allocation`, `test_get_...`, `test_rebuild_...`, `test_open_memory_...`, `test_open_file_...`, `test_text_builders_report_allocation_failure` |
| 2. Query rollback | `query` rolls back only while SQLite reports an open transaction. If SQLite already ended it, the handle stays usable and the result (computed without its snapshot) is refused with `Storage`. | `test_query_keeps_handle_when_transaction_already_ended` |
| 3. Repeated term | `wants_term_needles` adds the distinct terms whenever relaxed and the whole text is not itself the single term. | `test_relaxed_repeated_term_falls_back_to_its_distinct_term`, oracle gate in `diff_test.odin` |
| 4. Touching runs | `match_count` counts every occurrence. `window_spans` coalesces touching matched runs, so runs alternate. | `test_touching_occurrences_keep_their_count_and_one_run` |
| 5. Surface | All SQLite declarations and constants, SQL strings, tuning constants and `readlink` are `@(private)`. The exported names are exactly those of `design.md`, plus the type `Index` whose fields Odin cannot hide. | Check with `odin doc search` (see below) |
| 6. Files and errors | Symlink tests (valid target and dangling). `check_existing` sets the busy timeout. `expect_definition` selects `type = 'table'`. Binding returns `Error`: `Allocation` for no memory, `Invalid` for a value over SQLite's length limit, `Storage` otherwise. | `test_symlinks_are_refused_and_never_followed`, `test_open_waits_for_a_briefly_locked_index`, `test_definition_check_only_trusts_tables`, `test_bind_errors_are_classified`, `test_oversized_value_is_invalid_and_rolls_back` |
| 7. Proof and trace | `Query.lean` models the needle choice (`needles`, `needles_cover`, `needles_repeat`, `needles_strict`). `index.qnt` has three kinds, ids shared across kinds and a rejected document page. Replay checks scope, kind, page filter, stage, stored fields and a counted highlight for every hit, and probes strict, repeated relaxed, short and trigram routes. The relaxed reciprocal rank order has its own unit test. | `test_relaxed_fusion_orders_equal_coverage_by_reciprocal_rank`, replay |

### How the allocation sweeps work

The scratch arena serves every planning request from one 64 KB block, so failing the
allocator behind it reaches only the first request. `Index.wrap_scratch` (a test hook,
nil in use) wraps the scratch allocator itself. A sweep counts the requests of one clean
call, then fails request 0, 1, 2 ... one at a time and requires:

- success only with exactly the clean result, otherwise `Allocation` and a nil result;
- the live allocation count back at the idle index baseline and no bad free;
- a fresh query that matches the clean result and a handle that is not retired;
- the sweep to end at exactly the clean request count, so no request was skipped.

The result and index allocator and the scratch allocator are swept separately, for ten
queries that cover strict, relaxed, trigram, one scalar, emoji, repeated term, ASCII
fallback, page filter and limit 1.

### Hooks used by tests

`Index.fault_after` (write failure), `Index.after_begin` (runs inside `query` after its
transaction begins) and `Index.wrap_scratch` / `wrap_user`. They are nil in use. Odin cannot
hide struct fields, so treat `Index` as opaque.

### Not verified in this pass

This pass was edited without a compiler or test runner available (shell commands for Odin
and mise needed approval). Nothing below has been compiled or run:
`odin test search -vet -out:.raven/search-tests`, `mise run build:raven build:sqlite`,
`.raven/raven lean prove search/Query.lean`, `.raven/raven quint check search/index.qnt`,
the replay build and `RAVEN_RUNNER=search/replay .raven/raven quint test search/index.qnt safe 100 60 12345`.
Run `odin doc search` or `odin doc search -all-packages` to confirm that no `sqlite3_*`,
`SQLITE_*`, `SQL_*` or `readlink` name is exported.
