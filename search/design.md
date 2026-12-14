# Embedded search design

## Bukko integration contract

Proposed public package `search` for Odin dev-2026-12 on macOS. Import with
`import "hako:search"` and map `-collection:hako=../hako` from the Bukko root.
These are the names and types for implementation. Procedure bodies and private
handle storage are omitted.

```odin
Kind :: enum { Document, Page, Message }
Key :: struct {
    scope: string,
    kind: Kind,
    id: string,
}
Record :: struct {
    key: Key,
    page: u32,
    title, body, tags, context_text, metadata: string,
}
Query :: struct {
    scope: string,
    kind: Kind,
    text: string,
    filter_page: bool,
    page: u32,
    relaxed: bool,
    limit: int,
}
Stage :: enum { Strict, Relaxed, Substring }
Field :: enum { Title, Body, Tags, Context }
Span :: struct { start, end: int, is_match: bool }
Hit :: struct {
    record: Record,
    stage: Stage,
    score, coverage: f64,
    field: Field,
    match_count: int,
    spans: []Span,
}
Error :: enum { None, Invalid, Incompatible, Closed, Storage, Allocation }

open_memory :: proc() -> (^Index, Error)
open_file   :: proc(path: string) -> (^Index, Error)
close       :: proc(index: ^Index) -> Error
upsert      :: proc(index: ^Index, row: Record) -> Error
remove      :: proc(index: ^Index, key: Key) -> Error
rebuild     :: proc(index: ^Index, scope: string, kind: Kind, rows: []Record) -> Error
get         :: proc(index: ^Index, key: Key) -> (Record, bool, Error)
query       :: proc(index: ^Index, q: Query) -> ([]Hit, Error)
free_record :: proc(row: ^Record)
free_hits   :: proc(hits: []Hit)
```

`Index` is opaque. Check `.None` before using outputs. Missing keys return
a zero record, false and success. Missing deletes succeed. Zero limit or
whitespace-only text returns an empty success for valid inputs. Negative limits
are invalid. Callers explicitly set a positive limit and the kind. Example
after opening an index and storing page records under a book scope:

```odin
hits, err := search.query(idx, search.Query{
    scope = book_scope, kind = .Page, text = "検索", limit = 20,
})
if err != .None { return err }
defer search.free_hits(hits)
```

| Bukko use | Exact scope | Kind and stable id | Stored data and options |
|---|---|---|---|
| Knowledge | Workspace id | Document, document hash | Title, ordered page text, direct tags, ancestor labels and kind/language in context_text. Set relaxed = true. |
| Page search | Workspace and document | Page, canonical unsigned decimal page index | Set page to the same number and body to page text. |
| Chat search | Workspace and document | Message, immutable message id unique in the book | Page, body and opaque metadata with session and role. Set filter_page for this-page history. |

Bukko supplies collision-free scopes, e.g. a byte-length-prefixed workspace id
followed by the document hash for book scopes. Encode composite session/message
ids similarly if necessary. Identity is exactly (scope, kind, id), compared
bytewise. Page is a filterable attribute, so moving a message replaces its old
location. Page records require id consistent with page. Documents have page 0
and reject page filters. With filter_page false the query page is ignored.
Metadata is preserved verbatim and never searched. Bukko owns tag closure,
refresh, graph traversal, eligibility beyond scope/kind/page, and display.
No cross-workspace cache, vectors, GUI, server or runtime subprocesses.

## Reviewed invariants and ownership

Reviewed against the private page/chat store, domain highlights, knowledge
retrieval, document context and end-to-end search fixtures. These are design
obligations for the next phase, with no claim of passing implementation tests.

1. **Isolation.** Every get and mutation binds the full key or exact rebuild
   partition. Every search stage joins candidates to stored rows and binds
   scope, kind and optional page **before** ranking cutoffs, fallback decisions
   and deduplication. No empty scope wildcard. Page 0 is selectable. BM25
   statistics are index-wide. Use a separate file per workspace when independent
   corpus statistics are required. Stream scoped candidates and hydrate only
   winners where possible. Never materialize all workspace bodies for a query.
2. **Visibility.** One ordinary table owns a unique key, internal integer rowid,
   page, original fields and metadata. Maintain two FTS5 tables keyed by that
   rowid, each with exactly title, body, tags, context_text in that order.
   At commit each stored row has exactly one corresponding row in each index
   with current text, and neither index has orphans. Use ordinary contentful
   FTS tables with explicit deletes and inserts in the same transaction.
   A replacement removes old postings. A rebuild replaces exactly one
   (scope, kind), including clearing it on empty input. Reject duplicate or
   foreign keys. Never drop the database to rebuild.
3. **Atomicity.** Serialize calls per handle. BEGIN IMMEDIATE through COMMIT
   encloses each mutation. Use one read snapshot across all query stages and
   hydration. On any failure discard partial outputs, finalize statements,
   roll back any active transaction including after failed commit and report
   failure. If recovery fails retire the handle until close. Other readers see
   only the complete old or new state. A failed validation leaves state intact.
