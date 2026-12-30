# Search test report

The suite covers the public API in `search_test.odin`, differential and
integration checks in `diff_test.odin`, and fault injection, file handling
and concurrency in `repair_test.odin`.

Run `mise run test` for the native suite, consumer examples, SQLite link
checks, Lean audit and Quint replay. Separate allocation sweeps exercise
caller-owned results and individual temporary requests inside the query
arena. Each failure must leave the handle usable and release owned memory.

## What the new tests cover

| Area | Test | What it checks |
|---|---|---|
| Differential | `test_differential_against_oracle` | Six seeded random corpora (40 rows, two scopes, three kinds, pages 0/5/10/15 and 0..2, ASCII words in mixed case with varied separators, empty fields). Half the rows arrive by `upsert`, then every partition is `rebuild`-ed. 24 probe queries in strict and relaxed mode, with and without page filters 0, 5, 1. An oracle that shares no code with the package (plain token split, lowercase containment, the stage gates of `design.md`) must agree on the returned key set, each hit's stage, each hit's coverage, stage order, duplicate-free output, scope and kind, page filter, and the substring list order (coverage, numeric page, binary id). Stored fields, page and metadata must round-trip. |
| Differential | `test_strict_order_matches_direct_bm25` | The strict order equals a hand-written `bm25(words, 3, 1, 2, 1)` statement run directly on the tables, including tie order. Exposed scores never increase. |
| Boundary | `test_limit_boundaries` | Limits 1 to 7, a limit that the non-ASCII supplement could exceed, and a limit of 2^40. |
| Boundary | `test_page_number_boundaries` | Pages 0, 1, 9, 10 and 4294967295 sort numerically. Page filter on the extremes. Non-canonical page ids (`01`, `+1`, `-0`, spaces, `0x1`, 2^32, full-width digit) are refused. |
| Boundary | `test_text_boundaries` | Seven malformed UTF-8 shapes and four NUL placements in title, body, tags, context, metadata, id, scope, query text, get and remove arguments. Empty fields. Invalid enum values in every entry point. Blank identities including NBSP and ideographic space. Rejections leave the stored row intact. |
| Boundary | `test_mixed_scripts_emoji_and_punctuation` | Latin case, kanji, one and two scalar Japanese, emoji, hyphen and underscore terms, parentheses, lone quotes, `*`, `NEAR(...)` and `title:` all as data, in strict and relaxed mode. |
| Boundary | `test_long_inputs_do_not_truncate` | A 100 KB word, a 10 KB id and a 200 term query. |
| Identity | `test_identity_is_bytewise_and_kind_scoped` | Scopes that differ by case or a trailing space, one id in every kind, removal of one identity only. |
| Mutation | `test_message_move_replaces_old_location` | A moved message with every field replaced. Old words, trigram needles and short needles return nothing (a single row would otherwise hide a stale posting), and the posting counts stay at one. |
| Mutation | `test_posting_counts_track_rows_through_mutations` | Rows, word postings and trigram postings agree, with no orphans, after upsert, replace, remove, rebuild, clear and rejected batches. |
| Mutation | `test_rebuild_touches_only_its_partition` | A rebuild or clear changes one (scope, kind) and nothing else. |
| Allocation | `test_query_results_do_not_leak` | A tracking allocator sees no live allocation and no bad free after queries of every stage, rejected queries, `get` and a result that outlives a later mutation. |
| Allocation | `test_mutations_and_close_do_not_leak` | The same for open, upsert, rejected writes, rebuild, remove, an injected write failure and close. |
| Allocation | `test_allocator_failure_is_reported_not_swallowed` | Fails the n-th allocation for n below 400 and requires either complete results or an error with no results, no leak and no bad free. |
| Integration | `test_bukko_session_over_file_with_reopen` | Knowledge, page and chat records in one file, with length-prefixed scopes, reopen, relaxed document search, numeric page order, a Japanese-only page found by token, trigram and short path, this-page chat filter, metadata preserved and not searched, and a partition refresh. |
| Integration | `test_two_handles_see_committed_writes_only` | A second handle sees only committed state, and sees a rolled back delete as never having happened. |
| Integration | `test_close_leaves_no_sidecars_outside_owned_dir` | Fixtures are in the private directory of `raven builds run`, and no journal, WAL or shm file remains after close. |
| Spans | `test_spans_reassemble_valid_windows` | Every window is contiguous, alternates match and plain runs, is valid UTF-8 and reassembles to the field slice. Each match slice lowercases to the needle (including `NEEDLE`). |

