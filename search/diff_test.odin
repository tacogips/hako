#+test
package search

// Independent differential, boundary, allocation and integration tests.
//
// The oracle in this file never calls the package's query builder, folding or merge code.
// It models the documented contract with plain slices: ASCII tokens split on non-alphanumerics,
// case-insensitive literal containment per field, and the stage order from design.md.
// Shared helpers (mk, open_ok, put, expect_ids, q_of, fresh_dir) come from search_test.odin.
// Fixtures live only in the private directory of `raven builds run`.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"

// --- deterministic generator ---------------------------------------------------------

@(private = "file")
Rng :: struct {
	s: u64,
}

@(private = "file")
rng_next :: proc(r: ^Rng) -> u64 {
	// xorshift64*
	r.s ~= r.s >> 12
	r.s ~= r.s << 25
	r.s ~= r.s >> 27
	return r.s * 2685821657736338717
}

@(private = "file")
rng_int :: proc(r: ^Rng, n: int) -> int {
	return int((rng_next(r) >> 11) % u64(n))
}

@(private = "file")
VOCAB := [?]string {
	"apple", "applesauce", "pear", "peach", "plum", "fig", "figs", "kiwi", "lime",
	"limes", "melon", "nut", "mango", "grape", "ox", "fox", "a",
}

@(private = "file")
SEPS := [?]string{" ", ", ", "-", ".\n", " / "}

@(private = "file")
SCOPES := [?]string{"s1", "s2"}

// Leaves the word, upper-cases it or capitalizes it, so case folding is exercised.
@(private = "file")
vary_case :: proc(r: ^Rng, w: string) -> string {
	switch rng_int(r, 3) {
	case 1:
		return strings.to_upper(w, context.temp_allocator)
	case 2:
		if len(w) > 0 {
			b := strings.builder_make(context.temp_allocator)
			c := w[0]
			if c >= 'a' && c <= 'z' {
				c -= 32
			}
			strings.write_byte(&b, c)
			strings.write_string(&b, w[1:])
			return strings.to_string(b)
		}
	}
	return w
}

@(private = "file")
gen_field :: proc(r: ^Rng) -> string {
	n := rng_int(r, 4) // 0..3 words, empty fields are valid
	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< n {
		if i > 0 {
			strings.write_string(&b, SEPS[rng_int(r, len(SEPS))])
		}
		strings.write_string(&b, vary_case(r, VOCAB[rng_int(r, len(VOCAB))]))
	}
	return strings.to_string(b)
}

@(private = "file")
gen_corpus :: proc(r: ^Rng, count: int) -> []Record {
	rows := make([dynamic]Record, context.temp_allocator)
	seen := make(map[string]struct{}, context.temp_allocator)
	for _ in 0 ..< count {
		scope := SCOPES[rng_int(r, len(SCOPES))]
		kind := Kind(rng_int(r, 3))
		page := u32(0)
		id := ""
		switch kind {
		case .Document:
			id = fmt.tprintf("d%d", rng_int(r, 6))
		case .Page:
			page = u32(rng_int(r, 4)) * 5 // 0, 5, 10, 15: numeric order differs from text order
			id = fmt.tprintf("%d", page)
		case .Message:
			page = u32(rng_int(r, 3))
			id = fmt.tprintf("m%d", rng_int(r, 8))
		}
		composite := fmt.tprintf("%s|%d|%s", scope, int(kind), id)
		if composite in seen {
			continue
		}
		seen[composite] = {}
		append(
			&rows,
			Record {
				key = Key{scope, kind, id},
				page = page,
				title = gen_field(r),
				body = gen_field(r),
				tags = gen_field(r),
				context_text = gen_field(r),
				metadata = fmt.tprintf("{\"n\":%d}", rng_int(r, 1000)),
			},
		)
	}
	return rows[:]
}

// --- oracle -------------------------------------------------------------------------------

@(private = "file")
is_alnum_ascii :: proc(c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
}

// True when the lowercase token tok appears as a whole alphanumeric run in text.
@(private = "file")
has_token :: proc(text, tok: string) -> bool {
	next :: proc(s: string, cursor: ^int) -> string {
		for cursor^ < len(s) && !is_alnum_ascii(s[cursor^]) {cursor^ += 1}
		start := cursor^
		for cursor^ < len(s) && is_alnum_ascii(s[cursor^]) {cursor^ += 1}
		return s[start:cursor^]
	}
	low := strings.to_lower(text, context.temp_allocator)
	t := 0
	first := next(tok, &t)
	if first == "" {return false}
	i := 0
	for i < len(low) {
		if next(low, &i) != first {continue}
		j, k := i, t
		for {
			word := next(tok, &k)
			if word == "" {return true}
			if next(low, &j) != word {break}
		}
	}
	return false
}

@(private = "file")
row_fields :: proc(row: Record) -> [4]string {
	return {row.title, row.body, row.tags, row.context_text}
}

@(private = "file")
row_has_token :: proc(row: Record, tok: string) -> bool {
	for f in row_fields(row) {
		if has_token(f, tok) {
			return true
		}
	}
	return false
}

@(private = "file")
row_contains :: proc(row: Record, lit: string) -> bool {
	for f in row_fields(row) {
		if strings.contains(strings.to_lower(f, context.temp_allocator), lit) {
			return true
		}
	}
	return false
}

@(private = "file")
Expect :: struct {
	id:       string,
	page:     u32,
	stage:    Stage,
	coverage: f64,
}

// Splits on whitespace and drops case-insensitive duplicates. Returns lowercase terms.
@(private = "file")
oracle_terms :: proc(text: string) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	for w in strings.fields(text, context.temp_allocator) {
		low := strings.to_lower(w, context.temp_allocator)
		if !slice.contains(out[:], low) {
			append(&out, low)
		}
	}
	return out[:]
}

// Rows of the partition selected by the query.
@(private = "file")
oracle_partition :: proc(rows: []Record, q: Query) -> []Record {
	out := make([dynamic]Record, context.temp_allocator)
	for r in rows {
		if r.key.scope != q.scope || r.key.kind != q.kind {
			continue
		}
		if q.filter_page && r.page != q.page {
			continue
		}
		append(&out, r)
	}
	return out[:]
}

