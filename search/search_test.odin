#+test
package search

// Core offline tests. File fixtures live only in the private directory of `raven builds run`.

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"

@(private)
mk :: proc(
	scope: string,
	kind: Kind,
	id: string,
	page: u32,
	body: string,
	title := "",
	tags := "",
	ctx := "",
	meta := "",
) -> Record {
	return Record {
		key = Key{scope, kind, id},
		page = page,
		title = title,
		body = body,
		tags = tags,
		context_text = ctx,
		metadata = meta,
	}
}

@(private)
open_ok :: proc(t: ^testing.T) -> ^Index {
	ix, err := open_memory()
	testing.expect_value(t, err, Error.None)
	return ix
}

@(private)
put :: proc(t: ^testing.T, ix: ^Index, row: Record) {
	testing.expect_value(t, upsert(ix, row), Error.None)
}

@(private)
ids_of :: proc(hits: []Hit) -> string {
	b := strings.builder_make(context.temp_allocator)
	for h, i in hits {
		if i > 0 {
			strings.write_byte(&b, ',')
		}
		strings.write_string(&b, h.record.key.id)
	}
	return strings.to_string(b)
}

// Runs a query and compares the ordered ids. Frees the result.
@(private)
expect_ids :: proc(t: ^testing.T, ix: ^Index, q: Query, want: string, loc := #caller_location) {
	hits, err := query(ix, q)
	defer free_hits(hits)
	testing.expect_value(t, err, Error.None, loc)
	got := ids_of(hits)
	testing.expectf(t, got == want, "query %q: got [%s] want [%s]", q.text, got, want, loc = loc)
}

@(private)
q_of :: proc(scope: string, kind: Kind, text: string, relaxed := false, limit := 20) -> Query {
	return Query{scope = scope, kind = kind, text = text, relaxed = relaxed, limit = limit}
}

// --- expression builder -----------------------------------------------------------

@(test)
test_phrase_quoting :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	quoted, qerr := fts_phrase(`a"b`)
	testing.expect_value(t, qerr, Error.None)
	testing.expect_value(t, quoted, `"a""b"`)
	punct, perr := fts_phrase(`\ : * ( ) % _`)
	testing.expect_value(t, perr, Error.None)
	testing.expect_value(t, punct, `"\ : * ( ) % _"`)
	p, parse_err := parse_query(`  a"b OR  A"B NOT  `)
	testing.expect_value(t, parse_err, Error.None)
	testing.expect_value(t, len(p.terms), 3)
	expr, eerr := fts_and(p.terms)
	testing.expect_value(t, eerr, Error.None)
	testing.expect_value(t, expr, `"a""b" AND "OR" AND "NOT"`)
	blank, blank_err := parse_query(" \t\n ")
	testing.expect_value(t, blank_err, Error.None)
	testing.expect_value(t, len(blank.terms), 0)
	testing.expect(t, !has_tokens("!!"), "punctuation has no tokens")
	testing.expect(t, !has_tokens("😀"), "emoji has no tokens")
	testing.expect(t, has_tokens("検索"), "kanji has tokens")
}

@(private = "file")
has_tokens :: proc(s: string) -> bool {
	folded, err := fold_runes(s)
	return err == .None && term_has_tokens(folded)
}

// --- storage ---------------------------------------------------------------------

@(test)
test_roundtrip_and_remove :: proc(t: ^testing.T) {
	ix := open_ok(t)
	defer close(ix)
	row := mk("w", .Document, "d1", 0, "本文 body", "題名", "tag1 tag2", "ctx", "{\"k\": \"値\"}")
	put(t, ix, row)
	got, found, err := get(ix, row.key)
	defer free_record(&got)
	testing.expect_value(t, err, Error.None)
	testing.expect(t, found, "stored record found")
	testing.expect_value(t, got.title, row.title)
	testing.expect_value(t, got.body, row.body)
	testing.expect_value(t, got.tags, row.tags)
	testing.expect_value(t, got.context_text, row.context_text)
	testing.expect_value(t, got.metadata, row.metadata)

	testing.expect_value(t, remove(ix, row.key), Error.None)
	testing.expect_value(t, remove(ix, row.key), Error.None) // missing delete succeeds
	missing, there, merr := get(ix, row.key)
	testing.expect_value(t, merr, Error.None)
	testing.expect(t, !there, "removed record gone")
	testing.expect_value(t, missing, Record{})
}

