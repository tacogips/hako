package search

// Query planner: strict, relaxed and substring stages merged under one read snapshot.
//
// Planning memory comes from a per-call arena, so every scratch allocation is checked and a
// failure anywhere is reported as Allocation with no result. Caller-owned output comes from
// the calling context allocator and is freed whole on any failure.

import "core:mem"
import "core:slice"
import "core:sync"

@(private)
RELAXED_PER_TERM :: 50
@(private)
SHORT_NEEDLE_RUNES :: 3 // needles shorter than this skip the trigram index
@(private)
RRF_K :: 60.0

@(private)
SQL_WORD_RANK ::
	"SELECT r.id, r.page, bm25(words, 3.0, 1.0, 2.0, 1.0) AS s, r.title, r.body, r.tags, r.context_text " +
	"FROM words CROSS JOIN records r ON r.rowid = words.rowid " +
	"WHERE words MATCH ?1 AND r.scope = ?2 AND r.kind = ?3 AND (?4 = 0 OR r.page = ?5) " +
	"ORDER BY s ASC, CASE WHEN r.kind = 1 THEN r.page ELSE 0 END ASC, r.id ASC LIMIT ?6"

@(private)
SQL_GRAM_ROWS ::
	"SELECT r.id, r.page, r.title, r.body, r.tags, r.context_text " +
	"FROM grams CROSS JOIN records r ON r.rowid = grams.rowid " +
	"WHERE grams MATCH ?1 AND r.scope = ?2 AND r.kind = ?3 AND (?4 = 0 OR r.page = ?5)"

@(private)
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
	if index.wrap_scratch != nil {
		scratch = index.wrap_scratch(scratch, index.wrap_user)
	}

	// One read snapshot spans every stage and the hydration of winners.
	if berr := exec_sql(index.db, "BEGIN"); berr != .None {
		return nil, berr
	}
	if index.after_begin != nil {
		index.after_begin(index.db)
	}
	parsed: Parsed
	cands: []Cand
	{
		context.allocator = scratch
		parsed, err = parse_query(q.text)
		if err == .None {
			cands, err = collect(index, q, parsed)
		}
	}
	if err == .None {
		hits, err = hydrate(index, q, parsed, cands, scratch, out)
	}
	// A read transaction has nothing to commit, so rolling back ends it. SQLite may already
	// have rolled it back itself after an error. Then there is nothing to undo and the
	// handle stays usable, but a result computed without its snapshot is not returned.
	if sqlite3_get_autocommit(index.db) == 0 {
		if exec_sql(index.db, "ROLLBACK") != .None {
			index.retired = true
			if err == .None {
				err = .Storage
			}
		}
	} else if err == .None {
		err = .Storage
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
	seen: Slot_Table

	// Strict AND. A term without tokens would be dropped from the AND, so such
	// queries rely on the literal substring path instead.
	if p.all_usable && len(p.terms) > 0 {
		strict := make([dynamic]Cand)
		expr, eerr := fts_and(p.terms)
		if eerr != .None {
			return nil, eerr
		}
		if rerr := ranked_rows(ix, expr, q, i64(q.limit), &strict, p.whole if p.non_ascii && len(p.whole) < SHORT_NEEDLE_RUNES else nil); rerr != .None {
			return nil, rerr
		}
		for c in strict {
			item := c
			item.stage = .Strict
			item.coverage = 1
			item.score = -c.score
			if aerr := admit(&list, &seen, item, q.limit); aerr != .None {
				return nil, aerr
			}
		}
	}

	if q.relaxed && len(p.terms) >= 2 && len(list) < q.limit {
		if rerr := relaxed_stage(ix, q, p, &list, &seen); rerr != .None {
			return nil, rerr
		}
	}

	if len(list) < q.limit && (p.non_ascii || len(list) == 0) {
		if serr := substring_stage(ix, q, p, &list, &seen); serr != .None {
			return nil, serr
		}
	}
	return list[:], .None
}

// First occurrence of a full key wins. Duplicates consume no slot.
@(private)
admit :: proc(list: ^[dynamic]Cand, seen: ^Slot_Table, c: Cand, limit: int) -> Error {
	if len(list) >= limit {
		return .None
	}
	if table_find(seen, c.id) >= 0 {
		return .None
	}
	if _, terr := table_add(seen, Slot{key = c.id}); terr != .None {
		return terr
	}
	if _, aerr := append(list, c); aerr != nil {
		return .Allocation
	}
	return .None
}