// ASCII-only oracle for the three stages. The limit is assumed large enough to never bind.
// Stage gates follow design.md: relaxed needs two distinct terms, and the substring stage
// runs only when nothing was found before it (the query is ASCII).
@(private = "file")
oracle :: proc(rows: []Record, q: Query) -> []Expect {
	res := make([dynamic]Expect, context.temp_allocator)
	terms := oracle_terms(q.text)
	if len(terms) == 0 {
		return res[:]
	}
	part := oracle_partition(rows, q)
	taken := make(map[string]struct{}, context.temp_allocator)

	// Strict: every term is a token somewhere in the row (terms may sit in different fields).
	for r in part {
		all := true
		for term in terms {
			if !row_has_token(r, term) {
				all = false
				break
			}
		}
		if all {
			taken[r.key.id] = {}
			append(&res, Expect{r.key.id, r.page, .Strict, 1})
		}
	}
	if q.relaxed && len(terms) >= 2 {
		extra := make([dynamic]Expect, context.temp_allocator)
		for r in part {
			if r.key.id in taken {
				continue
			}
			n := 0
			for term in terms {
				if row_has_token(r, term) {
					n += 1
				}
			}
			if n > 0 {
				append(&extra, Expect{r.key.id, r.page, .Relaxed, f64(n) / f64(len(terms))})
			}
		}
		for e in extra {
			taken[e.id] = {}
			append(&res, e)
		}
	}
	if len(res) == 0 {
		whole := strings.to_lower(strings.trim_space(q.text), context.temp_allocator)
		for r in part {
			cov := 0.0
			if row_contains(r, whole) {
				cov = 1
			} else if q.relaxed && (len(terms) >= 2 || whole != terms[0]) {
				n := 0
				for term in terms {
					if row_contains(r, term) {
						n += 1
					}
				}
				cov = f64(n) / f64(len(terms))
			}
			if cov > 0 {
				append(&res, Expect{r.key.id, r.page, .Substring, cov})
			}
		}
	}
	return res[:]
}

@(private = "file")
sorted_ids :: proc(ids: []string) -> string {
	cloned := slice.clone(ids, context.temp_allocator)
	slice.sort(cloned)
	return strings.join(cloned, ",", context.temp_allocator)
}

// The documented tie order, written independently of tie_less.
@(private = "file")
tie_before :: proc(kind: Kind, a, b: Record) -> bool {
	if kind == .Page && a.page != b.page {
		return a.page < b.page
	}
	return a.key.id < b.key.id
}

// Compares sets, per-key stage and coverage, stage order and the order of the substring list.
@(private = "file")
compare_with_oracle :: proc(
	t: ^testing.T,
	hits: []Hit,
	want: []Expect,
	q: Query,
	label: string,
	loc := #caller_location,
) {
	got_ids := make([dynamic]string, context.temp_allocator)
	want_ids := make([dynamic]string, context.temp_allocator)
	for h in hits {
		append(&got_ids, h.record.key.id)
	}
	for w in want {
		append(&want_ids, w.id)
	}
	got_set, want_set := sorted_ids(got_ids[:]), sorted_ids(want_ids[:])
	if !testing.expectf(
		t,
		got_set == want_set,
		"%s: query %q relaxed=%v filter=%v page=%d scope=%s kind=%v: got [%s] want [%s]",
		label,
		q.text,
		q.relaxed,
		q.filter_page,
		q.page,
		q.scope,
		q.kind,
		got_set,
		want_set,
		loc = loc,
	) {
		return
	}

	by_id := make(map[string]Expect, context.temp_allocator)
	for w in want {
		by_id[w.id] = w
	}
	prev_stage := Stage.Strict
	dup := make(map[string]struct{}, context.temp_allocator)
	for h, i in hits {
		w := by_id[h.record.key.id]
		testing.expectf(t, h.stage == w.stage, "%s: %q stage %v want %v", label, h.record.key.id, h.stage, w.stage, loc = loc)
		testing.expectf(t, h.coverage == w.coverage, "%s: %q coverage %v want %v", label, h.record.key.id, h.coverage, w.coverage, loc = loc)
		testing.expectf(t, h.stage >= prev_stage, "%s: stages out of order at %d", label, i, loc = loc)
		prev_stage = h.stage
		testing.expectf(t, !(h.record.key.id in dup), "%s: duplicate key %q", label, h.record.key.id, loc = loc)
		dup[h.record.key.id] = {}
		testing.expect(t, h.record.key.scope == q.scope && h.record.key.kind == q.kind, "scope or kind leak", loc = loc)
		if q.filter_page {
			testing.expect_value(t, h.record.page, q.page, loc = loc)
		}
		if i > 0 && hits[i - 1].stage == h.stage && h.stage != .Strict {
			prev := hits[i - 1]
			ordered := prev.coverage > h.coverage
			if prev.coverage == h.coverage {
				// Relaxed ties are decided by reciprocal rank, which this oracle does not model.
				ordered = h.stage == .Relaxed || tie_before(q.kind, prev.record, h.record)
			}
			testing.expectf(t, ordered, "%s: %q before %q breaks coverage or tie order", label, prev.record.key.id, h.record.key.id, loc = loc)
		}
	}
}

@(private = "file")
probe_texts := [?]string {
	"apple", "APPLE", "pear", "fig", "figs", "ox", "a", "fox", "app", "le", "apple pear", "Apple PEAR",
	"pear apple", "apple apple", "apple pear fig", "nut mango", "melon grape", "ox fox", "a ox",
	"kiwi lime", "plum  peach", "zzz", "apple zzz", "apple, pear", "apple-pear", "apple pear plum kiwi",
}

@(test)
test_differential_against_oracle :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for seed in 1 ..= 6 {
		r := Rng{u64(seed) * 0x9E3779B97F4A7C15}
		rows := gen_corpus(&r, 40)
		ix := open_ok(t)
		defer close(ix)
		// Half the rows arrive through upsert, then every partition is rebuilt with all of
		// its rows, so both write paths feed the index.
		half := len(rows) / 2
		for row in rows[:half] {
			put(t, ix, row)
		}
		for s in SCOPES {
			for k in Kind {
				batch := make([dynamic]Record, context.temp_allocator)
				for row in rows {
					if row.key.scope == s && row.key.kind == k {
						append(&batch, row)
					}
				}
				testing.expect_value(t, rebuild(ix, s, k, batch[:]), Error.None)
			}
		}
		label := fmt.tprintf("seed %d", seed)
		for s in SCOPES {
			for k in Kind {
				for text in probe_texts {
					for relaxed in ([2]bool{false, true}) {
						q := Query{scope = s, kind = k, text = text, relaxed = relaxed, limit = 1000}
						hits, err := query(ix, q)
						testing.expect_value(t, err, Error.None)
						compare_with_oracle(t, hits, oracle(rows, q), q, label)
						free_hits(hits)
						if k == .Document {
							continue
						}
						for pg in ([3]u32{0, 5, 1}) {
							qp := q
							qp.filter_page, qp.page = true, pg
							hp, perr := query(ix, qp)
							testing.expect_value(t, perr, Error.None)
							compare_with_oracle(t, hp, oracle(rows, qp), qp, label)
							free_hits(hp)
						}
					}
				}
			}
		}
		// Stored fields must round-trip verbatim for every generated row.
		for row in rows {
			got, found, gerr := get(ix, row.key)
			testing.expect(t, gerr == .None && found, "generated row stored")
			testing.expect(t, got.title == row.title && got.body == row.body && got.tags == row.tags, "fields verbatim")
			testing.expect(t, got.context_text == row.context_text && got.metadata == row.metadata, "context and metadata verbatim")
			testing.expect_value(t, got.page, row.page)
			free_record(&got)
		}
	}
}