@(test)
test_validation :: proc(t: ^testing.T) {
	ix := open_ok(t)
	defer close(ix)
	good := mk("w", .Message, "m1", 3, "hello")
	testing.expect_value(t, upsert(ix, good), Error.None)

	bad_nul := good
	bad_nul.body = "a\x00b"
	testing.expect_value(t, upsert(ix, bad_nul), Error.Invalid)
	bad_meta := good
	bad_meta.metadata = "x\x00"
	testing.expect_value(t, upsert(ix, bad_meta), Error.Invalid)
	bad_utf8 := good
	bad_utf8.title = "\xff\xfe"
	testing.expect_value(t, upsert(ix, bad_utf8), Error.Invalid)
	blank_scope := good
	blank_scope.key.scope = "  "
	testing.expect_value(t, upsert(ix, blank_scope), Error.Invalid)
	blank_id := good
	blank_id.key.id = ""
	testing.expect_value(t, upsert(ix, blank_id), Error.Invalid)
	bad_page := mk("w", .Page, "2", 3, "x")
	testing.expect_value(t, upsert(ix, bad_page), Error.Invalid)
	bad_doc := mk("w", .Document, "d", 1, "x")
	testing.expect_value(t, upsert(ix, bad_doc), Error.Invalid)
	testing.expect_value(t, upsert(ix, mk("w", .Page, "2", 2, "")), Error.None) // empty fields are valid

	// Failed validation leaves state intact.
	stored, found, _ := get(ix, good.key)
	defer free_record(&stored)
	testing.expect(t, found && stored.body == "hello", "original record intact")

	_, qerr := query(ix, Query{scope = "w", kind = .Message, text = "x\x00", limit = 5})
	testing.expect_value(t, qerr, Error.Invalid)
	_, qerr = query(ix, Query{scope = "w", kind = .Message, text = "x", limit = -1})
	testing.expect_value(t, qerr, Error.Invalid)
	_, qerr = query(ix, Query{scope = "w", kind = .Document, text = "x", filter_page = true, limit = 5})
	testing.expect_value(t, qerr, Error.Invalid)
	_, qerr = query(ix, Query{scope = "", kind = .Message, text = "x", limit = 5})
	testing.expect_value(t, qerr, Error.Invalid)
	expect_ids(t, ix, q_of("w", .Message, "   "), "")
	expect_ids(t, ix, q_of("w", .Message, "hello", limit = 0), "")
	expect_ids(t, ix, q_of("w", .Message, "hello"), "m1")
}

@(test)
test_closed_handles :: proc(t: ^testing.T) {
	testing.expect_value(t, close(nil), Error.Closed)
	testing.expect_value(t, upsert(nil, mk("w", .Message, "m", 0, "x")), Error.Closed)
	_, _, gerr := get(nil, Key{"w", .Message, "m"})
	testing.expect_value(t, gerr, Error.Closed)
	_, qerr := query(nil, q_of("w", .Message, "x"))
	testing.expect_value(t, qerr, Error.Closed)

	ix := open_ok(t)
	defer close(ix)
	ix.retired = true
	testing.expect_value(t, upsert(ix, mk("w", .Message, "m", 0, "x")), Error.Closed)
	_, qerr = query(ix, q_of("w", .Message, "x"))
	testing.expect_value(t, qerr, Error.Closed)
}

@(test)
test_memory_indexes_are_independent :: proc(t: ^testing.T) {
	a := open_ok(t)
	defer close(a)
	b := open_ok(t)
	defer close(b)
	put(t, a, mk("w", .Message, "m1", 0, "shared words"))
	expect_ids(t, a, q_of("w", .Message, "shared"), "m1")
	expect_ids(t, b, q_of("w", .Message, "shared"), "")
}

// --- scope and ranking -------------------------------------------------------------

@(test)
test_scope_isolation :: proc(t: ^testing.T) {
	ix := open_ok(t)
	defer close(ix)
	// The foreign row is a much better match and shares ids, kind and text.
	put(t, ix, mk("other", .Page, "1", 1, "apple apple apple apple", "apple", "apple"))
	put(t, ix, mk("mine", .Page, "1", 1, "an apple among many other plain words here today"))
	put(t, ix, mk("mine", .Message, "1", 1, "apple message"))
	expect_ids(t, ix, q_of("mine", .Page, "apple", limit = 1), "1")
	expect_ids(t, ix, q_of("mine", .Message, "apple"), "1")
	expect_ids(t, ix, q_of("none", .Page, "apple"), "")
	// An out-of-scope exact hit must not suppress the local fallback.
	put(t, ix, mk("mine", .Page, "2", 2, "xx 検索結果 yy"))
	put(t, ix, mk("other", .Page, "2", 2, "検索"))
	expect_ids(t, ix, q_of("mine", .Page, "検索"), "2")
	got, found, _ := get(ix, Key{"mine", .Page, "2"})
	defer free_record(&got)
	testing.expect(t, found, "scoped get finds the local row")
}