## Round 2 regression tests (`search/repair_test.odin`)

The [second review](review.md) records the results for the repair cases.
Run `mise run test:search` for the package tests. Each file-backed test
creates its own directory under `RAVEN_RUN_DIR` and removes only that directory.
The repeated-name test checks that a second allocation preserves the first
fixture and its marker.

| Test | What it checks |
|---|---|
| `test_query_survives_failure_of_every_result_allocation` | Ten queries over every stage. Request 0, 1, 2 ... of the index and result allocator fails in turn. Success must equal the clean result. Failure is `Allocation` with a nil result. The live count returns to the idle baseline. A fresh query matches the clean one. The sweep must end at exactly the clean request count. |
| `test_query_survives_failure_of_every_scratch_allocation` | The same through `Index.wrap_scratch`, which reaches each planning request (parse, tables, candidate lists, fold buffers, highlight runs) that the first sweep cannot. |
| `test_get_survives_failure_of_every_allocation` | The same for `get`, including a missing key. |
| `test_rebuild_survives_failure_of_every_allocation` | A failed rebuild keeps the whole old partition and is `Allocation`. Duplicate batches stay `Invalid`. |
| `test_open_memory_survives_allocation_failure`, `test_open_file_survives_allocation_failure_without_clobbering` | No handle, no leak and no created file after a failed open. A foreign file stays byte for byte intact. |
| `test_text_builders_report_allocation_failure` | `fold_runes`, `parse_query`, `fts_phrase`, `rune_offsets` return `Allocation` and never a short slice. |
| `test_query_keeps_handle_when_transaction_already_ended` | A vanished read transaction is `Storage`, the handle is not retired and the next query and write work. |
| `test_relaxed_repeated_term_falls_back_to_its_distinct_term` | `foo  FOO` and `検索 検索` with relaxed find the substring rows. Strict does not. |
| `test_touching_occurrences_keep_their_count_and_one_run` | `abab`, `needleneedle`, `検索検索`, separated matches and 100 occurrences: full count, alternating runs. |
| `test_relaxed_fusion_orders_equal_coverage_by_reciprocal_rank` | Order `m3,m4,m2,m1` and scores 1/61, 1/61, 1/62, 1/63. Plain id order would differ. A row in both lists is strict. |
| `test_symlinks_are_refused_and_never_followed` | Valid and dangling links are `Invalid`, the link and the target bytes are untouched, and nothing is created behind a dangling link. |
| `test_open_waits_for_a_briefly_locked_index` | A 60 ms exclusive lock does not make a valid index look unreadable. |
| `test_definition_check_only_trusts_tables` | A trigger with the table's name, created first, does not stand in for the table. |
| `test_bind_errors_are_classified` | `Allocation`, `Invalid` (over the length limit) and `Storage` (bad index) at the binding layer. |
| `test_oversized_value_is_invalid_and_rolls_back` | Through `upsert`: `Invalid`, unchanged rows and postings, usable handle. |

The replay (`search/replay`) now also checks, for every hit of every probe, the scope, kind,
page filter, stage, stored fields and a counted highlight. It probes four spellings of each
word (token, repeated relaxed term, two letter prefix, three letter body piece) over three
kinds with an id shared by all of them, and it checks that a document refuses a page filter.