// --- direct SQL differential for ranking ----------------------------------------------

// Runs weighted BM25 directly against the stored tables with a hand-written statement.
@(private = "file")
direct_bm25 :: proc(ix: ^Index, match, scope: string, kind: Kind) -> string {
	st, err := stmt_prepare(
		ix.db,
		"SELECT r.id FROM words JOIN records r ON r.rowid = words.rowid " +
		"WHERE words MATCH ?1 AND r.scope = ?2 AND r.kind = ?3 " +
		"ORDER BY bm25(words, 3.0, 1.0, 2.0, 1.0) ASC, r.id ASC",
	)
	if err != .None {
		return "<prepare failed>"
	}
	defer stmt_close(&st)
	if bind_text(st, 1, match) != .None || bind_text(st, 2, scope) != .None || bind_i64(st, 3, i64(kind)) != .None {
		return "<bind failed>"
	}
	b := strings.builder_make(context.temp_allocator)
	n := 0
	for sqlite3_step(st.h) == SQLITE_ROW {
		id, _ := col_view(st, 0)
		if n > 0 {
			strings.write_byte(&b, ',')
		}
		strings.write_string(&b, id)
		n += 1
	}
	return strings.to_string(b)
}

@(test)
test_strict_order_matches_direct_bm25 :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	ix := open_ok(t)
	defer close(ix)
	r := Rng{0xC0FFEE}
	// Varying lengths and term counts give BM25 real variation. Zero padded ids make the
	// binary tie order readable.
	for n in 0 ..< 30 {
		body := gen_field(&r)
		for _ in 0 ..< rng_int(&r, 4) {
			body = fmt.tprintf("%s %s", body, gen_field(&r))
		}
		put(
			t,
			ix,
			Record {
				key = Key{"bm", .Message, fmt.tprintf("m%02d", n)},
				title = gen_field(&r),
				body = body,
				tags = gen_field(&r),
				context_text = gen_field(&r),
			},
		)
	}
	for text in ([]string{"apple", "pear", "fig", "apple pear", "ox", "fox kiwi"}) {
		p, perr := parse_query(text)
		testing.expect_value(t, perr, Error.None)
		expr, eerr := fts_and(p.terms)
		testing.expect_value(t, eerr, Error.None)
		want := direct_bm25(ix, expr, "bm", .Message)
		hits, err := query(ix, Query{scope = "bm", kind = .Message, text = text, limit = 1000})
		testing.expect_value(t, err, Error.None)
		strict := make([dynamic]string, context.temp_allocator)
		for h in hits {
			if h.stage == .Strict {
				append(&strict, h.record.key.id)
			}
		}
		got := strings.join(strict[:], ",", context.temp_allocator)
		testing.expectf(t, got == want, "strict order for %q: got [%s] want [%s]", text, got, want)
		for h, i in hits {
			if h.stage == .Strict && i > 0 && hits[i - 1].stage == .Strict {
				testing.expectf(t, hits[i - 1].score >= h.score, "scores must not increase for %q", text)
			}
		}
		free_hits(hits)
	}
}

// --- boundaries --------------------------------------------------------------------------

@(test)
test_limit_boundaries :: proc(t: ^testing.T) {
	ix := open_ok(t)
	defer close(ix)
	for i in 0 ..< 5 {
		put(t, ix, mk("w", .Message, fmt.tprintf("m%d", i), 0, "common word"))
	}
	for limit in 1 ..= 7 {
		hits, err := query(ix, Query{scope = "w", kind = .Message, text = "common", limit = limit})
		testing.expect_value(t, err, Error.None)
		testing.expect_value(t, len(hits), min(limit, 5))
		free_hits(hits)
	}
	// Non-ASCII queries add a substring supplement, which must still respect the limit.
	put(t, ix, mk("w", .Message, "j1", 0, "検索語 common"))
	hits, err := query(ix, Query{scope = "w", kind = .Message, text = "common 検索", relaxed = true, limit = 2})
	testing.expect_value(t, err, Error.None)
	testing.expect(t, len(hits) <= 2, "limit caps merged output")
	free_hits(hits)
	// A huge limit is accepted and bounded by the data (five rows plus j1).
	hits, err = query(ix, Query{scope = "w", kind = .Message, text = "common", limit = 1 << 40})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, len(hits), 6)
	free_hits(hits)
}

@(test)
test_page_number_boundaries :: proc(t: ^testing.T) {
	ix := open_ok(t)
	defer close(ix)
	for page in ([]u32{0, 1, 9, 10, 4294967295}) {
		testing.expect_value(t, upsert(ix, mk("b", .Page, fmt.tprintf("%d", page), page, "edge text")), Error.None)
	}
	// Non-canonical page ids are refused (the page is 1, so only "1" would be canonical).
	for bad in ([]string{"01", "+1", "-0", " 1", "1 ", "0x1", "4294967296", "１"}) {
		testing.expectf(t, upsert(ix, mk("b", .Page, bad, 1, "edge text")) == .Invalid, "page id %q must be refused", bad)
	}
	hits, err := query(ix, Query{scope = "b", kind = .Page, text = "edge", limit = 10})
	testing.expect_value(t, err, Error.None)
	order := make([dynamic]string, context.temp_allocator)
	for h in hits {
		append(&order, h.record.key.id)
	}
	testing.expect_value(t, strings.join(order[:], ",", context.temp_allocator), "0,1,9,10,4294967295")
	free_hits(hits)
	for page in ([]u32{0, 10, 4294967295}) {
		hits, err = query(ix, Query{scope = "b", kind = .Page, text = "edge", filter_page = true, page = page, limit = 10})
		testing.expect_value(t, err, Error.None)
		testing.expect_value(t, len(hits), 1)
		if len(hits) == 1 {
			testing.expect_value(t, hits[0].record.page, page)
		}
		free_hits(hits)
	}
}