@(test)
test_page_filter :: proc(t: ^testing.T) {
	ix := open_ok(t)
	defer close(ix)
	put(t, ix, mk("w", .Message, "a", 0, "note"))
	put(t, ix, mk("w", .Message, "b", 1, "note"))
	put(t, ix, mk("w", .Message, "c", 1, "note"))
	q := q_of("w", .Message, "note")
	expect_ids(t, ix, q, "a,b,c")
	q.filter_page = true
	q.page = 0
	expect_ids(t, ix, q, "a")
	q.page = 1
	expect_ids(t, ix, q, "b,c")
	q.page = 9
	expect_ids(t, ix, q, "")
	// Moving a message replaces its old location.
	put(t, ix, mk("w", .Message, "b", 0, "note"))
	q.page = 1
	expect_ids(t, ix, q, "c")
	q.page = 0
	expect_ids(t, ix, q, "a,b")
}

@(test)
test_field_weights_and_tie_order :: proc(t: ^testing.T) {
	ix := open_ok(t)
	defer close(ix)
	// Equal lengths everywhere, one occurrence in a single field.
	put(t, ix, mk("w", .Document, "ctx", 0, "zzz", "zzz", "zzz", "needle"))
	put(t, ix, mk("w", .Document, "body", 0, "needle", "zzz", "zzz", "zzz"))
	put(t, ix, mk("w", .Document, "tags", 0, "zzz", "zzz", "needle", "zzz"))
	put(t, ix, mk("w", .Document, "title", 0, "zzz", "needle", "zzz", "zzz"))
	// Title 3, tags 2, then body and context tie on weight 1 and fall back to the id.
	expect_ids(t, ix, q_of("w", .Document, "needle"), "title,tags,body,ctx")
}

@(test)
test_page_ties_are_numeric :: proc(t: ^testing.T) {
	ix := open_ok(t)
	defer close(ix)
	rows := make([dynamic]Record, context.temp_allocator)
	for p in 0 ..< 12 {
		id := fmt.tprintf("%d", p)
		append(&rows, mk("w", .Page, id, u32(p), "same words"))
	}
	testing.expect_value(t, rebuild(ix, "w", .Page, rows[:]), Error.None)
	expect_ids(t, ix, q_of("w", .Page, "same", limit = 12), "0,1,2,3,4,5,6,7,8,9,10,11")
	// Reverse insertion order does not change the order.
	slice_reverse(rows[:])
	testing.expect_value(t, rebuild(ix, "w", .Page, rows[:]), Error.None)
	expect_ids(t, ix, q_of("w", .Page, "same", limit = 12), "0,1,2,3,4,5,6,7,8,9,10,11")
}

@(private)
slice_reverse :: proc(rows: []Record) {
	i, j := 0, len(rows) - 1
	for i < j {
		rows[i], rows[j] = rows[j], rows[i]
		i += 1
		j -= 1
	}
}

// --- strict, relaxed and literal semantics --------------------------------------------

@(test)
test_strict_and_across_fields_not_rows :: proc(t: ^testing.T) {
	ix := open_ok(t)
	defer close(ix)
	put(t, ix, mk("w", .Document, "split", 0, "apple only"))
	put(t, ix, mk("w", .Document, "split2", 0, "pear only"))
	put(t, ix, mk("w", .Document, "fields", 0, "apple", "pear"))
	expect_ids(t, ix, q_of("w", .Document, "apple pear"), "fields")
	hits, err := query(ix, q_of("w", .Document, "apple pear"))
	defer free_hits(hits)
	testing.expect_value(t, err, Error.None)
	testing.expect(t, len(hits) == 1 && hits[0].stage == .Strict && hits[0].coverage == 1, "strict stage with coverage 1")
	testing.expect(t, len(hits) == 1 && hits[0].score > 0, "score is the negated bm25")
}

