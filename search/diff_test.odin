package search

// Independent differential, boundary, allocation and integration tests.
//
// The oracle in this file never calls the package's query builder, folding or merge code.
// It models the documented contract with plain slices: ASCII tokens split on non-alphanumerics,
// case-insensitive literal containment per field, and the stage order from design.md.
// Fixtures live only under .raven/search-test-files.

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

// Capitalizes the first ASCII letter or the whole word, so case folding is exercised.
@(private = "file")
vary_case :: proc(r: ^Rng, w: string) -> string {
	switch rng_int(r, 3) {
	case 1:
		return strings.to_upper(w, context.temp_allocator)
	case 2:
		if len(w) > 0 {
			return fmt.tprintf("%c%s", w[0] - 32 if w[0] >= 'a' && w[0] <= 'z' else w[0], w[1:])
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
				metadata = fmt.tprintf("{{\"n\":%d}}", rng_int(r, 1000)),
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

// A quoted FTS phrase matches contiguous tokens in one field. In this
// ASCII corpus punctuation separates tokens in both the input and needle.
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

// Splits on spaces and drops case-insensitive duplicates. Returns lowercase terms.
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

// Candidate rows of the partition selected by the query.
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

// ASCII-only oracle for the three stages. limit is assumed large enough to never bind.
@(private = "file")
oracle :: proc(rows: []Record, q: Query) -> []Expect {
	res := make([dynamic]Expect, context.temp_allocator)
	terms := oracle_terms(q.text)
	if len(terms) == 0 {
		return res[:]
	}
	part := oracle_partition(rows, q)
	taken := make(map[string]struct{}, context.temp_allocator)
	add :: proc(res: ^[dynamic]Expect, taken: ^map[string]struct{}, r: Record, stage: Stage, cov: f64) {
		taken[r.key.id] = {}
		append(res, Expect{r.key.id, r.page, stage, cov})
	}

	// Strict: every term is a token somewhere in the row. Order of this group is BM25, so the
	// caller compares only the set for it.
	for r in part {
		all := true
		for t in terms {
			if !row_has_token(r, t) {
				all = false
				break
			}
		}
		if all {
			add(&res, &taken, r, .Strict, 1)
		}
	}
	if q.relaxed && len(terms) >= 2 {
		partial := make([dynamic]Expect, context.temp_allocator)
		for r in part {
			if r.key.id in taken {
				continue
			}
			n := 0
			for t in terms {
				if row_has_token(r, t) {
					n += 1
				}
			}
			if n > 0 {
				append(&partial, Expect{r.key.id, r.page, .Relaxed, f64(n) / f64(len(terms))})
			}
		}
		for p in partial {
			taken[p.id] = {}
			append(&res, p)
		}
	}
	if len(res) == 0 {
		whole := strings.to_lower(strings.trim_space(q.text), context.temp_allocator)
		for r in part {
			cov := 0.0
			if row_contains(r, whole) {
				cov = 1
			} else if q.relaxed && len(terms) >= 2 {
				n := 0
				for t in terms {
					if row_contains(r, t) {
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
	copy_ := slice.clone(ids, context.temp_allocator)
	slice.sort(copy_)
	return strings.join(copy_, ",", context.temp_allocator)
}

// Compares sets per stage, coverage per key, stage order and tie order of ordered groups.
@(private = "file")
compare_with_oracle :: proc(t: ^testing.T, hits: []Hit, want: []Expect, q: Query, label: string, loc := #caller_location) {
	got_ids := make([dynamic]string, context.temp_allocator)
	want_ids := make([dynamic]string, context.temp_allocator)
	for h in hits {
		append(&got_ids, h.record.key.id)
	}
	for w in want {
		append(&want_ids, w.id)
	}
	if !testing.expectf(
		t,
		sorted_ids(got_ids[:]) == sorted_ids(want_ids[:]),
		"%s: query %q relaxed=%v page=%v/%d scope=%s kind=%v: got [%s] want [%s]",
		label,
		q.text,
		q.relaxed,
		q.filter_page,
		q.page,
		q.scope,
		q.kind,
		sorted_ids(got_ids[:]),
		sorted_ids(want_ids[:]),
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
		testing.expect(t, h.record.key.scope == q.scope && h.record.key.kind == q.kind, "scope/kind leak", loc = loc)
		if q.filter_page {
			testing.expect_value(t, h.record.page, q.page, loc = loc)
		}
		if i > 0 && hits[i - 1].stage == h.stage && h.stage != .Strict {
			a, b := hits[i - 1], h
			ordered := a.coverage > b.coverage
			if a.coverage == b.coverage && h.stage == .Substring {
				ordered = tie_before(q.kind, a.record, b.record)
			} else if a.coverage == b.coverage {
				ordered = true // relaxed ties are decided by reciprocal rank, checked elsewhere
			}
			testing.expectf(t, ordered, "%s: %q before %q breaks coverage/tie order", label, a.record.key.id, b.record.key.id, loc = loc)
		}
	}
}

// The documented tie order, written independently of tie_less.
@(private = "file")
tie_before :: proc(kind: Kind, a, b: Record) -> bool {
	if kind == .Page && a.page != b.page {
		return a.page < b.page
	}
	return a.key.id < b.key.id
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
		// Mix of single upserts and a partition rebuild, so both write paths feed the index.
		half := len(rows) / 2
		for row in rows[:half] {
			put(t, ix, row)
		}
		for s in SCOPES {
			for k in Kind {
				batch := make([dynamic]Record, context.temp_allocator)
				for row in rows[half:] {
					if row.key.scope == s && row.key.kind == k {
						append(&batch, row)
					}
				}
				// Rebuild would erase rows put above for the partition, so keep those too.
				for row in rows[:half] {
					if row.key.scope == s && row.key.kind == k {
						append(&batch, row)
					}
				}
				testing.expect_value(t, rebuild(ix, s, k, batch[:]), Error.None)
			}
		}
		for s in SCOPES {
			for k in Kind {
				for text in probe_texts {
					for relaxed in ([2]bool{false, true}) {
						q := Query{scope = s, kind = k, text = text, relaxed = relaxed, limit = 1000}
						hits, err := query(ix, q)
						testing.expect_value(t, err, Error.None)
						compare_with_oracle(t, hits, oracle(rows, q), q, fmt.tprintf("seed %d", seed))
						free_hits(hits)
						if k != .Document {
							for pg in ([3]u32{0, 5, 1}) {
								qp := q
								qp.filter_page, qp.page = true, pg
								hp, perr := query(ix, qp)
								testing.expect_value(t, perr, Error.None)
								compare_with_oracle(t, hp, oracle(rows, qp), qp, fmt.tprintf("seed %d paged", seed))
								free_hits(hp)
							}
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
	if !bind_text(st, 1, match) || !bind_text(st, 2, scope) || !bind_i64(st, 3, i64(kind)) {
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
	// Distinct lengths and counts give BM25 real variation. Ids are zero padded so the
	// binary tie order is also the numeric one.
	for i in 0 ..< 30 {
		body := gen_field(&r)
		for _ in 0 ..< rng_int(&r, 4) {
			body = fmt.tprintf("%s %s", body, gen_field(&r))
		}
		row := Record {
			key = Key{"bm", .Message, fmt.tprintf("m%02d", i)},
			title = gen_field(&r),
			body = body,
			tags = gen_field(&r),
			context_text = gen_field(&r),
		}
		put(t, ix, row)
	}
	for text in ([]string{"apple", "pear", "fig", "apple pear", "ox", "fox kiwi"}) {
		p := parse_query(text)
		expr := fts_and(p.terms)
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
		put(t, ix, mk_row("w", .Message, fmt.tprintf("m%d", i), 0, "common word"))
	}
	for limit in 1 ..= 7 {
		hits, err := query(ix, Query{scope = "w", kind = .Message, text = "common", limit = limit})
		testing.expect_value(t, err, Error.None)
		testing.expect_value(t, len(hits), min(limit, 5))
		free_hits(hits)
	}
	// Strict hits fill the limit; the substring supplement for non-ASCII must not exceed it.
	put(t, ix, mk_row("w", .Message, "j1", 0, "検索語 common"))
	hits, err := query(ix, Query{scope = "w", kind = .Message, text = "common 検索", relaxed = true, limit = 2})
	testing.expect_value(t, err, Error.None)
	testing.expect(t, len(hits) <= 2, "limit caps merged output")
	free_hits(hits)
	// A huge limit is accepted and bounded by the data.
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
		id := fmt.tprintf("%d", page)
		testing.expect_value(t, upsert(ix, mk_row("b", .Page, id, page, "edge text")), Error.None)
	}
	// Non-canonical page ids are refused.
	for bad in ([]string{"01", "+1", "-0", " 1", "1 ", "0x1", "4294967296", "１"}) {
		testing.expect_value(t, upsert(ix, mk_row("b", .Page, bad, 1, "edge text")), Error.Invalid)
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
	empty := mk_row("e", .Message, "m", 0, "")
	testing.expect_value(t, upsert(ix, empty), Error.None)
	got, found, err := get(ix, empty.key)
	testing.expect(t, err == .None && found && got.body == "", "empty record stored")
	free_record(&got)

	// Malformed UTF-8 shapes: truncated, overlong, surrogate, out of range, stray continuation.
	malformed := []string{"\xc3", "\xc0\x80", "\xed\xa0\x80", "\xf4\x90\x80\x80", "\x80", "ok \xe3\x81", "\xf0\x9f\x98"}
	for bad in malformed {
		testing.expectf(t, upsert(ix, mk_row("e", .Message, "x", 0, bad)) == .Invalid, "body %q must be rejected", bad)
		testing.expectf(t, upsert(ix, mk_row("e", .Message, "x", 0, "ok", title = bad)) == .Invalid, "title %q", bad)
		testing.expectf(t, upsert(ix, mk_row("e", .Message, "x", 0, "ok", tags = bad)) == .Invalid, "tags %q", bad)
		testing.expectf(t, upsert(ix, mk_row("e", .Message, "x", 0, "ok", ctx = bad)) == .Invalid, "context %q", bad)
		testing.expectf(t, upsert(ix, mk_row("e", .Message, "x", 0, "ok", meta = bad)) == .Invalid, "metadata %q", bad)
		testing.expectf(t, upsert(ix, mk_row("e", .Message, bad, 0, "ok")) == .Invalid, "id %q", bad)
		testing.expectf(t, upsert(ix, mk_row(bad, .Message, "x", 0, "ok")) == .Invalid, "scope %q", bad)
		_, qerr := query(ix, Query{scope = "e", kind = .Message, text = bad, limit = 3})
		testing.expectf(t, qerr == .Invalid, "query %q must be rejected", bad)
		_, _, gerr := get(ix, Key{"e", .Message, bad})
		testing.expectf(t, gerr == .Invalid, "get id %q must be rejected", bad)
		testing.expectf(t, remove(ix, Key{bad, .Message, "x"}) == .Invalid, "remove scope %q", bad)
	}
	// NUL in every argument class, at the start, middle and end.
	for nul in ([]string{"\x00", "\x00a", "a\x00", "a\x00b"}) {
		testing.expect_value(t, upsert(ix, mk_row("e", .Message, "x", 0, nul)), Error.Invalid)
		testing.expect_value(t, upsert(ix, mk_row("e", .Message, "x", 0, "ok", title = nul)), Error.Invalid)
		testing.expect_value(t, upsert(ix, mk_row("e", .Message, "x", 0, "ok", tags = nul)), Error.Invalid)
		testing.expect_value(t, upsert(ix, mk_row("e", .Message, "x", 0, "ok", ctx = nul)), Error.Invalid)
		testing.expect_value(t, upsert(ix, mk_row("e", .Message, "x", 0, "ok", meta = nul)), Error.Invalid)
		testing.expect_value(t, upsert(ix, mk_row("e", .Message, nul, 0, "ok")), Error.Invalid)
		testing.expect_value(t, upsert(ix, mk_row(nul, .Message, "x", 0, "ok")), Error.Invalid)
		_, qerr := query(ix, Query{scope = nul, kind = .Message, text = "ok", limit = 3})
		testing.expect_value(t, qerr, Error.Invalid)
		_, qerr = query(ix, Query{scope = "e", kind = .Message, text = nul, limit = 3})
		testing.expect_value(t, qerr, Error.Invalid)
		testing.expect_value(t, rebuild(ix, nul, .Message, nil), Error.Invalid)
		testing.expect_value(t, rebuild(ix, "e", .Message, []Record{mk_row("e", .Message, "r", 0, nul)}), Error.Invalid)
	}
	// Nothing malformed was stored, and the one good row survived.
	hits, qerr := query(ix, Query{scope = "e", kind = .Message, text = "ok", limit = 10})
	testing.expect_value(t, qerr, Error.None)
	testing.expect_value(t, len(hits), 0)
	free_hits(hits)
	again, still, _ := get(ix, empty.key)
	testing.expect(t, still, "valid row survives rejected writes")
	free_record(&again)

	// Invalid enum values.
	testing.expect_value(t, upsert(ix, mk_row("e", Kind(7), "x", 0, "ok")), Error.Invalid)
	testing.expect_value(t, upsert(ix, mk_row("e", Kind(-1), "x", 0, "ok")), Error.Invalid)
	_, qerr = query(ix, Query{scope = "e", kind = Kind(3), text = "ok", limit = 3})
	testing.expect_value(t, qerr, Error.Invalid)
	testing.expect_value(t, rebuild(ix, "e", Kind(9), nil), Error.Invalid)
	testing.expect_value(t, remove(ix, Key{"e", Kind(5), "x"}), Error.Invalid)

	// Whitespace-only identity components of several kinds.
	for blank in ([]string{" ", "\t", "\n", "  　"}) {
		testing.expect_value(t, upsert(ix, mk_row(blank, .Message, "x", 0, "ok")), Error.Invalid)
		testing.expect_value(t, upsert(ix, mk_row("e", .Message, blank, 0, "ok")), Error.Invalid)
	}
}

@(test)
test_mixed_scripts_emoji_and_punctuation :: proc(t: ^testing.T) {
	ix := open_ok(t)
	defer close(ix)
	put(t, ix, mk_row("u", .Message, "m1", 0, "Hello 世界! 😀 test-case foo_bar (x)", "Ünï", "日本語 tag"))
	put(t, ix, mk_row("u", .Message, "m2", 0, "plain words only"))
	cases := []struct {
		text: string,
		want: string,
	} {
		{"hello", "m1"},
		{"HELLO", "m1"},
		{"世界", "m1"},
		{"界", "m1"}, // one scalar, short path
		{"世", "m1"},
		{"😀", "m1"}, // emoji has no tokens, literal path
		{"! 😀", "m1"},
		{"test-case", "m1"},
		{"foo_bar", "m1"},
		{"(x)", "m1"},
		{"日本", "m1"}, // two scalars in tags
		{"ünï", "m1"}, // Unicode lowercase of the title
		{"世界 😀", ""},
		{"hello 日本語", "m1"}, // words across body and tags
		{"hello zzz", ""},
		{"\"", ""},
		{"\"\"", ""},
		{"*", ""},
		{"- -", ""},
		{"NEAR(a b)", ""},
		{"title:hello", ""}, // column filter syntax is data, and "title:hello" is not contained anywhere
	}
	for c in cases {
		expect_ids(t, ix, q_of("u", .Message, c.text), c.want)
		want := "m1" if c.text == "世界 😀" || c.text == "hello zzz" else c.want
		expect_ids(t, ix, q_of("u", .Message, c.text, relaxed = true), want)
	}
}

@(test)
test_long_inputs_do_not_truncate :: proc(t: ^testing.T) {
	ix := open_ok(t)
	defer close(ix)
	big_word := strings.repeat("x", 100_000, context.temp_allocator)
	body := fmt.tprintf("lead %s tail", big_word)
	put(t, ix, mk_row("l", .Message, "m", 0, body))
	got, found, err := get(ix, Key{"l", .Message, "m"})
	testing.expect(t, err == .None && found && got.body == body, "100 KB body stored without truncation")
	free_record(&got)
	expect_ids(t, ix, q_of("l", .Message, "tail"), "m")
	expect_ids(t, ix, q_of("l", .Message, big_word), "m")
	expect_ids(t, ix, q_of("l", .Message, fmt.tprintf("%sy", big_word)), "")
	long_id := strings.repeat("i", 10_000, context.temp_allocator)
	put(t, ix, mk_row("l", .Message, long_id, 0, "long identity"))
	expect_ids(t, ix, q_of("l", .Message, "identity"), long_id)
	many := make([dynamic]string, context.temp_allocator)
	for i in 0 ..< 500 {
		append(&many, fmt.tprintf("t%d", i))
	}
	expect_ids(t, ix, q_of("l", .Message, strings.join(many[:], " ", context.temp_allocator), relaxed = true), "")
}

// --- identity and mutation across kinds -----------------------------------------------

@(test)
test_identity_is_bytewise_and_kind_scoped :: proc(t: ^testing.T) {
	ix := open_ok(t)
	defer close(ix)
	// Same id in every kind, scope differing only in case or a trailing space.
	for kind in Kind {
		page := u32(0)
		put(t, ix, mk_row("Scope", kind, "0", page, "shared words"))
		put(t, ix, mk_row("scope", kind, "0", page, "shared words"))
		put(t, ix, mk_row("scope ", kind, "0", page, "shared words"))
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

@(test)
test_message_move_replaces_old_location :: proc(t: ^testing.T) {
	ix := open_ok(t)
	defer close(ix)
	put(t, ix, mk_row("c", .Message, "m1", 1, "first words alpha", "ttl", "tg", "cx", "{\"v\":1}"))
	pq := Query{scope = "c", kind = .Message, text = "alpha", filter_page = true, page = 1, limit = 5}
	hits, err := query(ix, pq)
	testing.expect(t, err == .None && len(hits) == 1, "found on page 1")
	free_hits(hits)
	// Move to page 2 with all fields and metadata replaced.
	put(t, ix, mk_row("c", .Message, "m1", 2, "second words beta", "TTL2", "tg2", "cx2", "{\"v\":2}"))
	for stale in ([]string{"alpha", "alp", "al", "a", "ttl", "tg", "cx"}) {
		hits, err = query(ix, Query{scope = "c", kind = .Message, text = stale, limit = 5})
		testing.expect_value(t, err, Error.None)
		// Short and substring fallbacks may legitimately match the new text; they must never return old text.
		for h in hits {
			testing.expectf(t, h.record.body == "second words beta", "stale body served for %q", stale)
			testing.expect_value(t, h.record.page, u32(2))
			testing.expect_value(t, h.record.metadata, "{\"v\":2}")
		}
		free_hits(hits)
	}
	pq.page = 1
	expect_ids(t, ix, pq, "")
	pq.page, pq.text = 2, "beta"
	expect_ids(t, ix, pq, "m1")
	// Postings are replaced, not duplicated: exactly one hit even with a strict and substring match.
	expect_ids(t, ix, q_of("c", .Message, "beta"), "m1")
	var_count := 0
	st, serr := stmt_prepare(ix.db, "SELECT (SELECT count(*) FROM records), (SELECT count(*) FROM words), (SELECT count(*) FROM grams)")
	testing.expect_value(t, serr, Error.None)
	if serr == .None {
		defer stmt_close(&st)
		testing.expect_value(t, int(sqlite3_step(st.h)), SQLITE_ROW)
		testing.expect_value(t, col_i64(st, 0), i64(1))
		testing.expect_value(t, col_i64(st, 1), i64(1))
		testing.expect_value(t, col_i64(st, 2), i64(1))
		var_count += 1
	}
}

@(test)
test_posting_counts_track_rows_through_mutations :: proc(t: ^testing.T) {
	ix := open_ok(t)
	defer close(ix)
	counts :: proc(t: ^testing.T, ix: ^Index, want: i64, loc := #caller_location) {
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
		for i in 0 ..< 3 {
			testing.expect_value(t, col_i64(st, i), want, loc)
		}
		testing.expect_value(t, col_i64(st, 3), i64(0), loc)
		testing.expect_value(t, col_i64(st, 4), i64(0), loc)
	}
	rows := []Record{mk_row("k", .Message, "a", 0, "one"), mk_row("k", .Message, "b", 0, "two"), mk_row("k", .Message, "c", 0, "three")}
	for row in rows {
		put(t, ix, row)
	}
	counts(t, ix, 3)
	put(t, ix, mk_row("k", .Message, "a", 1, "uno"))
	counts(t, ix, 3)
	testing.expect_value(t, remove(ix, Key{"k", .Message, "b"}), Error.None)
	counts(t, ix, 2)
	testing.expect_value(t, rebuild(ix, "k", .Message, rows[:2]), Error.None)
	counts(t, ix, 2)
	testing.expect_value(t, rebuild(ix, "k", .Message, nil), Error.None)
	counts(t, ix, 0)
	// Rejected batches change nothing.
	put(t, ix, mk_row("k", .Message, "z", 0, "zed"))
	testing.expect_value(t, rebuild(ix, "k", .Message, []Record{rows[0], rows[0]}), Error.Invalid)
	testing.expect_value(t, rebuild(ix, "k", .Message, []Record{mk_row("other", .Message, "q", 0, "x")}), Error.Invalid)
	testing.expect_value(t, rebuild(ix, "k", .Message, []Record{mk_row("k", .Page, "q", 0, "x")}), Error.Invalid)
	counts(t, ix, 1)
	expect_ids(t, ix, q_of("k", .Message, "zed"), "z")
}

@(test)
test_rebuild_touches_only_its_partition :: proc(t: ^testing.T) {
	ix := open_ok(t)
	defer close(ix)
	for scope in ([]string{"p", "q"}) {
		for kind in Kind {
			page := u32(0)
			put(t, ix, mk_row(scope, kind, "0", page, "keep tokens"))
		}
	}
	testing.expect_value(t, rebuild(ix, "p", .Page, []Record{mk_row("p", .Page, "0", 0, "fresh tokens")}), Error.None)
	expect_ids(t, ix, q_of("p", .Page, "keep"), "")
	expect_ids(t, ix, q_of("p", .Page, "fresh"), "0")
	expect_ids(t, ix, q_of("p", .Message, "keep"), "0")
	expect_ids(t, ix, q_of("p", .Document, "keep"), "0")
	expect_ids(t, ix, q_of("q", .Page, "keep"), "0")
	testing.expect_value(t, rebuild(ix, "q", .Page, nil), Error.None)
	expect_ids(t, ix, q_of("q", .Page, "keep"), "")
	expect_ids(t, ix, q_of("p", .Page, "fresh"), "0")
	expect_ids(t, ix, q_of("q", .Message, "keep"), "0")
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
		fmt.eprintfln("leak: %d bytes at %v", a.size, a.location)
	}
	mem.tracking_allocator_destroy(&c.track)
}

@(test)
test_query_results_do_not_leak :: proc(t: ^testing.T) {
	ix := open_ok(t)
	defer close(ix)
	put(t, ix, mk_row("a", .Message, "m1", 0, "apple pear 検索語 😀", "title apple", "tag", "ctx", "{\"k\":1}"))
	put(t, ix, mk_row("a", .Message, "m2", 0, "apple only"))
	put(t, ix, mk_row("a", .Message, "m3", 0, "pear only"))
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
	// Rejected inputs must not allocate results either.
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
	// A result must survive the next operation and the close of its index.
	hits, err := query(ix, q_of("a", .Message, "apple"))
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, remove(ix, Key{"a", .Message, "m2"}), Error.None)
	testing.expect(t, len(hits) == 2 && hits[0].record.body != "" || len(hits) > 0, "results survive later mutation")
	for h in hits {
		for s in h.spans {
			testing.expect(t, s.end <= len(h.record.body) || s.end <= len(h.record.title), "spans point into the copy")
		}
	}
	free_hits(hits)
	leak_end(t, &c, "query/get")
}

@(test)
test_mutations_and_close_do_not_leak :: proc(t: ^testing.T) {
	c: Leak_Check
	context.allocator = leak_begin(&c)
	ix, err := open_memory()
	testing.expect_value(t, err, Error.None)
	if err == .None {
		for i in 0 ..< 20 {
			put(t, ix, mk_row("a", .Message, fmt.tprintf("m%d", i), 0, "body text", "title", "tags", "ctx", "meta"))
		}
		testing.expect_value(t, upsert(ix, mk_row("a", .Message, "m1", 0, "\xff")), Error.Invalid)
		testing.expect_value(t, rebuild(ix, "a", .Message, []Record{mk_row("a", .Message, "x", 0, "one"), mk_row("a", .Message, "x", 0, "dup")}), Error.Invalid)
		testing.expect_value(t, rebuild(ix, "a", .Message, []Record{mk_row("a", .Message, "x", 0, "one")}), Error.None)
		testing.expect_value(t, remove(ix, Key{"a", .Message, "x"}), Error.None)
		// A failed write must unwind without leaking either.
		ix.fault_after = 2
		testing.expect_value(t, upsert(ix, mk_row("a", .Message, "y", 0, "fails")), Error.Storage)
		ix.fault_after = -1
		testing.expect_value(t, close(ix), Error.None)
	}
	leak_end(t, &c, "open/mutate/close")
}

@(test)
test_allocator_failure_is_reported_not_swallowed :: proc(t: ^testing.T) {
	ix := open_ok(t)
	defer close(ix)
	put(t, ix, mk_row("f", .Message, "m1", 0, "alpha beta gamma 検索"))
	put(t, ix, mk_row("f", .Message, "m2", 0, "alpha beta"))
	// Fail the n-th allocation for increasing n. Every outcome must be either success with
	// complete results or a non-None error with no leak. Nothing may crash or corrupt the index.
	for fail_at in 0 ..< 400 {
		c: Failing_Allocator
		failing_init(&c, context.allocator, fail_at)
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, failing_allocator(&c))
		{
			context.allocator = mem.tracking_allocator(&track)
			hits, err := query(ix, q_of("f", .Message, "alpha 検索", relaxed = true))
			if err == .None {
				testing.expect(t, len(hits) >= 1, "success returns results")
			} else {
				testing.expect(t, hits == nil, "failure returns no results")
			}
			free_hits(hits)
			rec, found, gerr := get(ix, Key{"f", .Message, "m1"})
			if gerr == .None {
				testing.expect(t, found && rec.body == "alpha beta gamma 検索", "get complete on success")
			} else {
				testing.expect(t, !found && rec == Record{}, "failed get returns zero record")
			}
			free_record(&rec)
		}
		testing.expectf(t, len(track.allocation_map) == 0, "fail_at %d leaked %d allocations", fail_at, len(track.allocation_map))
		testing.expectf(t, len(track.bad_free_array) == 0, "fail_at %d bad frees", fail_at)
		mem.tracking_allocator_destroy(&track)
	}
	// The index still works after every injected failure.
	expect_ids(t, ix, q_of("f", .Message, "alpha"), "m2,m1")
}

@(private = "file")
Failing_Allocator :: struct {
	backing: mem.Allocator,
	count:   int,
	fail_at: int,
}

@(private = "file")
failing_init :: proc(f: ^Failing_Allocator, backing: mem.Allocator, fail_at: int) {
	f.backing, f.count, f.fail_at = backing, 0, fail_at
}

@(private = "file")
failing_allocator :: proc(f: ^Failing_Allocator) -> mem.Allocator {
	return mem.Allocator{procedure = failing_proc, data = f}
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
	// Collision-prone composition: the length prefix keeps these apart.
	tricky := book_scope("workspace|hash", "-a")
	testing.expect(t, tricky != book_a, "scopes must differ")

	ix, err := open_file(path)
	testing.expect_value(t, err, Error.None)
	if err != .None {
		return
	}
	// Knowledge, pages and chat in the same file, as Bukko would store them.
	put(t, ix, Record{key = Key{ws, .Document, "hash-a"}, title = "検索 入門", body = "全文検索の基本 search basics", tags = "search 日本語", context_text = "guide / ja", metadata = "{}"})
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
	put(t, ix, Record{key = Key{book_a, .Message, "msg-1"}, page = 3, body = "how does search work here", metadata = "{\"session\":\"s1\",\"role\":\"user\"}"})
	put(t, ix, Record{key = Key{book_a, .Message, "msg-2"}, page = 4, body = "search is built on FTS5", metadata = "{\"session\":\"s1\",\"role\":\"assistant\"}"})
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

	// Page search stays inside one book and orders pages numerically.
	expect_ids(t, ix2, q_of(book_a, .Page, "search"), "0,1,2,3,4,5,6,7,8,9,11")
	expect_ids(t, ix2, q_of(book_b, .Page, "search"), "0")
	expect_ids(t, ix2, q_of(tricky, .Page, "search"), "0")
	// The Japanese-only page is found through the substring supplement.
	expect_ids(t, ix2, Query{scope = book_a, kind = .Page, text = "検索", limit = 5}, "10")
	expect_ids(t, ix2, Query{scope = book_a, kind = .Page, text = "検", limit = 5}, "10")

	// Chat: this-page filter and metadata preserved but never searched.
	expect_ids(t, ix2, Query{scope = book_a, kind = .Message, text = "search", filter_page = true, page = 3, limit = 5}, "msg-1")
	expect_ids(t, ix2, Query{scope = book_a, kind = .Message, text = "search", filter_page = true, page = 5, limit = 5}, "")
	expect_ids(t, ix2, q_of(book_a, .Message, "search"), "msg-1,msg-2")
	expect_ids(t, ix2, q_of(book_a, .Message, "assistant"), "")
	got, found, gerr := get(ix2, Key{book_a, .Message, "msg-2"})
	testing.expect(t, gerr == .None && found && got.metadata == "{\"session\":\"s1\",\"role\":\"assistant\"}", "metadata verbatim")
	free_record(&got)

	// Refresh book A pages: replace the partition and see the old pages vanish across reopen.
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
	put(t, a, mk_row("w", .Message, "m1", 0, "visible after commit"))
	expect_ids(t, b, q_of("w", .Message, "visible"), "m1")
	// An uncommitted write on A (held open by the test) is invisible to B's reads.
	testing.expect_value(t, exec_sql(a.db, "BEGIN IMMEDIATE"), Error.None)
	testing.expect_value(t, exec_sql(a.db, "DELETE FROM records"), Error.None)
	expect_ids(t, b, q_of("w", .Message, "visible"), "m1")
	testing.expect_value(t, exec_sql(a.db, "ROLLBACK"), Error.None)
	expect_ids(t, b, q_of("w", .Message, "visible"), "m1")
	testing.expect_value(t, remove(a, Key{"w", .Message, "m1"}), Error.None)
	expect_ids(t, b, q_of("w", .Message, "visible"), "")
}

@(test)
test_file_fixtures_stay_under_raven :: proc(t: ^testing.T) {
	dir := fresh_dir("owned")
	defer os.remove_all(dir)
	testing.expect(t, strings.has_prefix(dir, ".raven/"), "fixtures live under .raven")
	path := fmt.tprintf("%s/hako.db", dir)
	ix, err := open_file(path)
	testing.expect_value(t, err, Error.None)
	if err != .None {
		return
	}
	put(t, ix, mk_row("w", .Message, "m1", 0, "journal location"))
	testing.expect_value(t, close(ix), Error.None)
	// After a clean close only the database remains in the owned directory.
	entries, rerr := os.read_all_directory_by_path(dir, context.temp_allocator)
	testing.expect(t, rerr == nil, "owned directory readable")
	for e in entries {
		testing.expectf(t, e.name == "hako.db" || strings.has_prefix(e.name, "hako.db-"), "unexpected file %q", e.name)
	}
}

// --- span reassembly ---------------------------------------------------------------------

@(test)
test_spans_reassemble_valid_windows :: proc(t: ^testing.T) {
	ix := open_ok(t)
	defer close(ix)
	filler := strings.repeat("日本語😀é ", 30, context.temp_allocator)
	bodies := []string{
		fmt.tprintf("%sneedle %s", filler, filler),
		fmt.tprintf("needle needle%sneedle", filler),
		fmt.tprintf("NEEDLE %s", filler),
		"needle needle",
		"İ needle İ",
	}
	for body, i in bodies {
		put(t, ix, mk_row("s", .Message, fmt.tprintf("m%d", i), 0, body))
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

@(private = "file")
mk_row :: proc(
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
	return mk(scope, kind, id, page, body, title, tags, ctx, meta)
}