@(test)
test_text_boundaries :: proc(t: ^testing.T) {
	ix := open_ok(t)
	defer close(ix)
	// Empty fields are valid and still retrievable.
	empty := mk("e", .Message, "m", 0, "")
	testing.expect_value(t, upsert(ix, empty), Error.None)
	got, found, err := get(ix, empty.key)
	testing.expect(t, err == .None && found && got.body == "", "empty record stored")
	free_record(&got)

	// Truncated, overlong, surrogate, out of range and stray continuation bytes.
	malformed := []string{"\xc3", "\xc0\x80", "\xed\xa0\x80", "\xf4\x90\x80\x80", "\x80", "ok \xe3\x81", "\xf0\x9f\x98"}
	for bad in malformed {
		testing.expectf(t, upsert(ix, mk("e", .Message, "x", 0, bad)) == .Invalid, "body %q must be rejected", bad)
		testing.expectf(t, upsert(ix, mk("e", .Message, "x", 0, "ok", title = bad)) == .Invalid, "title %q", bad)
		testing.expectf(t, upsert(ix, mk("e", .Message, "x", 0, "ok", tags = bad)) == .Invalid, "tags %q", bad)
		testing.expectf(t, upsert(ix, mk("e", .Message, "x", 0, "ok", ctx = bad)) == .Invalid, "context %q", bad)
		testing.expectf(t, upsert(ix, mk("e", .Message, "x", 0, "ok", meta = bad)) == .Invalid, "metadata %q", bad)
		testing.expectf(t, upsert(ix, mk("e", .Message, bad, 0, "ok")) == .Invalid, "id %q", bad)
		testing.expectf(t, upsert(ix, mk(bad, .Message, "x", 0, "ok")) == .Invalid, "scope %q", bad)
		_, qerr := query(ix, Query{scope = "e", kind = .Message, text = bad, limit = 3})
		testing.expectf(t, qerr == .Invalid, "query %q must be rejected", bad)
		_, _, gerr := get(ix, Key{"e", .Message, bad})
		testing.expectf(t, gerr == .Invalid, "get id %q must be rejected", bad)
		testing.expectf(t, remove(ix, Key{bad, .Message, "x"}) == .Invalid, "remove scope %q", bad)
	}
	// NUL in every argument class, at the start, middle and end.
	for nul in ([]string{"\x00", "\x00a", "a\x00", "a\x00b"}) {
		testing.expect_value(t, upsert(ix, mk("e", .Message, "x", 0, nul)), Error.Invalid)
		testing.expect_value(t, upsert(ix, mk("e", .Message, "x", 0, "ok", title = nul)), Error.Invalid)
		testing.expect_value(t, upsert(ix, mk("e", .Message, "x", 0, "ok", tags = nul)), Error.Invalid)
		testing.expect_value(t, upsert(ix, mk("e", .Message, "x", 0, "ok", ctx = nul)), Error.Invalid)
		testing.expect_value(t, upsert(ix, mk("e", .Message, "x", 0, "ok", meta = nul)), Error.Invalid)
		testing.expect_value(t, upsert(ix, mk("e", .Message, nul, 0, "ok")), Error.Invalid)
		testing.expect_value(t, upsert(ix, mk(nul, .Message, "x", 0, "ok")), Error.Invalid)
		_, qerr := query(ix, Query{scope = nul, kind = .Message, text = "ok", limit = 3})
		testing.expect_value(t, qerr, Error.Invalid)
		_, qerr = query(ix, Query{scope = "e", kind = .Message, text = nul, limit = 3})
		testing.expect_value(t, qerr, Error.Invalid)
		testing.expect_value(t, rebuild(ix, nul, .Message, nil), Error.Invalid)
		testing.expect_value(t, rebuild(ix, "e", .Message, []Record{mk("e", .Message, "r", 0, nul)}), Error.Invalid)
		testing.expect_value(t, remove(ix, Key{"e", .Message, nul}), Error.Invalid)
	}
	// Nothing malformed was stored, and the one good row survived.
	hits, hqerr := query(ix, Query{scope = "e", kind = .Message, text = "ok", limit = 10})
	testing.expect_value(t, hqerr, Error.None)
	testing.expect_value(t, len(hits), 0)
	free_hits(hits)
	again, still, _ := get(ix, empty.key)
	testing.expect(t, still, "valid row survives rejected writes")
	free_record(&again)

	// Invalid enum values (built at run time, since constants cannot name a missing member).
	seven, below, nine := 7, -1, 9
	for bad in ([]Kind{Kind(seven), Kind(below), Kind(nine)}) {
		testing.expect_value(t, upsert(ix, mk("e", bad, "x", 0, "ok")), Error.Invalid)
		_, kerr := query(ix, Query{scope = "e", kind = bad, text = "ok", limit = 3})
		testing.expect_value(t, kerr, Error.Invalid)
		testing.expect_value(t, rebuild(ix, "e", bad, nil), Error.Invalid)
		testing.expect_value(t, remove(ix, Key{"e", bad, "x"}), Error.Invalid)
		_, _, gerr := get(ix, Key{"e", bad, "x"})
		testing.expect_value(t, gerr, Error.Invalid)
	}

	// Whitespace-only identity components of several kinds.
	for blank in ([]string{" ", "\t", "\n", "  　"}) {
		testing.expect_value(t, upsert(ix, mk(blank, .Message, "x", 0, "ok")), Error.Invalid)
		testing.expect_value(t, upsert(ix, mk("e", .Message, blank, 0, "ok")), Error.Invalid)
	}
}