@(test)
test_relaxed_adds_partial_rows :: proc(t: ^testing.T) {
	ix := open_ok(t)
	defer close(ix)
	put(t, ix, mk("w", .Document, "d1", 0, "apple pear"))
	put(t, ix, mk("w", .Document, "d2", 0, "apple"))
	put(t, ix, mk("w", .Document, "d3", 0, "pear"))
	put(t, ix, mk("w", .Document, "d4", 0, "plum"))
	expect_ids(t, ix, q_of("w", .Document, "apple pear"), "d1")
	expect_ids(t, ix, q_of("w", .Document, "apple pear", relaxed = true), "d1,d2,d3")
	expect_ids(t, ix, q_of("w", .Document, "apple pear", relaxed = true, limit = 2), "d1,d2")
	hits, err := query(ix, q_of("w", .Document, "apple pear", relaxed = true))
	defer free_hits(hits)
	testing.expect_value(t, err, Error.None)
	if testing.expect_value(t, len(hits), 3) {
		testing.expect_value(t, hits[0].stage, Stage.Strict)
		testing.expect_value(t, hits[1].stage, Stage.Relaxed)
		testing.expect_value(t, hits[1].coverage, 0.5)
	}
	// Strict mode finds nothing when the words sit in different rows only.
	expect_ids(t, ix, q_of("w", .Document, "apple plum"), "")
	expect_ids(t, ix, q_of("w", .Document, "apple plum", relaxed = true), "d2,d4,d1")
}

@(test)
test_operators_are_literal :: proc(t: ^testing.T) {
	ix := open_ok(t)
	defer close(ix)
	put(t, ix, mk("w", .Message, "q", 0, `say "hi" there AND OR NOT a:b (c) * 100% x_y back\slash`))
	put(t, ix, mk("w", .Message, "plain", 0, "hi there"))
	nasty := []string {
		`"`,
		`""`,
		`"hi`,
		`AND`,
		`OR`,
		`NOT`,
		`a:b`,
		`(c)`,
		`*`,
		`100%`,
		`x_y`,
		`back\slash`,
		`NEAR(a b)`,
		`title:hi`,
		`^hi`,
		`hi*`,
		`- + ~ !`,
		`';DROP TABLE records;--`,
	}
	for text in nasty {
		hits, err := query(ix, q_of("w", .Message, text, relaxed = true))
		testing.expectf(t, err == .None, "query %q failed with %v", text, err)
		free_hits(hits)
	}
	expect_ids(t, ix, q_of("w", .Message, `"hi"`), "plain,q")
	expect_ids(t, ix, q_of("w", .Message, `a:b`), "q")
	expect_ids(t, ix, q_of("w", .Message, `NOT`), "q")
	expect_ids(t, ix, q_of("w", .Message, `AND OR`), "q")
	expect_ids(t, ix, q_of("w", .Message, `100% x_y`), "q")
}

@(test)
test_case_and_scripts :: proc(t: ^testing.T) {
	ix := open_ok(t)
	defer close(ix)
	put(t, ix, mk("w", .Document, "d", 0, "Hello 世界 😀 World", "", "", "", ""))
	expect_ids(t, ix, q_of("w", .Document, "hello"), "d")
	expect_ids(t, ix, q_of("w", .Document, "HELLO WORLD"), "d")
	expect_ids(t, ix, q_of("w", .Document, "世界"), "d")
	expect_ids(t, ix, q_of("w", .Document, "😀"), "d")
	expect_ids(t, ix, q_of("w", .Document, "世界 😀"), "d")
	expect_ids(t, ix, q_of("w", .Document, "😀 世界"), "") // not contiguous in that order
	expect_ids(t, ix, q_of("w", .Document, "!!!"), "")
	expect_ids(t, ix, q_of("w", .Document, "o 世"), "d") // contiguous across the space
}

@(test)
test_japanese_substring :: proc(t: ^testing.T) {
	ix := open_ok(t)
	defer close(ix)
	put(t, ix, mk("w", .Document, "doc1", 0, "本棚で日本語検索を試す"))
	put(t, ix, mk("w", .Document, "doc2", 0, "検索結果一覧"))
	put(t, ix, mk("w", .Document, "doc3", 0, "入力と編集"))
	expect_ids(t, ix, q_of("w", .Document, "日本語検索"), "doc1") // trigram path
	expect_ids(t, ix, q_of("w", .Document, "検索"), "doc1,doc2") // two scalars: short path
	expect_ids(t, ix, q_of("w", .Document, "検"), "doc1,doc2") // one scalar: short path
	expect_ids(t, ix, q_of("w", .Document, "語検"), "doc1")
	expect_ids(t, ix, q_of("w", .Document, "編集 入力"), "") // strict multiword must be contiguous
	expect_ids(t, ix, q_of("w", .Document, "編集 入力", relaxed = true), "doc3")
	hits, err := query(ix, q_of("w", .Document, "検索"))
	defer free_hits(hits)
	testing.expect_value(t, err, Error.None)
	for h in hits {
		testing.expect_value(t, h.stage, Stage.Substring)
		testing.expect_value(t, h.coverage, 1.0)
	}
}