@(private)
bind_scope :: proc(st: Stmt, base: int, q: Query) -> Error {
	filter := i64(0)
	if q.filter_page {
		filter = 1
	}
	err := bind_text(st, base, q.scope)
	if err == .None {
		err = bind_i64(st, base + 1, i64(q.kind))
	}
	if err == .None {
		err = bind_i64(st, base + 2, filter)
	}
	if err == .None {
		err = bind_i64(st, base + 3, i64(q.page))
	}
	return err
}

@(private)
order_page_of :: proc(q: Query, page: u32) -> u32 {
	return page if q.kind == .Page else 0
}

// One word MATCH ranked by weighted BM25 within the scoped, page-filtered rows.
// score holds the raw bm25 value (lower is better).
@(private)
ranked_rows :: proc(ix: ^Index, match: string, q: Query, limit: i64, out: ^[dynamic]Cand, needle: []rune = nil) -> Error {
	st, err := stmt_prepare(ix.db, SQL_WORD_RANK)
	if err != .None {
		return err
	}
	err = bind_text(st, 1, match)
	if err == .None {
		err = bind_scope(st, 2, q)
	}
	if err == .None {
		err = bind_i64(st, 6, -1 if len(needle) > 0 else limit)
	}
	buf: [dynamic]rune
	for err == .None {
		rc := sqlite3_step(st.h)
		if rc == SQLITE_DONE {
			break
		}
		if rc != SQLITE_ROW {
			err = rc_error(rc)
			break
		}
		if len(needle) > 0 {
			matched := false
			for i in 3..<7 {
				view, verr := col_view(st, i)
				if verr != .None { err = verr; break }
				if ferr := fold_into(&buf, view); ferr != .None { err = ferr; break }
				if index_runes(buf[:], needle) >= 0 { matched = true; break }
			}
			if err != .None { break }
			if !matched { continue }
		}
		id, ierr := col_text(st, 0, context.allocator)
		if ierr != .None {
			err = ierr
			break
		}
		page := u32(col_i64(st, 1))
		cand := Cand {
			id         = id,
			page       = page,
			order_page = order_page_of(q, page),
			score      = col_f64(st, 2),
		}
		if _, aerr := append(out, cand); aerr != nil {
			err = .Allocation
		}
		if len(needle) > 0 && len(out) >= int(limit) { break }
	}
	ferr := stmt_close(&st)
	if err == .None {
		err = ferr
	}
	return err
}