@(test)
test_mixed_scripts_emoji_and_punctuation :: proc(t: ^testing.T) {
	ix := open_ok(t)
	defer close(ix)
	put(t, ix, mk("u", .Message, "m1", 0, "Hello 世界! 😀 test-case foo_bar (x)", "Ünï", "日本語 tag"))
	put(t, ix, mk("u", .Message, "m2", 0, "plain words only"))
	cases := []struct {
		text: string,
		want: string,
	} {
		{"hello", "m1"},
		{"HELLO", "m1"},
		{"世界", "m1"},
		{"界", "m1"}, // one scalar: short literal path
		{"世", "m1"},
		{"😀", "m1"}, // emoji has no tokens: literal path
		{"! 😀", "m1"}, // contiguous literal across a tokenless term
		{"test-case", "m1"},
		{"foo_bar", "m1"},
		{"(x)", "m1"},
		{"日本", "m1"}, // two scalars inside the tags
		{"ünï", "m1"}, // lowercase of the title
		{"hello 日本語", "m1"}, // strict AND across body and tags
		{"\"", ""},
		{"\"\"", ""},
		{"*", ""},
		{"NEAR(a b)", ""},
		{"title:hello", ""}, // column filter syntax is data
	}
	// Only the relaxed query may match the single dash in "test-case".
	expect_ids(t, ix, q_of("u", .Message, "- -"), "")
	expect_ids(t, ix, q_of("u", .Message, "- -", relaxed = true), "m1")
	for c in cases {
		expect_ids(t, ix, q_of("u", .Message, c.text), c.want)
		expect_ids(t, ix, q_of("u", .Message, c.text, relaxed = true), c.want)
	}
}

@(test)
test_long_inputs_do_not_truncate :: proc(t: ^testing.T) {
	ix := open_ok(t)
	defer close(ix)
	// Beyond FTS5's word token limit, the entire literal must still match.
	big_word := strings.repeat("x", 100_000, context.temp_allocator)
	body := fmt.tprintf("lead %s tail", big_word)
	put(t, ix, mk("l", .Message, "m", 0, body))
	got, found, err := get(ix, Key{"l", .Message, "m"})
	testing.expect(t, err == .None && found && got.body == body, "100 KB body stored without truncation")
	free_record(&got)
	expect_ids(t, ix, q_of("l", .Message, "tail"), "m")
	expect_ids(t, ix, q_of("l", .Message, big_word), "m")
	expect_ids(t, ix, q_of("l", .Message, fmt.tprintf("%sy", big_word)), "")
	long_id := strings.repeat("i", 10_000, context.temp_allocator)
	put(t, ix, mk("l", .Message, long_id, 0, "long identity"))
	expect_ids(t, ix, q_of("l", .Message, "identity"), long_id)
	many := make([dynamic]string, context.temp_allocator)
	for i in 0 ..< 200 {
		append(&many, fmt.tprintf("t%d", i))
	}
	expect_ids(t, ix, q_of("l", .Message, strings.join(many[:], " ", context.temp_allocator), relaxed = true), "")
}

// --- identity and mutation across kinds -----------------------------------------------

@(test)
test_identity_is_bytewise_and_kind_scoped :: proc(t: ^testing.T) {
	ix := open_ok(t)
	defer close(ix)
	// Same id in every kind, scopes differing only in case or a trailing space.
	for kind in Kind {
		put(t, ix, mk("Scope", kind, "0", 0, "shared words"))
		put(t, ix, mk("scope", kind, "0", 0, "shared words"))
		put(t, ix, mk("scope ", kind, "0", 0, "shared words"))
	}
	for scope in ([]string{"Scope", "scope", "scope "}) {
		for kind in Kind {
			expect_ids(t, ix, q_of(scope, kind, "shared"), "0")
		}
	}
	expect_ids(t, ix, q_of("SCOPE", .Message, "shared"), "")
	expect_ids(t, ix, q_of(" scope", .Message, "shared"), "")
	// Removing one identity leaves the lookalikes.
	testing.expect_value(t, remove(ix, Key{"scope", .Message, "0"}), Error.None)
	expect_ids(t, ix, q_of("scope", .Message, "shared"), "")
	expect_ids(t, ix, q_of("Scope", .Message, "shared"), "0")
	expect_ids(t, ix, q_of("scope ", .Message, "shared"), "0")
	expect_ids(t, ix, q_of("scope", .Page, "shared"), "0")
}

// Counts rows and postings and checks that no posting is orphaned.
@(private = "file")
expect_posting_counts :: proc(t: ^testing.T, ix: ^Index, want: i64, loc := #caller_location) {
	st, err := stmt_prepare(
		ix.db,
		"SELECT (SELECT count(*) FROM records), (SELECT count(*) FROM words), (SELECT count(*) FROM grams), " +
		"(SELECT count(*) FROM words WHERE rowid NOT IN (SELECT rowid FROM records)), " +
		"(SELECT count(*) FROM grams WHERE rowid NOT IN (SELECT rowid FROM records))",
	)
	if !testing.expect_value(t, err, Error.None, loc) {
		return
	}
	defer stmt_close(&st)
	testing.expect_value(t, int(sqlite3_step(st.h)), SQLITE_ROW, loc)
	for col in 0 ..< 3 {
		testing.expect_value(t, col_i64(st, col), want, loc)
	}
	testing.expect_value(t, col_i64(st, 3), i64(0), loc)
	testing.expect_value(t, col_i64(st, 4), i64(0), loc)
}

@(test)
test_message_move_replaces_old_location :: proc(t: ^testing.T) {
	ix := open_ok(t)
	defer close(ix)
	put(t, ix, mk("c", .Message, "m1", 1, "first words alpha", "oldtitle", "oldtag", "oldctx", "{\"v\":1}"))
	expect_ids(t, ix, Query{scope = "c", kind = .Message, text = "alpha", filter_page = true, page = 1, limit = 5}, "m1")
	// Move to page 2 with every field and the metadata replaced.
	put(t, ix, mk("c", .Message, "m1", 2, "second words beta", "TTL2", "tg2", "cx2", "{\"v\":2}"))
	// Only one row exists, so a stale posting would hydrate the new row. These words occur
	// nowhere in the new text, so any hit proves a stale word, trigram or short-path result.
	for stale in ([]string{"alpha", "first", "oldtitle", "oldtag", "oldctx", "alp", "old", "al", "ol"}) {
		expect_ids(t, ix, q_of("c", .Message, stale), "")
		expect_ids(t, ix, q_of("c", .Message, stale, relaxed = true), "")
	}
	expect_ids(t, ix, Query{scope = "c", kind = .Message, text = "beta", filter_page = true, page = 1, limit = 5}, "")
	expect_ids(t, ix, Query{scope = "c", kind = .Message, text = "beta", filter_page = true, page = 2, limit = 5}, "m1")
	expect_ids(t, ix, q_of("c", .Message, "beta"), "m1")
	hits, err := query(ix, q_of("c", .Message, "beta"))
	testing.expect_value(t, err, Error.None)
	if len(hits) == 1 {
		testing.expect_value(t, hits[0].record.page, u32(2))
		testing.expect_value(t, hits[0].record.metadata, "{\"v\":2}")
		testing.expect_value(t, hits[0].record.title, "TTL2")
	}
	free_hits(hits)
	expect_posting_counts(t, ix, 1)
}