@(test)
test_substring_ascii_gates_and_dedup :: proc(t: ^testing.T) {
	ix := open_ok(t)
	defer close(ix)
	put(t, ix, mk("w", .Document, "a", 0, "internationalization"))
	put(t, ix, mk("w", .Document, "b", 0, "nation state"))
	// Zero strict hits for an ASCII query opens the substring gate.
	expect_ids(t, ix, q_of("w", .Document, "tional"), "a")
	// A strict hit keeps an ASCII query out of the substring stage.
	expect_ids(t, ix, q_of("w", .Document, "nation"), "b")
	// Non-ASCII queries always supplement strict hits, without duplicate keys.
	put(t, ix, mk("w", .Document, "c", 0, "café au lait"))
	put(t, ix, mk("w", .Document, "d", 0, "a cafébar"))
	expect_ids(t, ix, q_of("w", .Document, "café"), "c,d")
	expect_ids(t, ix, q_of("w", .Document, "ca", limit = 1), "c")
}

// --- mutation visibility -----------------------------------------------------------------

@(test)
test_replace_and_rebuild_visibility :: proc(t: ^testing.T) {
	ix := open_ok(t)
	defer close(ix)
	put(t, ix, mk("w", .Page, "1", 1, "oldword unique", "oldtitle", "oldtag", "oldctx"))
	expect_ids(t, ix, q_of("w", .Page, "oldword"), "1")
	expect_ids(t, ix, q_of("w", .Page, "ldwor"), "1") // trigram
	expect_ids(t, ix, q_of("w", .Page, "ol"), "1") // short path
	put(t, ix, mk("w", .Page, "1", 1, "newword", "newtitle", "newtag", "newctx"))
	for stale in ([]string{"oldword", "oldtitle", "oldtag", "oldctx", "ldwor", "ol"}) {
		expect_ids(t, ix, q_of("w", .Page, stale), "")
	}
	expect_ids(t, ix, q_of("w", .Page, "newtag"), "1")

	put(t, ix, mk("v", .Page, "1", 1, "newword other scope"))
	rows := []Record{mk("w", .Page, "2", 2, "rebuilt two"), mk("w", .Page, "3", 3, "rebuilt three")}
	testing.expect_value(t, rebuild(ix, "w", .Page, rows), Error.None)
	expect_ids(t, ix, q_of("w", .Page, "newword"), "")
	expect_ids(t, ix, q_of("w", .Page, "rebuilt"), "2,3")
	expect_ids(t, ix, q_of("v", .Page, "newword"), "1") // other partition untouched
	testing.expect_value(t, rebuild(ix, "w", .Page, nil), Error.None)
	expect_ids(t, ix, q_of("w", .Page, "rebuilt"), "")
	expect_ids(t, ix, q_of("v", .Page, "newword"), "1")
	_, found, _ := get(ix, Key{"w", .Page, "2"})
	testing.expect(t, !found, "cleared partition has no rows")
}

@(test)
test_rebuild_rejects_bad_batches :: proc(t: ^testing.T) {
	ix := open_ok(t)
	defer close(ix)
	put(t, ix, mk("w", .Message, "keep", 0, "survivor"))
	dup := []Record{mk("w", .Message, "x", 0, "a"), mk("w", .Message, "x", 0, "b")}
	testing.expect_value(t, rebuild(ix, "w", .Message, dup), Error.Invalid)
	mixed := []Record{mk("w", .Message, "x", 0, "a"), mk("z", .Message, "y", 0, "b")}
	testing.expect_value(t, rebuild(ix, "w", .Message, mixed), Error.Invalid)
	kinds := []Record{mk("w", .Page, "1", 1, "a")}
	testing.expect_value(t, rebuild(ix, "w", .Message, kinds), Error.Invalid)
	expect_ids(t, ix, q_of("w", .Message, "survivor"), "keep")
}

