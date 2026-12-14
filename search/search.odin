package search

// Query planner: strict, relaxed and substring stages merged under one read snapshot.

import "core:mem"
import "core:slice"
import "core:sync"

RELAXED_PER_TERM :: 50
SHORT_NEEDLE_RUNES :: 3 // needles shorter than this skip the trigram index
RRF_K :: 60.0

SQL_WORD_RANK ::
	"SELECT r.id, r.page, bm25(words, 3.0, 1.0, 2.0, 1.0) AS s " +
	"FROM words CROSS JOIN records r ON r.rowid = words.rowid " +
	"WHERE words MATCH ?1 AND r.scope = ?2 AND r.kind = ?3 AND (?4 = 0 OR r.page = ?5) " +
	"ORDER BY s ASC, CASE WHEN r.kind = 1 THEN r.page ELSE 0 END ASC, r.id ASC LIMIT ?6"

SQL_GRAM_ROWS ::
	"SELECT r.id, r.page, r.title, r.body, r.tags, r.context_text " +
	"FROM grams CROSS JOIN records r ON r.rowid = grams.rowid " +
	"WHERE grams MATCH ?1 AND r.scope = ?2 AND r.kind = ?3 AND (?4 = 0 OR r.page = ?5)"

SQL_SCAN_ROWS ::
	"SELECT r.id, r.page, r.title, r.body, r.tags, r.context_text " +
	"FROM records r WHERE r.scope = ?1 AND r.kind = ?2 AND (?3 = 0 OR r.page = ?4)"

@(private)
query_valid :: proc(q: Query) -> bool {
	if !valid_ident(q.scope) || !valid_kind(q.kind) || !valid_text(q.text) || q.limit < 0 {
		return false
	}
	return !(q.filter_page && q.kind == .Document)
}