@(test)
test_posting_counts_track_rows_through_mutations :: proc(t: ^testing.T) {
	ix := open_ok(t)
	defer close(ix)
	rows := []Record{mk("k", .Message, "a", 0, "one"), mk("k", .Message, "b", 0, "two"), mk("k", .Message, "c", 0, "three")}
	for row in rows {
		put(t, ix, row)
	}
	expect_posting_counts(t, ix, 3)
	put(t, ix, mk("k", .Message, "a", 1, "uno"))
	expect_posting_counts(t, ix, 3)
	testing.expect_value(t, remove(ix, Key{"k", .Message, "b"}), Error.None)
	expect_posting_counts(t, ix, 2)
	testing.expect_value(t, rebuild(ix, "k", .Message, rows[:2]), Error.None)
	expect_posting_counts(t, ix, 2)
	testing.expect_value(t, rebuild(ix, "k", .Message, nil), Error.None)
	expect_posting_counts(t, ix, 0)
	// Rejected batches change nothing.
	put(t, ix, mk("k", .Message, "z", 0, "zed"))
	testing.expect_value(t, rebuild(ix, "k", .Message, []Record{rows[0], rows[0]}), Error.Invalid)
	testing.expect_value(t, rebuild(ix, "k", .Message, []Record{mk("other", .Message, "q", 0, "x")}), Error.Invalid)
	testing.expect_value(t, rebuild(ix, "k", .Message, []Record{mk("k", .Page, "q", 0, "x")}), Error.Invalid)
	expect_posting_counts(t, ix, 1)
	expect_ids(t, ix, q_of("k", .Message, "zed"), "z")
}

@(test)
test_rebuild_touches_only_its_partition :: proc(t: ^testing.T) {
	ix := open_ok(t)
	defer close(ix)
	for scope in ([]string{"p", "q"}) {
		for kind in Kind {
			put(t, ix, mk(scope, kind, "0", 0, "keep tokens"))
		}
	}
	testing.expect_value(t, rebuild(ix, "p", .Page, []Record{mk("p", .Page, "0", 0, "fresh tokens")}), Error.None)
	expect_ids(t, ix, q_of("p", .Page, "keep"), "")
	expect_ids(t, ix, q_of("p", .Page, "fresh"), "0")
	expect_ids(t, ix, q_of("p", .Message, "keep"), "0")
	expect_ids(t, ix, q_of("p", .Document, "keep"), "0")
	expect_ids(t, ix, q_of("q", .Page, "keep"), "0")
	testing.expect_value(t, rebuild(ix, "q", .Page, nil), Error.None)
	expect_ids(t, ix, q_of("q", .Page, "keep"), "")
	expect_ids(t, ix, q_of("p", .Page, "fresh"), "0")
	expect_ids(t, ix, q_of("q", .Message, "keep"), "0")
	expect_posting_counts(t, ix, 5)
}

// --- allocation -----------------------------------------------------------------------------

@(private = "file")
Leak_Check :: struct {
	track: mem.Tracking_Allocator,
}

@(private = "file")
leak_begin :: proc(c: ^Leak_Check) -> mem.Allocator {
	mem.tracking_allocator_init(&c.track, context.allocator)
	return mem.tracking_allocator(&c.track)
}

// Expects zero live allocations and zero bad frees, then releases the tracker.
@(private = "file")
leak_end :: proc(t: ^testing.T, c: ^Leak_Check, label: string, loc := #caller_location) {
	testing.expectf(t, len(c.track.allocation_map) == 0, "%s: %d allocations leaked", label, len(c.track.allocation_map), loc = loc)
	testing.expectf(t, len(c.track.bad_free_array) == 0, "%s: %d bad frees", label, len(c.track.bad_free_array), loc = loc)
	for _, a in c.track.allocation_map {
		fmt.eprintfln("leak in %s: %d bytes allocated at %v", label, a.size, a.location)
	}
	mem.tracking_allocator_destroy(&c.track)
}

@(test)
test_query_results_do_not_leak :: proc(t: ^testing.T) {
	ix := open_ok(t)
	defer close(ix)
	put(t, ix, mk("a", .Message, "m1", 0, "apple pear 検索語 😀", "title apple", "tag", "ctx", "{\"k\":1}"))
	put(t, ix, mk("a", .Message, "m2", 0, "apple only"))
	put(t, ix, mk("a", .Message, "m3", 0, "pear only"))
	queries := []Query {
		q_of("a", .Message, "apple"),
		q_of("a", .Message, "apple pear", relaxed = true),
		q_of("a", .Message, "検索"),
		q_of("a", .Message, "検"),
		q_of("a", .Message, "😀"),
		q_of("a", .Message, "ppl"),
		q_of("a", .Message, "nomatchanywhere"),
		q_of("a", .Message, "apple nomatch", relaxed = true),
		q_of("a", .Message, "   "),
		q_of("a", .Message, "x", limit = 0),
	}
	c: Leak_Check
	context.allocator = leak_begin(&c)
	for q in queries {
		hits, err := query(ix, q)
		testing.expect_value(t, err, Error.None)
		free_hits(hits)
	}
	// Rejected inputs must not leave results or allocations behind.
	_, bad := query(ix, Query{scope = "a", kind = .Message, text = "x", limit = -1})
	testing.expect_value(t, bad, Error.Invalid)
	_, bad = query(ix, Query{scope = "a", kind = .Message, text = "\xff", limit = 3})
	testing.expect_value(t, bad, Error.Invalid)
	rec, found, gerr := get(ix, Key{"a", .Message, "m1"})
	testing.expect(t, gerr == .None && found, "get succeeds")
	free_record(&rec)
	missing, there, merr := get(ix, Key{"a", .Message, "nope"})
	testing.expect(t, merr == .None && !there, "missing key")
	free_record(&missing)
	// A result must survive the next mutation. It is a deep copy, not a view of the index.
	hits, err := query(ix, q_of("a", .Message, "apple"))
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, remove(ix, Key{"a", .Message, "m2"}), Error.None)
	testing.expect_value(t, len(hits), 2)
	for h in hits {
		text := field_text(h.record, h.field)
		for s in h.spans {
			testing.expect(t, s.start >= 0 && s.start < s.end && s.end <= len(text), "spans point into the copy")
		}
	}
	free_hits(hits)
	leak_end(t, &c, "query and get")
}