@(test)
test_failed_write_rolls_back :: proc(t: ^testing.T) {
	ix := open_ok(t)
	defer close(ix)
	put(t, ix, mk("w", .Message, "m", 0, "before", "", "", "", "meta-before"))
	for fault in 0 ..< 5 {
		ix.fault_after = fault
		err := upsert(ix, mk("w", .Message, "m", 4, "after", "", "", "", "meta-after"))
		if err == .None {
			// The statement budget covered the whole write, so it committed.
			put(t, ix, mk("w", .Message, "m", 0, "before", "", "", "", "meta-before"))
			continue
		}
		testing.expect_value(t, err, Error.Storage)
		ix.fault_after = -1
		got, found, _ := get(ix, Key{"w", .Message, "m"})
		testing.expect(t, found && got.body == "before" && got.page == 0 && got.metadata == "meta-before", "old row intact")
		free_record(&got)
		expect_ids(t, ix, q_of("w", .Message, "before"), "m")
		expect_ids(t, ix, q_of("w", .Message, "after"), "")
		expect_ids(t, ix, q_of("w", .Message, "bef"), "m")
		expect_ids(t, ix, q_of("w", .Message, "aft"), "")
	}
	ix.fault_after = -1
	// A failed insert of a new key leaves it absent, and later writes succeed.
	ix.fault_after = 2
	testing.expect_value(t, upsert(ix, mk("w", .Message, "new", 0, "fresh")), Error.Storage)
	ix.fault_after = -1
	expect_ids(t, ix, q_of("w", .Message, "fresh"), "")
	put(t, ix, mk("w", .Message, "new", 0, "fresh"))
	expect_ids(t, ix, q_of("w", .Message, "fresh"), "new")
	// A failed rebuild keeps the old partition.
	ix.fault_after = 4
	rows := []Record{mk("w", .Message, "a", 0, "r1"), mk("w", .Message, "b", 0, "r2")}
	testing.expect_value(t, rebuild(ix, "w", .Message, rows), Error.Storage)
	ix.fault_after = -1
	expect_ids(t, ix, q_of("w", .Message, "fresh"), "new")
	expect_ids(t, ix, q_of("w", .Message, "r1"), "")
}

// --- highlights --------------------------------------------------------------------------

@(private)
expect_window :: proc(t: ^testing.T, h: Hit, loc := #caller_location) {
	text := field_text(h.record, h.field)
	prev := -1
	for s, i in h.spans {
		ok := s.start >= 0 && s.start < s.end && s.end <= len(text)
		testing.expectf(t, ok, "span %d [%d,%d) out of bounds (len %d)", i, s.start, s.end, len(text), loc = loc)
		if !ok {
			return
		}
		testing.expectf(t, utf8.valid_string(text[s.start:s.end]), "span %d splits a scalar", i, loc = loc)
		if prev >= 0 {
			testing.expectf(t, s.start == prev, "span %d is not contiguous", i, loc = loc)
		}
		prev = s.end
	}
}

@(test)
test_spans_are_valid_byte_ranges :: proc(t: ^testing.T) {
	ix := open_ok(t)
	defer close(ix)
	put(t, ix, mk("w", .Message, "m", 0, "あい😀うえ😀お"))
	hits, err := query(ix, q_of("w", .Message, "😀"))
	defer free_hits(hits)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, len(hits), 1)
	if len(hits) != 1 {
		return
	}
	h := hits[0]
	testing.expect_value(t, h.match_count, 2)
	testing.expect_value(t, h.field, Field.Body)
	expect_window(t, h)
	text := h.record.body
	marked := 0
	for s in h.spans {
		if s.is_match {
			marked += 1
			testing.expect_value(t, text[s.start:s.end], "😀")
		}
	}
	testing.expect_value(t, marked, 2)
	testing.expect_value(t, h.spans[0].start, 0)
	testing.expect_value(t, h.spans[len(h.spans) - 1].end, len(text))
}

@(test)
test_span_window_and_count :: proc(t: ^testing.T) {
	ix := open_ok(t)
	defer close(ix)
	filler := strings.repeat("x", 200, context.temp_allocator)
	body := strings.concatenate({"match ", filler, " match ", filler, " match"}, context.temp_allocator)
	put(t, ix, mk("w", .Message, "m", 0, body))
	hits, err := query(ix, q_of("w", .Message, "match"))
	defer free_hits(hits)
	testing.expect_value(t, err, Error.None)
	if !testing.expect_value(t, len(hits), 1) {
		return
	}
	h := hits[0]
	testing.expect_value(t, h.match_count, 3) // counted over the whole field, not the window
	expect_window(t, h)
	marked := 0
	for s in h.spans {
		if s.is_match {
			marked += 1
		}
	}
	testing.expect_value(t, marked, 1) // only the first match falls inside the 40 scalar window
	testing.expect_value(t, h.spans[len(h.spans) - 1].end, 5 + 40)
}