// Runs the query. Results are deep copies owned by the caller (see free_hits).
query :: proc(index: ^Index, q: Query) -> (hits: []Hit, err: Error) {
	if index == nil {
		return nil, .Closed
	}
	sync.mutex_lock(&index.mu)
	defer sync.mutex_unlock(&index.mu)
	if !usable(index) {
		return nil, .Closed
	}
	if !query_valid(q) {
		return nil, .Invalid
	}
	if q.limit == 0 || is_blank(q.text) {
		return nil, .None
	}

	out := context.allocator
	arena: mem.Dynamic_Arena
	// Keep transient planning storage separate from the caller-owned result budget.
	mem.dynamic_arena_init(&arena, index.allocator, index.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	scratch := mem.dynamic_arena_allocator(&arena)

	// One read snapshot spans every stage and the hydration of winners.
	if berr := exec_sql(index.db, "BEGIN"); berr != .None {
		return nil, berr
	}
	parsed: Parsed
	cands: []Cand
	{
		context.allocator = scratch
		parsed = parse_query(q.text)
		cands, err = collect(index, q, parsed)
	}
	if err == .None {
		hits, err = hydrate(index, q, parsed, cands, scratch, out)
	}
	// A read transaction has nothing to commit, so rolling back always ends it.
	if exec_sql(index.db, "ROLLBACK") != .None {
		index.retired = true
		if err == .None {
			err = .Storage
		}
	}
	if err != .None {
		free_hits_in(hits, out)
		return nil, err
	}
	return hits, .None
}

// --- candidate collection -------------------------------------------------------

@(private)
collect :: proc(ix: ^Index, q: Query, p: Parsed) -> (merged: []Cand, err: Error) {
	list := make([dynamic]Cand)
	seen := make(map[string]struct{})

	// Strict AND. A term without tokens would be dropped from the AND, so such
	// queries rely on the literal substring path instead.
	if p.all_usable && len(p.terms) > 0 {
		strict := make([dynamic]Cand)
		expr := fts_and(p.terms)
		err = ranked_rows(ix, expr, q, i64(q.limit), &strict)
		if err != .None {
			return nil, err
		}
		for c in strict {
			item := c
			item.stage = .Strict
			item.coverage = 1
			item.score = -c.score
			admit(&list, &seen, item, q.limit)
		}
	}

	if q.relaxed && len(p.terms) >= 2 && len(list) < q.limit {
		err = relaxed_stage(ix, q, p, &list, &seen)
		if err != .None {
			return nil, err
		}
	}

	if len(list) < q.limit && (p.non_ascii || len(list) == 0) {
		err = substring_stage(ix, q, p, &list, &seen)
		if err != .None {
			return nil, err
		}
	}
	return list[:], .None
}

// First occurrence of a full key wins. Duplicates consume no slot.
@(private)
admit :: proc(list: ^[dynamic]Cand, seen: ^map[string]struct{}, c: Cand, limit: int) {
	if len(list) >= limit {
		return
	}
	if c.id in seen^ {
		return
	}
	seen^[c.id] = {}
	append(list, c)
}

@(private)
bind_scope :: proc(st: Stmt, base: int, q: Query) -> bool {
	filter := i64(0)
	if q.filter_page {
		filter = 1
	}
	ok := bind_text(st, base, q.scope)
	ok = ok && bind_i64(st, base + 1, i64(q.kind))
	ok = ok && bind_i64(st, base + 2, filter)
	ok = ok && bind_i64(st, base + 3, i64(q.page))
	return ok
}

@(private)
order_page_of :: proc(q: Query, page: u32) -> u32 {
	return page if q.kind == .Page else 0
}

// One word MATCH ranked by weighted BM25 within the scoped, page-filtered rows.
// score holds the raw bm25 value (lower is better).
@(private)
ranked_rows :: proc(ix: ^Index, match: string, q: Query, limit: i64, out: ^[dynamic]Cand) -> Error {
	st, err := stmt_prepare(ix.db, SQL_WORD_RANK)
	if err != .None {
		return err
	}
	if !bind_text(st, 1, match) || !bind_scope(st, 2, q) || !bind_i64(st, 6, limit) {
		err = .Storage
	}
	for err == .None {
		rc := sqlite3_step(st.h)
		if rc == SQLITE_DONE {
			break
		}
		if rc != SQLITE_ROW {
			err = rc_error(rc)
			break
		}
		id, ierr := col_text(st, 0, context.allocator)
		if ierr != .None {
			err = ierr
			break
		}
		page := u32(col_i64(st, 1))
		append(out, Cand{id = id, page = page, order_page = order_page_of(q, page), score = col_f64(st, 2)})
	}
	ferr := stmt_close(&st)
	if err == .None {
		err = ferr
	}
	return err
}

@(private)
Fuse :: struct {
	page:  u32,
	count: int,
	rr:    f64,
}

// Per-term word lists fused by distinct list count, then reciprocal rank.
@(private)
relaxed_stage :: proc(
	ix: ^Index,
	q: Query,
	p: Parsed,
	list: ^[dynamic]Cand,
	seen: ^map[string]struct{},
) -> Error {
	fused := make(map[string]Fuse)
	for t in p.terms {
		if !t.usable {
			continue
		}
		raw := make([dynamic]Cand)
		phrase := fts_phrase(t.text)
		// Winners already admitted are skipped, so ask for that many extra rows.
		if err := ranked_rows(ix, phrase, q, i64(RELAXED_PER_TERM + len(list)), &raw); err != .None {
			return err
		}
		rank := 0
		for c in raw {
			if c.id in seen^ {
				continue
			}
			if rank >= RELAXED_PER_TERM {
				break
			}
			rank += 1
			f := fused[c.id]
			f.page = c.page
			f.count += 1
			f.rr += 1.0 / (RRF_K + f64(rank))
			fused[c.id] = f
		}
	}
	ranked := make([dynamic]Cand)
	total := f64(len(p.terms))
	for id, f in fused {
		append(
			&ranked,
			Cand {
				id = id,
				page = f.page,
				order_page = order_page_of(q, f.page),
				stage = .Relaxed,
				score = f.rr,
				coverage = f64(f.count) / total,
			},
		)
	}
	slice.sort_by(ranked[:], relaxed_less)
	for c in ranked {
		admit(list, seen, c, q.limit)
	}
	return .None
}

@(private)
relaxed_less :: proc(a, b: Cand) -> bool {
	if a.coverage != b.coverage {
		return a.coverage > b.coverage
	}
	if a.score != b.score {
		return a.score > b.score
	}
	return tie_less(a, b)
}

// --- substring stage ------------------------------------------------------------

@(private)
Needle :: struct {
	text:   string,
	folded: []rune,
	whole:  bool,
}

@(private)
Acc :: struct {
	key:     string, // owned copy used as the map key
	page:    u32,
	whole:   bool,
	matched: int,
}

@(private)
Folded4 :: struct {
	bufs: [4][dynamic]rune,
}

@(private)
substring_stage :: proc(
	ix: ^Index,
	q: Query,
	p: Parsed,
	list: ^[dynamic]Cand,
	seen: ^map[string]struct{},
) -> Error {
	needles := make([dynamic]Needle)
	append(&needles, Needle{text = p.trimmed, folded = p.whole, whole = true})
	if q.relaxed && len(p.terms) > 1 {
		for t in p.terms {
			append(&needles, Needle{text = t.text, folded = t.folded})
		}
	}
	acc := make(map[string]Acc)
	bufs: Folded4
	short := make([dynamic]Needle)
	for n in needles {
		if len(n.folded) >= SHORT_NEEDLE_RUNES {
			// Candidates come from the trigram index, then literal containment is verified.
			one := [1]Needle{n}
			if err := scan_rows(ix, q, one[:], true, &acc, &bufs); err != .None {
				return err
			}
		} else {
			append(&short, n)
		}
	}
	if len(short) > 0 {
		if err := scan_rows(ix, q, short[:], false, &acc, &bufs); err != .None {
			return err
		}
	}

	ranked := make([dynamic]Cand)
	total := f64(len(p.terms))
	for id, a in acc {
		coverage := 1.0
		if !a.whole {
			coverage = f64(a.matched) / total
		}
		append(
			&ranked,
			Cand {
				id = id,
				page = a.page,
				order_page = order_page_of(q, a.page),
				stage = .Substring,
				score = coverage,
				coverage = coverage,
			},
		)
	}
	slice.sort_by(ranked[:], substring_less)
	for c in ranked {
		admit(list, seen, c, q.limit)
	}
	return .None
}

@(private)
substring_less :: proc(a, b: Cand) -> bool {
	if a.coverage != b.coverage {
		return a.coverage > b.coverage
	}
	return tie_less(a, b)
}

// Streams scoped rows (via the trigram index for a single long needle, otherwise a scan
// of the filtered partition) and records which needles each row contains in one field.
@(private)
scan_rows :: proc(
	ix: ^Index,
	q: Query,
	needles: []Needle,
	via_trigram: bool,
	acc: ^map[string]Acc,
	bufs: ^Folded4,
) -> Error {
	st: Stmt
	err: Error
	if via_trigram {
		st, err = stmt_prepare(ix.db, SQL_GRAM_ROWS)
	} else {
		st, err = stmt_prepare(ix.db, SQL_SCAN_ROWS)
	}
	if err != .None {
		return err
	}
	bound := false
	if via_trigram {
		// Keep MATCH bounded even for long pasted text. Every candidate
		// still has to contain the complete original needle.
		prefix := needles[0].text
		for _, i in prefix {
			if i >= 256 {
				prefix = prefix[:i]
				break
			}
		}
		phrase := fts_phrase(prefix)
		bound = bind_text(st, 1, phrase) && bind_scope(st, 2, q)
	} else {
		bound = bind_scope(st, 1, q)
	}
	if !bound {
		err = .Storage
	}
	for err == .None {
		rc := sqlite3_step(st.h)
		if rc == SQLITE_DONE {
			break
		}
		if rc != SQLITE_ROW {
			err = rc_error(rc)
			break
		}
		err = note_row(st, needles, acc, bufs)
	}
	ferr := stmt_close(&st)
	if err == .None {
		err = ferr
	}
	return err
}

@(private)
note_row :: proc(st: Stmt, needles: []Needle, acc: ^map[string]Acc, bufs: ^Folded4) -> Error {
	id, ierr := col_view(st, 0)
	if ierr != .None {
		return ierr
	}
	for i in 0 ..< 4 {
		view, verr := col_view(st, 2 + i)
		if verr != .None {
			return verr
		}
		fold_into(&bufs.bufs[i], view)
	}
	entry, known := acc^[id]
	touched := false
	for n in needles {
		hit := false
		for i in 0 ..< 4 {
			if index_runes(bufs.bufs[i][:], n.folded) >= 0 {
				hit = true
				break
			}
		}
		if !hit {
			continue
		}
		touched = true
		if n.whole {
			entry.whole = true
		} else {
			entry.matched += 1
		}
	}
	if !touched {
		return .None
	}
	if !known {
		key, kerr := col_text(st, 0, context.allocator)
		if kerr != .None {
			return kerr
		}
		entry.key = key
		entry.page = u32(col_i64(st, 1))
		acc^[key] = entry
		return .None
	}
	acc^[entry.key] = entry
	return .None
}

// --- hydration ------------------------------------------------------------------

@(private)
hydrate :: proc(
	ix: ^Index,
	q: Query,
	p: Parsed,
	cands: []Cand,
	scratch: mem.Allocator,
	out: mem.Allocator,
) -> (
	hits: []Hit,
	err: Error,
) {
	if len(cands) == 0 {
		return nil, .None
	}
	made, merr := make([]Hit, len(cands), out)
	if merr != nil {
		return nil, .Allocation
	}
	filled := 0
	for c in cands {
		key := Key{scope = q.scope, kind = q.kind, id = c.id}
		rec, found, lerr := load_record(ix, key, out)
		if lerr != .None || !found {
			abort_hits(made, filled, out)
			if lerr != .None {
				return nil, lerr
			}
			return nil, .Storage
		}
		field, count, spans, herr := highlight_with(rec, p, scratch, out)
		if herr != .None {
			free_record_in(&rec, out)
			abort_hits(made, filled, out)
			return nil, herr
		}
		made[filled] = Hit {
			record = rec,
			stage = c.stage,
			score = c.score,
			coverage = c.coverage,
			field = field,
			match_count = count,
			spans = spans,
		}
		filled += 1
	}
	return made, .None
}

// Releases the first `filled` hits and the backing array of a partly built result.
@(private)
abort_hits :: proc(made: []Hit, filled: int, allocator: mem.Allocator) {
	for i in 0 ..< filled {
		free_record_in(&made[i].record, allocator)
		if len(made[i].spans) > 0 {
			delete(made[i].spans, allocator)
		}
	}
	delete(made, allocator)
}

@(private)
highlight_with :: proc(
	rec: Record,
	p: Parsed,
	scratch: mem.Allocator,
	out: mem.Allocator,
) -> (
	field: Field,
	count: int,
	spans: []Span,
	err: Error,
) {
	context.allocator = scratch
	return build_highlight(rec, p, out)
}