@(test)
test_mutations_and_close_do_not_leak :: proc(t: ^testing.T) {
	c: Leak_Check
	context.allocator = leak_begin(&c)
	ix, err := open_memory()
	testing.expect_value(t, err, Error.None)
	if err == .None {
		for i in 0 ..< 20 {
			put(t, ix, mk("a", .Message, fmt.tprintf("m%d", i), 0, "body text", "title", "tags", "ctx", "meta"))
		}
		testing.expect_value(t, upsert(ix, mk("a", .Message, "m1", 0, "\xff")), Error.Invalid)
		dup := []Record{mk("a", .Message, "x", 0, "one"), mk("a", .Message, "x", 0, "dup")}
		testing.expect_value(t, rebuild(ix, "a", .Message, dup), Error.Invalid)
		testing.expect_value(t, rebuild(ix, "a", .Message, []Record{mk("a", .Message, "x", 0, "one")}), Error.None)
		testing.expect_value(t, remove(ix, Key{"a", .Message, "x"}), Error.None)
		// A failed write must unwind without leaking either.
		ix.fault_after = 2
		testing.expect_value(t, upsert(ix, mk("a", .Message, "y", 0, "fails")), Error.Storage)
		ix.fault_after = -1
		testing.expect_value(t, close(ix), Error.None)
	}
	leak_end(t, &c, "open, mutate and close")
}

@(private = "file")
Failing_Allocator :: struct {
	backing: mem.Allocator,
	count:   int,
	fail_at: int,
}

// Fails exactly one allocation (the fail_at-th request) and forwards everything else.
@(private = "file")
failing_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	mem.Allocator_Error,
) {
	f := (^Failing_Allocator)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if f.count == f.fail_at {
			f.count += 1
			return nil, .Out_Of_Memory
		}
		f.count += 1
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
test_allocator_failure_is_reported_not_swallowed :: proc(t: ^testing.T) {
	ix := open_ok(t)
	defer close(ix)
	put(t, ix, mk("f", .Message, "m1", 0, "alpha beta gamma 検索"))
	put(t, ix, mk("f", .Message, "m2", 0, "alpha beta"))
	for fail_at in 0 ..< 400 {
		fa := Failing_Allocator{context.allocator, 0, fail_at}
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, mem.Allocator{procedure = failing_proc, data = &fa})
		{
			context.allocator = mem.tracking_allocator(&track)
			hits, err := query(ix, q_of("f", .Message, "alpha 検索", relaxed = true))
			if err == .None {
				testing.expectf(t, len(hits) == 2, "fail_at %d: success must return both rows, got %d", fail_at, len(hits))
			} else {
				testing.expectf(t, hits == nil, "fail_at %d: failure must return no results", fail_at)
			}
			free_hits(hits)
			rec, found, gerr := get(ix, Key{"f", .Message, "m1"})
			if gerr == .None {
				testing.expect(t, found && rec.body == "alpha beta gamma 検索", "get complete on success")
			} else {
				testing.expect(t, !found && rec == Record{}, "failed get returns a zero record")
			}
			free_record(&rec)
		}
		testing.expectf(t, len(track.allocation_map) == 0, "fail_at %d leaked %d allocations", fail_at, len(track.allocation_map))
		testing.expectf(t, len(track.bad_free_array) == 0, "fail_at %d: bad frees", fail_at)
		mem.tracking_allocator_destroy(&track)
	}
	expect_ids(t, ix, q_of("f", .Message, "alpha"), "m2,m1")
}

// --- integration: a Bukko-shaped session -------------------------------------------

@(private = "file")
book_scope :: proc(workspace, doc_hash: string) -> string {
	return fmt.tprintf("%d:%s|%s", len(workspace), workspace, doc_hash)
}

@(test)
test_bukko_session_over_file_with_reopen :: proc(t: ^testing.T) {
	dir := fresh_dir("session")
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/hako.db", dir)

	ws := "workspace"
	book_a := book_scope(ws, "hash-a")
	book_b := book_scope(ws, "hash-b")
	// A length prefix keeps scopes apart even when the parts contain the separator.
	tricky := book_scope("workspace|hash", "-a")
	testing.expect(t, tricky != book_a, "scopes must differ")

	ix, err := open_file(path)
	testing.expect_value(t, err, Error.None)
	if err != .None {
		return
	}
	// Knowledge, pages and chat in one file, as Bukko would store them.
	put(
		t,
		ix,
		Record {
			key = Key{ws, .Document, "hash-a"},
			title = "検索 入門",
			body = "全文検索の基本 search basics",
			tags = "search 日本語",
			context_text = "guide / ja",
			metadata = "{}",
		},
	)
	put(t, ix, Record{key = Key{ws, .Document, "hash-b"}, title = "Cooking", body = "bread and butter", tags = "food"})
	for i in 0 ..< 12 {
		body := fmt.tprintf("page %d discusses search", i)
		if i == 10 {
			body = "page ten discusses searching and 検索"
		}
		put(t, ix, Record{key = Key{book_a, .Page, fmt.tprintf("%d", i)}, page = u32(i), body = body})
	}
	put(t, ix, Record{key = Key{book_b, .Page, "0"}, page = 0, body = "search in another book"})
	put(t, ix, Record{key = Key{tricky, .Page, "0"}, page = 0, body = "search in a lookalike scope"})
	put(
		t,
		ix,
		Record {
			key = Key{book_a, .Message, "msg-1"},
			page = 3,
			body = "how does search work here",
			metadata = "{\"session\":\"s1\",\"role\":\"user\"}",
		},
	)
	put(
		t,
		ix,
		Record {
			key = Key{book_a, .Message, "msg-2"},
			page = 4,
			body = "search is built on FTS5",
			metadata = "{\"session\":\"s1\",\"role\":\"assistant\"}",
		},
	)
	testing.expect_value(t, close(ix), Error.None)

	ix2, err2 := open_file(path)
	testing.expect_value(t, err2, Error.None)
	if err2 != .None {
		return
	}
	defer close(ix2)

	// Knowledge: relaxed document search in the workspace scope.
	hits, qerr := query(ix2, Query{scope = ws, kind = .Document, text = "search 入門", relaxed = true, limit = 10})
	testing.expect_value(t, qerr, Error.None)
	testing.expect(t, len(hits) == 1 && hits[0].record.key.id == "hash-a", "knowledge finds only the matching document")
	if len(hits) == 1 {
		testing.expect(t, hits[0].match_count > 0 && len(hits[0].spans) > 0, "document hit has counted spans")
		testing.expect_value(t, hits[0].record.metadata, "{}")
	}
	free_hits(hits)

	// Page search stays inside one book and orders pages numerically. Page 10 has no
	// token "search", and an ASCII query that already found rows never runs the substring stage.
	expect_ids(t, ix2, q_of(book_a, .Page, "search"), "0,1,2,3,4,5,6,7,8,9,11")
	expect_ids(t, ix2, q_of(book_a, .Page, "searching"), "10")
	expect_ids(t, ix2, q_of(book_b, .Page, "search"), "0")
	expect_ids(t, ix2, q_of(tricky, .Page, "search"), "0")
	expect_ids(t, ix2, q_of(book_a, .Page, "search", relaxed = true), "0,1,2,3,4,5,6,7,8,9,11")
	// The Japanese-only page is found by token, by trigram and by the short path.
	expect_ids(t, ix2, q_of(book_a, .Page, "検索"), "10")
	expect_ids(t, ix2, q_of(book_a, .Page, "検"), "10")

	// Chat: this-page filter, and metadata that is preserved but never searched.
	expect_ids(t, ix2, Query{scope = book_a, kind = .Message, text = "search", filter_page = true, page = 3, limit = 5}, "msg-1")
	expect_ids(t, ix2, Query{scope = book_a, kind = .Message, text = "search", filter_page = true, page = 5, limit = 5}, "")
	expect_ids(t, ix2, q_of(book_a, .Message, "search"), "msg-1,msg-2")
	expect_ids(t, ix2, q_of(book_a, .Message, "assistant"), "")
	got, found, gerr := get(ix2, Key{book_a, .Message, "msg-2"})
	testing.expect(t, gerr == .None && found && got.metadata == "{\"session\":\"s1\",\"role\":\"assistant\"}", "metadata verbatim")
	free_record(&got)

	// Refresh book A pages: the old pages vanish and every other partition is untouched.
	fresh := []Record{{key = Key{book_a, .Page, "0"}, page = 0, body = "only the fresh page remains"}}
	testing.expect_value(t, rebuild(ix2, book_a, .Page, fresh), Error.None)
	expect_ids(t, ix2, q_of(book_a, .Page, "search"), "")
	expect_ids(t, ix2, q_of(book_a, .Page, "fresh"), "0")
	expect_ids(t, ix2, q_of(book_b, .Page, "search"), "0")
	expect_ids(t, ix2, q_of(book_a, .Message, "search"), "msg-1,msg-2")
}