@(test)
test_spans_overlap_touching_and_fields :: proc(t: ^testing.T) {
	ix := open_ok(t)
	defer close(ix)
	put(t, ix, mk("w", .Document, "n", 0, "ab\nabc", "", "", ""))
	put(t, ix, mk("w", .Document, "tag", 0, "nothing here", "", "alpha beta", ""))
	put(t, ix, mk("w", .Document, "wide", 0, "İstanbul trip"))

	// Overlaps inside abc merge. The newline between ab and abc separates two ranges.
	hits, err := query(ix, q_of("w", .Document, "ab abc", relaxed = true))
	testing.expect_value(t, err, Error.None)
	if testing.expect_value(t, len(hits), 1) {
		testing.expect_value(t, hits[0].match_count, 2)
		expect_window(t, hits[0])
	}
	free_hits(hits)

	// A tag-only hit highlights the tags field.
	hits, err = query(ix, q_of("w", .Document, "beta"))
	testing.expect_value(t, err, Error.None)
	if testing.expect_value(t, len(hits), 1) {
		testing.expect_value(t, hits[0].field, Field.Tags)
		testing.expect_value(t, hits[0].match_count, 1)
		expect_window(t, hits[0])
	}
	free_hits(hits)

	// A scalar whose lowercase has a different byte width keeps original offsets.
	hits, err = query(ix, q_of("w", .Document, "İstanbul"))
	testing.expect_value(t, err, Error.None)
	if testing.expect_value(t, len(hits), 1) {
		expect_window(t, hits[0])
		matched := false
		for s in hits[0].spans {
			if s.is_match {
				testing.expect_value(t, hits[0].record.body[s.start:s.end], "İstanbul")
				matched = true
			}
		}
		testing.expect(t, matched, "wide scalar match is marked")
	}
	free_hits(hits)
}

// --- files -------------------------------------------------------------------------------

// The private directory of `raven builds run`. Fixtures never fall back to another place.
@(private)
run_dir :: proc() -> string {
	dir := os.get_env("RAVEN_RUN_DIR", context.temp_allocator)
	if dir == "" {
		panic("RAVEN_RUN_DIR is not set. Start the tests with: raven builds run -- odin test search ...")
	}
	return dir
}

@(private)
fresh_dir :: proc(name: string) -> string {
	dir, err := os.make_directory_temp(run_dir(), fmt.tprintf("search-%s-*", name), context.temp_allocator)
	if err != nil {
		panic("cannot create private search fixture")
	}
	return dir
}

@(test)
test_repeated_fixture_names_are_isolated :: proc(t: ^testing.T) {
	first := fresh_dir("parallel")
	defer os.remove_all(first)
	marker := fmt.tprintf("%s/marker", first)
	testing.expect(t, write_all(marker, "owned"))
	second := fresh_dir("parallel")
	defer os.remove_all(second)
	testing.expect(t, first != second)
	testing.expect(t, read_all(marker) == "owned")
}

@(private)
read_all :: proc(path: string) -> string {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil {
		return "<unreadable>"
	}
	return string(data)
}

@(private)
write_all :: proc(path: string, content: string) -> bool {
	return os.write_entire_file(path, transmute([]byte)content) == nil
}

@(test)
test_file_persistence :: proc(t: ^testing.T) {
	dir := fresh_dir("persist")
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/index.db", dir)

	ix, err := open_file(path)
	testing.expect_value(t, err, Error.None)
	if err != .None {
		return
	}
	put(t, ix, mk("w", .Document, "d", 0, "persistent 日本語", "題", "t", "c", "{\"m\":1}"))
	testing.expect_value(t, close(ix), Error.None)

	again, err2 := open_file(path)
	testing.expect_value(t, err2, Error.None)
	if err2 != .None {
		return
	}
	defer close(again)
	expect_ids(t, again, q_of("w", .Document, "persistent"), "d")
	expect_ids(t, again, q_of("w", .Document, "日本語"), "d")
	got, found, _ := get(again, Key{"w", .Document, "d"})
	defer free_record(&got)
	testing.expect(t, found && got.metadata == "{\"m\":1}" && got.title == "題", "fields survive reopen")
}