// Per-term word lists fused by distinct list count, then reciprocal rank.
@(private)
relaxed_stage :: proc(ix: ^Index, q: Query, p: Parsed, list: ^[dynamic]Cand, seen: ^Slot_Table) -> Error {
	fused: Slot_Table
	for t in p.terms {
		if !t.usable {
			continue
		}
		raw := make([dynamic]Cand)
		phrase, perr := fts_phrase(t.text)
		if perr != .None {
			return perr
		}
		// Winners already admitted are skipped, so ask for that many extra rows.
		if err := ranked_rows(ix, phrase, q, i64(RELAXED_PER_TERM + len(list)), &raw); err != .None {
			return err
		}
		rank := 0
		for c in raw {
			if table_find(seen, c.id) >= 0 {
				continue
			}
			if rank >= RELAXED_PER_TERM {
				break
			}
			rank += 1
			at := table_find(&fused, c.id)
			if at < 0 {
				added, terr := table_add(&fused, Slot{key = c.id, page = c.page})
				if terr != .None {
					return terr
				}
				at = added
			}
			fused.entries[at].count += 1
			fused.entries[at].rr += 1.0 / (RRF_K + f64(rank))
		}
	}
	ranked := make([dynamic]Cand)
	total := f64(len(p.terms))
	for f in fused.entries {
		cand := Cand {
			id         = f.key,
			page       = f.page,
			order_page = order_page_of(q, f.page),
			stage      = .Relaxed,
			score      = f.rr,
			coverage   = f64(f.count) / total,
		}
		if _, aerr := append(&ranked, cand); aerr != nil {
			return .Allocation
		}
	}
	slice.sort_by(ranked[:], relaxed_less)
	for c in ranked {
		if aerr := admit(list, seen, c, q.limit); aerr != .None {
			return aerr
		}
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
Folded4 :: struct {
	bufs: [4][dynamic]rune,
}

// In relaxed mode the individual distinct terms are needles as well, unless the whole
// trimmed query is itself the one distinct term. A repeated term such as "foo  FOO" has one
// distinct term but a trimmed text that no field is likely to contain verbatim.
@(private)
wants_term_needles :: proc(q: Query, p: Parsed) -> bool {
	if !q.relaxed {
		return false
	}
	if len(p.terms) > 1 {
		return true
	}
	return len(p.terms) == 1 && !slice.equal(p.whole, p.terms[0].folded)
}

@(private)
substring_stage :: proc(ix: ^Index, q: Query, p: Parsed, list: ^[dynamic]Cand, seen: ^Slot_Table) -> Error {
	needles := make([dynamic]Needle)
	if _, aerr := append(&needles, Needle{text = p.trimmed, folded = p.whole, whole = true}); aerr != nil {
		return .Allocation
	}
	if wants_term_needles(q, p) {
		for t in p.terms {
			if _, aerr := append(&needles, Needle{text = t.text, folded = t.folded}); aerr != nil {
				return .Allocation
			}
		}
	}
	acc: Slot_Table
	bufs: Folded4
	short := make([dynamic]Needle)
	for n in needles {
		if len(n.folded) >= SHORT_NEEDLE_RUNES {
			// Candidates come from the trigram index, then literal containment is verified.
			one := [1]Needle{n}
			if err := scan_rows(ix, q, one[:], true, &acc, &bufs); err != .None {
				return err
			}
		} else if _, aerr := append(&short, n); aerr != nil {
			return .Allocation
		}
	}
	if len(short) > 0 {
		if err := scan_rows(ix, q, short[:], false, &acc, &bufs); err != .None {
			return err
		}
	}

	ranked := make([dynamic]Cand)
	total := f64(len(p.terms))
	for a in acc.entries {
		coverage := 1.0
		if !a.whole {
			coverage = f64(a.count) / total
		}
		cand := Cand {
			id         = a.key,
			page       = a.page,
			order_page = order_page_of(q, a.page),
			stage      = .Substring,
			score      = coverage,
			coverage   = coverage,
		}
		if _, aerr := append(&ranked, cand); aerr != nil {
			return .Allocation
		}
	}
	slice.sort_by(ranked[:], substring_less)
	for c in ranked {
		if aerr := admit(list, seen, c, q.limit); aerr != .None {
			return aerr
		}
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
	acc: ^Slot_Table,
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
		phrase, perr := fts_phrase(prefix)
		if perr != .None {
			err = perr
		} else {
			err = bind_text(st, 1, phrase)
			if err == .None {
				err = bind_scope(st, 2, q)
			}
		}
	} else {
		err = bind_scope(st, 1, q)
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
note_row :: proc(st: Stmt, needles: []Needle, acc: ^Slot_Table, bufs: ^Folded4) -> Error {
	id, ierr := col_view(st, 0)
	if ierr != .None {
		return ierr
	}
	for i in 0 ..< 4 {
		view, verr := col_view(st, 2 + i)
		if verr != .None {
			return verr
		}
		if ferr := fold_into(&bufs.bufs[i], view); ferr != .None {
			return ferr
		}
	}
	whole_hit := false
	matched := 0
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
		if n.whole {
			whole_hit = true
		} else {
			matched += 1
		}
	}
	if !whole_hit && matched == 0 {
		return .None
	}
	at := table_find(acc, id)
	if at < 0 {
		key, kerr := col_text(st, 0, context.allocator)
		if kerr != .None {
			return kerr
		}
		added, terr := table_add(acc, Slot{key = key, page = u32(col_i64(st, 1))})
		if terr != .None {
			return terr
		}
		at = added
	}
	if whole_hit {
		acc.entries[at].whole = true
	}
	acc.entries[at].count += matched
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
		key := Key {
			scope = q.scope,
			kind  = q.kind,
			id    = c.id,
		}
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
			record      = rec,
			stage       = c.stage,
			score       = c.score,
			coverage    = c.coverage,
			field       = field,
			match_count = count,
			spans       = spans,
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