@(test)
test_two_handles_see_committed_writes_only :: proc(t: ^testing.T) {
	dir := fresh_dir("handles")
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/hako.db", dir)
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
	put(t, a, mk("w", .Message, "m1", 0, "visible after commit"))
	expect_ids(t, b, q_of("w", .Message, "visible"), "m1")
	// An uncommitted delete on A is invisible to B's reads and is undone by the rollback.
	testing.expect_value(t, exec_sql(a.db, "BEGIN IMMEDIATE"), Error.None)
	testing.expect_value(t, exec_sql(a.db, "DELETE FROM records"), Error.None)
	expect_ids(t, b, q_of("w", .Message, "visible"), "m1")
	testing.expect_value(t, exec_sql(a.db, "ROLLBACK"), Error.None)
	expect_ids(t, b, q_of("w", .Message, "visible"), "m1")
	testing.expect_value(t, remove(a, Key{"w", .Message, "m1"}), Error.None)
	expect_ids(t, b, q_of("w", .Message, "visible"), "")
}

@(test)
test_close_leaves_no_sidecars_outside_owned_dir :: proc(t: ^testing.T) {
	dir := fresh_dir("owned")
	defer os.remove_all(dir)
	testing.expect(t, strings.has_prefix(dir, fmt.tprintf("%s/", run_dir())), "fixtures live in the run directory")
	path := fmt.tprintf("%s/hako.db", dir)
	ix, err := open_file(path)
	testing.expect_value(t, err, Error.None)
	if err != .None {
		return
	}
	put(t, ix, mk("w", .Message, "m1", 0, "journal location"))
	testing.expect_value(t, close(ix), Error.None)
	// After a clean close the database exists and no journal or WAL file is left behind.
	data, derr := os.read_entire_file(path, context.temp_allocator)
	testing.expect(t, derr == nil && len(data) > 0, "database file written")
	for suffix in ([]string{"-journal", "-wal", "-shm"}) {
		_, serr := os.read_entire_file(fmt.tprintf("%s%s", path, suffix), context.temp_allocator)
		testing.expectf(t, serr != nil, "sidecar %s must not remain after close", suffix)
	}
}

// --- span reassembly ---------------------------------------------------------------------

@(test)
test_spans_reassemble_valid_windows :: proc(t: ^testing.T) {
	ix := open_ok(t)
	defer close(ix)
	filler := strings.repeat("日本語😀é ", 30, context.temp_allocator)
	// The word needs its own token, so it is always separated from the filler by a space.
	bodies := []string {
		fmt.tprintf("%s needle %s", filler, filler),
		fmt.tprintf("needle needle %s needle", filler),
		fmt.tprintf("NEEDLE %s", filler),
		"İ needle İ",
	}
	for body, n in bodies {
		put(t, ix, mk("s", .Message, fmt.tprintf("m%d", n), 0, body))
	}
	hits, err := query(ix, q_of("s", .Message, "needle"))
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, len(hits), len(bodies))
	for h in hits {
		text := h.record.body
		prev := -1
		joined := strings.builder_make(context.temp_allocator)
		for s, i in h.spans {
			testing.expect(t, s.start < s.end, "span is nonempty")
			testing.expect(t, s.start >= 0 && s.end <= len(text), "span within field")
			if i > 0 {
				testing.expect_value(t, s.start, prev) // contiguous
				testing.expect(t, s.is_match != h.spans[i - 1].is_match, "runs alternate")
			}
			piece := text[s.start:s.end]
			testing.expect(t, utf8.valid_string(piece), "span slice is valid UTF-8")
			if s.is_match {
				testing.expect_value(t, strings.to_lower(piece, context.temp_allocator), "needle")
			}
			strings.write_string(&joined, piece)
			prev = s.end
		}
		if len(h.spans) > 0 {
			first, last := h.spans[0].start, h.spans[len(h.spans) - 1].end
			testing.expect_value(t, strings.to_string(joined), text[first:last])
		}
		testing.expect(t, h.match_count >= 1, "match counted")
	}
	free_hits(hits)
}