@(test)
test_files_are_never_clobbered :: proc(t: ^testing.T) {
	dir := fresh_dir("refuse")
	defer os.remove_all(dir)

	text_path := fmt.tprintf("%s/notes.txt", dir)
	empty_path := fmt.tprintf("%s/empty.db", dir)
	junk_path := fmt.tprintf("%s/junk.db", dir)
	testing.expect(t, write_all(text_path, "just some notes\n"), "write text fixture")
	testing.expect(t, write_all(empty_path, ""), "write empty fixture")
	junk := strings.repeat("not a database ", 400, context.temp_allocator)
	testing.expect(t, write_all(junk_path, junk), "write junk fixture")

	for path in ([]string{text_path, empty_path, junk_path}) {
		before := strings.clone(read_all(path), context.temp_allocator)
		ix, err := open_file(path)
		testing.expectf(t, err != .None && ix == nil, "%s must be refused, got %v", path, err)
		if ix != nil {
			close(ix)
		}
		testing.expectf(t, read_all(path) == before, "%s changed on refusal", path)
	}

	// A valid SQLite file that is not a Hako index.
	foreign_path := fmt.tprintf("%s/foreign.db", dir)
	db: rawptr
	cpath := strings.clone_to_cstring(foreign_path, context.temp_allocator)
	rc := sqlite3_open_v2(cpath, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
	testing.expect_value(t, int(rc), SQLITE_OK)
	testing.expect_value(t, exec_sql(db, "CREATE TABLE other(x); INSERT INTO other VALUES(1)"), Error.None)
	testing.expect_value(t, int(sqlite3_close_v2(db)), SQLITE_OK)
	before := strings.clone(read_all(foreign_path), context.temp_allocator)
	ix, err := open_file(foreign_path)
	testing.expect_value(t, err, Error.Incompatible)
	testing.expect(t, ix == nil, "foreign database must not open")
	testing.expect(t, read_all(foreign_path) == before, "foreign database changed on refusal")

	// A Hako file with an unsupported version.
	versioned := fmt.tprintf("%s/version.db", dir)
	good, gerr := open_file(versioned)
	testing.expect_value(t, gerr, Error.None)
	if good != nil {
		testing.expect_value(t, exec_sql(good.db, "PRAGMA user_version = 99"), Error.None)
		close(good)
		before = strings.clone(read_all(versioned), context.temp_allocator)
		bad, berr := open_file(versioned)
		testing.expect_value(t, berr, Error.Incompatible)
		testing.expect(t, bad == nil, "unsupported version must not open")
		testing.expect(t, read_all(versioned) == before, "unsupported file changed on refusal")
	}

	// Paths that are not plain files.
	for bad_path in ([]string{"", "  ", ":memory:", "file:evil.db", "FILE:evil.db", "a\x00b", dir}) {
		ix2, err2 := open_file(bad_path)
		testing.expectf(t, err2 != .None && ix2 == nil, "path %q must be refused", bad_path)
		if ix2 != nil {
			close(ix2)
		}
	}
}

@(test)
test_busy_writer_is_reported_and_recovers :: proc(t: ^testing.T) {
	dir := fresh_dir("busy")
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/index.db", dir)
	a, aerr := open_file(path)
	testing.expect_value(t, aerr, Error.None)
	if aerr != .None {
		return
	}
	defer close(a)
	b, berr := open_file(path)
	testing.expect_value(t, berr, Error.None)
	if berr != .None {
		return
	}
	defer close(b)
	put(t, a, mk("w", .Message, "m", 0, "seed"))

	// A holds the write lock while B tries to write.
	testing.expect_value(t, exec_sql(a.db, "BEGIN IMMEDIATE"), Error.None)
	testing.expect_value(t, upsert(b, mk("w", .Message, "x", 0, "blocked")), Error.Storage)
	testing.expect_value(t, exec_sql(a.db, "ROLLBACK"), Error.None)

	testing.expect_value(t, upsert(b, mk("w", .Message, "x", 0, "recovered")), Error.None)
	expect_ids(t, a, q_of("w", .Message, "recovered"), "x")
	expect_ids(t, a, q_of("w", .Message, "blocked"), "")
}

@(test)
test_strict_unicode_and_tokenless_operands :: proc(t: ^testing.T) {
	cases := []struct { operand: string, stage: Stage }{
		{"𬺰", .Strict}, {"日本語", .Strict}, {"ᦰ", .Substring}, {"!", .Substring},
	}
	for c in cases {
		ix := open_ok(t)
		put(t, ix, mk("w", .Document, "apple", 0, "apple"))
		put(t, ix, mk("w", .Document, "operand", 0, c.operand))
		whole := fmt.tprintf("apple %s", c.operand)
		put(t, ix, mk("w", .Document, "both", 0, whole))
		put(t, ix, mk("w", .Document, "separated", 0, fmt.tprintf("apple extra %s", c.operand)))
		hits, err := query(ix, q_of("w", .Document, whole))
		testing.expect_value(t, err, Error.None)
		if c.stage == .Strict {
			testing.expect_value(t, len(hits), 2)
		} else {
			testing.expect_value(t, len(hits), 1)
		}
		both_count, separated_count := 0, 0
		for h in hits {
			if h.record.key.id == "both" { both_count += 1 }
			if h.record.key.id == "separated" { separated_count += 1 }
			testing.expect(t, h.record.key.id == "both" || (c.stage == .Strict && h.record.key.id == "separated"))
			testing.expect_value(t, h.stage, c.stage)
			testing.expect_value(t, h.coverage, 1.0)
		}
		testing.expect_value(t, both_count, 1)
		if c.stage == .Strict {
			testing.expect_value(t, separated_count, 1)
		}
		free_hits(hits)
		testing.expect_value(t, close(ix), Error.None)
	}
}