4. **File safety.** Only open explicit local database paths. Reject blank,
   URI, special memory paths and symlinks. Use a private in-memory connection
   for open_memory. Initialize only a newly and exclusively created file.
   Check existing files read-only for Hako application id, supported version
   and schema before writable use, then recheck under lock. Reject unknown,
   empty, incompatible or corrupt files without truncating, replacing or
   deleting them. Use a dedicated directory with no conflicting sidecars.
5. **Input.** Require nonempty nonblank scope and id, known enum values,
   well-formed UTF-8 and no embedded NUL in any string, including paths,
   queries and metadata. Preserve original bytes. Reject unrepresentable
   lengths, overflow and invalid records before mutation. Empty fields are
   valid. Do not silently truncate terms or treat bad input as a miss.
6. **ABI.** Link only the coordinator archive with
   `foreign import sqlite "../.raven/libhako_sqlite.a"` in search/*.odin.
   Use C calling convention, opaque pointers, C int, i64 rowids and f64
   scores. Bind every value, including MATCH expressions and limits, to
   fixed SQL. Use explicit checked byte lengths and SQLITE_TRANSIENT for
   text, with non-null storage even for empty text. Copy SQLite column
   bytes before stepping, resetting or finalizing. Check open, prepare,
   bind, every step (ROW or DONE as appropriate), finalize and close.
   Finalize once even on early exit. Release partial open handles and
   preserve the first failure. Never suppress a SQLite error as a miss.
7. **Lifetime.** Inputs are borrowed for one call. The handle retains its
   creation allocator and close consumes it. No use after close. Nil or
   retired handles reject operations with Closed. Results are deep copies
   allocated with the calling context allocator and survive later operations
   and close. Free successful get records with free_record and whole query
   outputs with free_hits using the same allocator. Hit records and spans
   belong to the hit array. Empty results require no cleanup. Unwind partial
   allocations on error. No pointers into temporary storage escape.

## Query and merge contract

Trim Unicode whitespace, split on whitespace and keep the first spelling of
each distinct case-insensitive term. Use one-to-one Unicode lowercase for
literal comparisons, retaining the original scalar when lowercase expands.
Keep offsets into the original text. For each FTS5 phrase surround the literal
with double quotes and double each internal double quote. For example,
`a"b OR` becomes `"a""b" AND "OR"`. Backslash is ordinary data. Only the
builder inserts operators. Quoting controls syntax, while tokenization still
determines word equivalence.

1. **Strict.** Run real MATCH on unicode61 with remove_diacritics 0, joining
   quoted terms by AND. A term yielding no tokens cannot be silently dropped
   from an AND. Route tokenless queries to literal fallback. Rank by
   `bm25(words, 3, 1, 2, 1)` ascending. Expose its negation as score and
   coverage 1. Terms may appear in different fields.
2. **Relaxed.** Only when requested, with at least two distinct terms and
   space left, run one weighted word MATCH per usable term. Exclude strict
   winners. Take up to 50 per term in BM25 order. For each key count distinct
   contributing lists and sum 1/(60 + one-based rank) in query order. Sort by
   coverage (count divided by total distinct terms) descending, then this
   reciprocal rank score descending. Tokenless terms contribute no word list.
3. **Substring.** With room left, run if the trimmed query contains non-ASCII
   or the preceding scoped stages found nothing. In strict mode require the
   entire trimmed literal contiguously within one field. In relaxed mode also
   accept individual term substrings, scoring by the fraction of distinct
   terms found across fields. This also holds when the text repeats one term
   (`foo  FOO`): the one distinct term is still searched alone, because the
   whole text differs from it. A whole literal has coverage 1. Sort by coverage
   descending and expose coverage as score. For each needle of at least three
   Unicode scalars use a quoted phrase MATCH on the FTS5 trigram table and
   verify literal containment. For one or two scalars stream only the filtered
   rows and compare folded literals directly. Never use wildcard semantics.
   Count a term once per key across both paths. No cross-field substrings.
4. **Merge.** Break ties within every list by ascending numeric page for
   pages, then binary id for all kinds. Chat ties use immutable id because
   generic records have no timestamp or sequence. Never use rowid. Concatenate
   in stage order, retain the first occurrence of each full key, then take
   limit. Duplicate candidates consume no slots. Scores are stage-local.
   Do not cut off an unfiltered candidate stream at the requested limit.

### Highlights

Choose the first field with literal matches in body, title, tags, context_text
order. Prefer all non-overlapping whole trimmed phrase occurrences. If absent,
find non-overlapping occurrences per term, sort and merge touching or
overlapping term ranges. Count the resulting matches over the **entire chosen
field** before clipping. Window around the first match with 40 Unicode scalars
on each side for pages/messages and 60 for documents, saturating at field
bounds. Emit consecutive nonempty matched and plain runs clipped to the
window. Occurrences that touch (`ab` in `abab`) are counted separately but
form one matched run, so matched and plain runs always alternate and
`match_count` can exceed the number of matched spans. Span offsets are absolute half-open **byte** offsets into the chosen
original field, suitable for `text[span.start:span.end]`. No split UTF-8
scalars. If tokenization matches without a literal, return count zero and an
unmarked leading window of twice the context width from body or first nonempty
field. Empty text has no spans.

## Verification boundaries

- **search/Query.lean** should specify literal quoting and strict conjunction
  independently of the builder. Prove quote round-trip, one phrase per term,
  blank handling and no unescaped operator injection under the quoted-phrase
  grammar. For arbitrary ranked input lists prove the merge equals the bounded
  prefix of first occurrences of eligible keys in enabled stage order. Show
  uniqueness, scope/page soundness, first-stage priority, limit and zero-limit
  behavior and preservation of order. Include rejected inputs producing no
  results. No sorry, admits or added axioms. SQLite tokenization, BM25,
  floating-point order, C memory safety and correspondence to Odin require
  separate tests and review unless mechanically linked.
- **search/index.qnt** should model an independent finite map with at least
  two scopes, colliding ids, kinds, pages 0 and 1 and distinct old/new tokens.
  Define safe from expected visibility by key and filtered token membership.
  Cover insert, replace, move, absent/present remove, rebuild, clear, rejected
  batch and reads. Unaffected partitions and failed operations preserve values.
  Record op = "init" initially and every operation and input in the post-state.
- **search/replay** should use the vendored quint-odin Driver with a fresh
  real memory index per trace. Decode actions separately from expected state.
  Apply only inputs. After init and every action compare status, get payloads
  and actual query key sets for all bounded probes, including stale tokens,
  page filters and duplicates. Copy retained step data before arena release.
  Report first divergence, seed and ITF path. Shrink and replay failures under
  .raven. Bounded replay gives evidence for those traces only.

## Offline acceptance matrix

| Area | Fixture and required observation |
|---|---|
| Link and persistence | Build with the pinned archive, confirm no dynamic system SQLite dependency. Exercise both FTS5 tokenizers, independent memory handles, file close/reopen and identical stored UTF-8 fields and metadata. |
| Files | In a unique owned directory under .raven test unrelated text, empty file, foreign SQLite, unsupported version, symlink and corrupt input. Refuse each and compare bytes. Keep journals beside the test DB, SQLite temp storage in memory and cleanup limited to owned fixtures. |
| Mutation | Replace all fields and move a message. Old word, trigram and short hits vanish. Repeat remove, rebuild in reverse order and clear one partition. Verify get and search across reopen. |
| Failure | Reject mixed-scope and duplicate batches. Force failure after the first write and a busy commit with a second connection. Check old rows and both indexes, reader snapshots, later successful writes, statement cleanup and allocator leaks. |
| Scope | Reuse ids and terms across books, kinds and pages. Add higher-ranked foreign rows with limit 1. Test every stage and get, page zero, no filter, metadata-only miss and out-of-scope exact hits failing to suppress local fallback. |
| Ranking | Equal-length single occurrences in title, tags, body and context exercise 3/2/1/1. Compare with direct weighted BM25. Verify numeric pages 2 before 10, binary id ties after rebuild, strict before partial, coverage then reciprocal rank, no duplicate keys or lost slots. |
| Strictness | Separate apple and pear across rows and across fields. Only the latter satisfies strict AND. Relaxation adds partial rows. Literal AND, OR, NOT, quotes, backslashes, colon, star, parentheses, percent, underscore and punctuation never change grammar or trigger SQL errors. |
| Substrings | Embedded 検索語 uses trigram MATCH, 検 and 検索 take the short path. Check mixed Japanese/Latin, emoji, ASCII case and non-ASCII supplement deduplication. A strict multiword substring must be contiguous. Exercise both zero-hit and nonzero-hit ASCII gates. |
| Spans | Verify exact byte slices after emoji and Japanese, repeated matches outside the window, overlap, touching terms, newline-separated words, case changes of byte width and tag-only hits. Reassemble every window from contiguous valid slices. |
| Validation | Blank query, zero/negative limit, invalid enums, blank identity, malformed UTF-8, NUL in every argument class, empty fields and checked length boundaries. No partial state, dangling strings or silent truncation. |
| Formal checks | Prove the stated Lean properties, check safe and replay seeded traces. A deliberately missing scope predicate or stale posting must be detected by a scoped probe. Record bounds and actual trace coverage separately from proofs. |

Run in the foreground from the Hako root after implementation. The coordinator
owns the full suite. Keep each complete log and final exit status under
.raven using unique paths. An interrupted or incomplete log is inconclusive.

```sh
mise run build:raven build:sqlite
odin test search -vet -out:.raven/search-tests
.raven/raven lean prove search/Query.lean
.raven/raven quint check search/index.qnt
RAVEN_RUNNER=search/replay .raven/raven quint test search/index.qnt safe 100 60 12345
mise run test
```

Design phase only. No executable checks have run against this proposed API.
