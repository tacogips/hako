#+test
package search

// Regression tests for the round 2 review. Each test is built so that the earlier defect
// makes it fail. Fixtures live only in the private directory of `raven builds run`.
//
// The allocation sweeps do not sample. Each one first counts the allocator requests of one
// call, then fails request 0, 1, 2 ... in turn and requires that the sweep ends exactly at
// that count. Two allocators are swept separately: the one given to the index and used for
// results, and the per-query scratch allocator (through Index.wrap_scratch), which the
// first one never reaches because the scratch arena serves requests from one large block.

import "core:c"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"

// --- fault injection rig ------------------------------------------------------------------

@(private = "file")
Fault_Allocator :: struct {
	backing: mem.Allocator,
	count:   int, // allocation requests seen since the last arm
	fail_at: int, // request number to fail, negative to never fail
	fired:   bool,
}

@(private = "file")
fault_proc :: proc(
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
	f := (^Fault_Allocator)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		n := f.count
		f.count += 1
		if n == f.fail_at {
			f.fired = true
			return nil, .Out_Of_Memory
		}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(private = "file")
wrap_scratch_for_test :: proc(inner: mem.Allocator, user: rawptr) -> mem.Allocator {
	f := (^Fault_Allocator)(user)
	f.backing = inner
	return mem.Allocator{procedure = fault_proc, data = f}
}

// tracking(fault(backing)) serves the index and the caller's results. The scratch fault
// allocator wraps the query arena.
@(private = "file")
Rig :: struct {
	fault:   Fault_Allocator,
	scratch: Fault_Allocator,
	track:   mem.Tracking_Allocator,
	ix:      ^Index,
	base:    int, // live allocations of an idle index
}

@(private = "file")
rig_start :: proc(rig: ^Rig) {
	rig.fault = Fault_Allocator {
		backing = context.allocator,
		fail_at = -1,
	}
	rig.scratch = Fault_Allocator {
		fail_at = -1,
	}
	mem.tracking_allocator_init(&rig.track, mem.Allocator{procedure = fault_proc, data = &rig.fault})
}

@(private = "file")
rig_alloc :: proc(rig: ^Rig) -> mem.Allocator {
	return mem.tracking_allocator(&rig.track)
}

@(private = "file")
rig_open_memory :: proc(t: ^testing.T, rig: ^Rig) -> bool {
	context.allocator = rig_alloc(rig)
	ix, err := open_memory()
	testing.expect_value(t, err, Error.None)
	if err != .None {
		return false
	}
	rig.ix = ix
	rig.base = len(rig.track.allocation_map)
	ix.wrap_scratch = wrap_scratch_for_test
	ix.wrap_user = &rig.scratch
	return true
}

@(private = "file")
rig_stop :: proc(t: ^testing.T, rig: ^Rig) {
	context.allocator = rig_alloc(rig)
	if rig.ix != nil {
		testing.expect_value(t, close(rig.ix), Error.None)
		rig.ix = nil
	}
	testing.expectf(t, len(rig.track.allocation_map) == 0, "leaked %d allocations", len(rig.track.allocation_map))
	testing.expect_value(t, len(rig.track.bad_free_array), 0)
	mem.tracking_allocator_destroy(&rig.track)
}

// Starts counting. n selects the request to fail in the chosen allocator, negative only counts.
@(private = "file")
arm :: proc(rig: ^Rig, scratch: bool, n: int) {
	rig.fault.count, rig.fault.fired, rig.fault.fail_at = 0, false, -1
	rig.scratch.count, rig.scratch.fired, rig.scratch.fail_at = 0, false, -1
	if scratch {
		rig.scratch.fail_at = n
	} else {
		rig.fault.fail_at = n
	}
}

// Stops injecting and reports whether an injected failure actually happened.
@(private = "file")
disarm :: proc(rig: ^Rig) -> bool {
	fired := rig.fault.fired || rig.scratch.fired
	rig.fault.fail_at, rig.scratch.fail_at = -1, -1
	return fired
}

@(private = "file")
requests :: proc(rig: ^Rig, scratch: bool) -> int {
	return rig.scratch.count if scratch else rig.fault.count
}

@(private = "file")
digest_hits :: proc(hits: []Hit) -> string {
	context.allocator = context.temp_allocator
	b := strings.builder_make()
	for h in hits {
		fmt.sbprintf(
			&b,
			"%q %v %v %v %v %v %d %d %q %q %q %q %q",
			h.record.key.id,
			h.record.key.kind,
			h.stage,
			h.score,
			h.coverage,
			h.field,
			h.match_count,
			h.record.page,
			h.record.title,
			h.record.body,
			h.record.tags,
			h.record.context_text,
			h.record.metadata,
		)
		for s in h.spans {
			fmt.sbprintf(&b, "[%d,%d,%v]", s.start, s.end, s.is_match)
		}
		strings.write_string(&b, "\n")
	}
	return strings.to_string(b)
}

@(private = "file")
digest_record :: proc(rec: Record, found: bool) -> string {
	return fmt.tprintf("%v %v %q %v %d %q %q %q %q %q", found, rec.key.kind, rec.key.id, rec.key.scope, rec.page, rec.title, rec.body, rec.tags, rec.context_text, rec.metadata)
}

@(private = "file")
seed_rows :: proc(t: ^testing.T, ix: ^Index) {
	put(t, ix, Record{key = Key{"z", .Message, "m1"}, page = 0, title = "T alpha", body = "alpha beta gamma 検索", tags = "tagone", context_text = "ctx one", metadata = "{\"a\":1}"})
	put(t, ix, Record{key = Key{"z", .Message, "m2"}, page = 1, body = "alpha beta"})
	put(t, ix, Record{key = Key{"z", .Message, "m3"}, page = 0, body = "日本語検索結果と検索語", tags = "検索 tags"})
	put(t, ix, Record{key = Key{"z", .Message, "m4"}, page = 1, body = "gamma only 😀 text"})
	put(t, ix, Record{key = Key{"z", .Message, "m5"}, page = 0, body = "alphabet soup 検"})
	put(t, ix, Record{key = Key{"z", .Page, "3"}, page = 3, body = "alpha page three 検索"})
}

// Every stage and path: strict, relaxed, trigram, one scalar, emoji, repeated term,
// zero-hit ASCII fallback, page filter and a tight limit.
@(private = "file")
sweep_queries :: proc() -> []Query {
	qs := make([dynamic]Query, context.temp_allocator)
	append(&qs, q_of("z", .Message, "alpha 検索", relaxed = true))
	append(&qs, q_of("z", .Message, "alpha beta"))
	append(&qs, q_of("z", .Message, "検"))
	append(&qs, q_of("z", .Message, "検索語"))
	append(&qs, q_of("z", .Message, "検索 検索", relaxed = true))
	append(&qs, q_of("z", .Message, "alph"))
	append(&qs, q_of("z", .Message, "😀"))
	append(&qs, Query{scope = "z", kind = .Message, text = "alpha", filter_page = true, page = 1, limit = 20})
	append(&qs, q_of("z", .Page, "alpha 検索", relaxed = true))
	append(&qs, q_of("z", .Message, "gamma alpha", relaxed = true, limit = 1))
	return qs[:]
}

@(private = "file")
sweep_query :: proc(t: ^testing.T, rig: ^Rig, q: Query, scratch: bool) {
	context.allocator = rig_alloc(rig)
	arm(rig, scratch, -1)
	good, good_err := query(rig.ix, q)
	total := requests(rig, scratch)
	disarm(rig)
	testing.expect_value(t, good_err, Error.None)
	want := digest_hits(good)
	free_hits(good)
	testing.expectf(t, total > 0, "%q: the sweep saw no allocation request, so it proves nothing", q.text)
	testing.expectf(t, len(rig.track.allocation_map) == rig.base, "%q: baseline leaked", q.text)

	finished_at := -1
	for n in 0 ..< total + 8 {
		arm(rig, scratch, n)
		hits, err := query(rig.ix, q)
		fired := disarm(rig)
		if err == .None {
			testing.expectf(t, digest_hits(hits) == want, "%q request %d: success differs from the clean result", q.text, n)
			free_hits(hits)
		} else {
			testing.expectf(t, err == .Allocation, "%q request %d: got %v want Allocation", q.text, n, err)
			testing.expectf(t, hits == nil, "%q request %d: failure returned a partial result", q.text, n)
		}
		testing.expectf(t, fired || err == .None, "%q request %d: no failure injected but got %v", q.text, n, err)
		testing.expectf(
			t,
			len(rig.track.allocation_map) == rig.base,
			"%q request %d: %d live allocations, want %d",
			q.text,
			n,
			len(rig.track.allocation_map),
			rig.base,
		)
		testing.expectf(t, len(rig.track.bad_free_array) == 0, "%q request %d: bad free", q.text, n)
		testing.expectf(t, !rig.ix.retired, "%q request %d: handle retired by an allocation failure", q.text, n)

		// A fresh query after the failure must give the clean answer again.
		again, again_err := query(rig.ix, q)
		testing.expectf(t, again_err == .None, "%q request %d: re-query failed with %v", q.text, n, again_err)
		testing.expectf(t, digest_hits(again) == want, "%q request %d: re-query differs", q.text, n)
		free_hits(again)
		testing.expectf(t, len(rig.track.allocation_map) == rig.base, "%q request %d: re-query leaked", q.text, n)
		if !fired {
			finished_at = n
			break
		}
	}
	testing.expectf(
		t,
		finished_at == total,
		"%q: sweep ended at request %d, expected exactly the %d requests of a clean run",
		q.text,
		finished_at,
		total,
	)
}

@(test)
test_query_survives_failure_of_every_result_allocation :: proc(t: ^testing.T) {
	rig: Rig
	rig_start(&rig)
	if !rig_open_memory(t, &rig) {
		return
	}
	context.allocator = rig_alloc(&rig)
	seed_rows(t, rig.ix)
	for q in sweep_queries() {
		sweep_query(t, &rig, q, false)
	}
	rig_stop(t, &rig)
}

@(test)
test_query_survives_failure_of_every_scratch_allocation :: proc(t: ^testing.T) {
	rig: Rig
	rig_start(&rig)
	if !rig_open_memory(t, &rig) {
		return
	}
	context.allocator = rig_alloc(&rig)
	seed_rows(t, rig.ix)
	for q in sweep_queries() {
		sweep_query(t, &rig, q, true)
	}
	rig_stop(t, &rig)
}

@(test)
test_get_survives_failure_of_every_allocation :: proc(t: ^testing.T) {
	rig: Rig
	rig_start(&rig)
	if !rig_open_memory(t, &rig) {
		return
	}
	context.allocator = rig_alloc(&rig)
	seed_rows(t, rig.ix)
	for key in ([]Key{{"z", .Message, "m1"}, {"z", .Message, "m3"}, {"z", .Message, "absent"}, {"z", .Page, "3"}}) {
		arm(&rig, false, -1)
		clean, clean_found, clean_err := get(rig.ix, key)
		total := requests(&rig, false)
		disarm(&rig)
		testing.expect_value(t, clean_err, Error.None)
		want := digest_record(clean, clean_found)
		free_record(&clean)
		finished_at := -1
		for n in 0 ..< total + 8 {
			arm(&rig, false, n)
			rec, found, err := get(rig.ix, key)
			fired := disarm(&rig)
			if err == .None {
				testing.expectf(t, digest_record(rec, found) == want, "get %q request %d differs", key.id, n)
			} else {
				testing.expectf(t, err == .Allocation, "get %q request %d: got %v", key.id, n, err)
				testing.expectf(t, !found && rec == Record{}, "get %q request %d: partial record", key.id, n)
			}
			free_record(&rec)
			testing.expectf(t, len(rig.track.allocation_map) == rig.base, "get %q request %d leaked", key.id, n)
			if !fired {
				finished_at = n
				break
			}
		}
		testing.expectf(t, finished_at == total, "get %q: sweep ended at %d, expected %d", key.id, finished_at, total)
	}
	rig_stop(t, &rig)
}

@(test)
test_rebuild_survives_failure_of_every_allocation :: proc(t: ^testing.T) {
	rig: Rig
	rig_start(&rig)
	if !rig_open_memory(t, &rig) {
		return
	}
	context.allocator = rig_alloc(&rig)
	seed_rows(t, rig.ix)
	old_rows := []Record{mk("r", .Message, "m1", 0, "oldword one"), mk("r", .Message, "m2", 0, "oldword two")}
	new_rows := []Record {
		mk("r", .Message, "n1", 0, "newword one"),
		mk("r", .Message, "n2", 0, "newword two"),
		mk("r", .Message, "n3", 0, "newword three"),
	}
	arm(&rig, false, -1)
	testing.expect_value(t, rebuild(rig.ix, "r", .Message, new_rows), Error.None)
	total := requests(&rig, false)
	disarm(&rig)
	testing.expectf(t, total > 0, "rebuild must allocate a checked duplicate check")
	finished_at := -1
	for n in 0 ..< total + 8 {
		testing.expect_value(t, rebuild(rig.ix, "r", .Message, old_rows), Error.None)
		arm(&rig, false, n)
		err := rebuild(rig.ix, "r", .Message, new_rows)
		fired := disarm(&rig)
		if err == .None {
			expect_ids(t, rig.ix, q_of("r", .Message, "newword"), "n1,n2,n3")
			expect_ids(t, rig.ix, q_of("r", .Message, "oldword"), "")
		} else {
			// Whole old partition survives. Nothing of the batch is visible, and a
			// duplicate is never mistaken for a storage fault.
			testing.expectf(t, err == .Allocation, "rebuild request %d: got %v want Allocation", n, err)
			expect_ids(t, rig.ix, q_of("r", .Message, "oldword"), "m1,m2")
			expect_ids(t, rig.ix, q_of("r", .Message, "newword"), "")
		}
		testing.expectf(t, fired || err == .None, "rebuild request %d: unexpected %v", n, err)
		testing.expectf(t, len(rig.track.allocation_map) == rig.base, "rebuild request %d leaked", n)
		expect_ids(t, rig.ix, q_of("z", .Message, "gamma"), "m4,m1") // other partitions untouched
		if !fired {
			finished_at = n
			break
		}
	}
	testing.expectf(t, finished_at == total, "rebuild sweep ended at %d, expected %d", finished_at, total)

	// Under memory pressure a duplicate batch is still refused as Invalid whenever the
	// check can run, and is never half applied.
	dups := []Record{mk("r", .Message, "d", 0, "dupword a"), mk("r", .Message, "d", 0, "dupword b")}
	for n in 0 ..< 4 {
		arm(&rig, false, n)
		err := rebuild(rig.ix, "r", .Message, dups)
		disarm(&rig)
		testing.expectf(t, err == .Invalid || err == .Allocation, "duplicate batch with failure at %d: got %v", n, err)
		expect_ids(t, rig.ix, q_of("r", .Message, "dupword"), "")
	}
	rig_stop(t, &rig)
}

@(test)
test_open_memory_survives_allocation_failure :: proc(t: ^testing.T) {
	rig: Rig
	rig_start(&rig)
	context.allocator = rig_alloc(&rig)
	arm(&rig, false, -1)
	clean, clean_err := open_memory()
	total := requests(&rig, false)
	disarm(&rig)
	testing.expect_value(t, clean_err, Error.None)
	testing.expect_value(t, close(clean), Error.None)
	finished_at := -1
	for n in 0 ..< total + 8 {
		arm(&rig, false, n)
		ix, err := open_memory()
		fired := disarm(&rig)
		if err == .None {
			testing.expect(t, ix != nil, "success returns a handle")
			testing.expect_value(t, close(ix), Error.None)
		} else {
			testing.expect_value(t, err, Error.Allocation)
			testing.expect(t, ix == nil, "failure returns no handle")
		}
		testing.expectf(t, len(rig.track.allocation_map) == 0, "open_memory request %d leaked", n)
		if !fired {
			finished_at = n
			break
		}
	}
	testing.expect_value(t, finished_at, total)
	rig_stop(t, &rig)
}

@(test)
test_open_file_survives_allocation_failure_without_clobbering :: proc(t: ^testing.T) {
	dir := fresh_dir("alloc-open")
	defer os.remove_all(dir)
	fresh := fmt.tprintf("%s/new.db", dir)
	foreign_path := fmt.tprintf("%s/foreign.db", dir)
	foreign_bytes := "not a database, keep these bytes"
	testing.expect(t, write_all(foreign_path, foreign_bytes), "fixture written")

	rig: Rig
	rig_start(&rig)
	context.allocator = rig_alloc(&rig)
	finished := false
	for n in 0 ..< 200 {
		os.remove(fresh)
		arm(&rig, false, n)
		ix, err := open_file(fresh)
		fired := disarm(&rig)
		if err == .None {
			testing.expect(t, ix != nil, "success returns a handle")
			testing.expect_value(t, close(ix), Error.None)
		} else {
			testing.expect(t, ix == nil, "failure returns no handle")
			testing.expectf(t, err == .Allocation || err == .Storage, "request %d: got %v", n, err)
			testing.expectf(t, !os.exists(fresh), "request %d: failed open left a created file behind", n)
		}
		testing.expectf(t, fired || err == .None, "request %d: no failure injected but got %v", n, err)

		arm(&rig, false, n)
		fx, ferr := open_file(foreign_path)
		disarm(&rig)
		testing.expectf(t, ferr != .None && fx == nil, "request %d: foreign file must never open", n)
		testing.expectf(t, read_all(foreign_path) == foreign_bytes, "request %d: foreign file changed", n)
		testing.expectf(t, len(rig.track.allocation_map) == 0, "request %d: leaked %d", n, len(rig.track.allocation_map))
		if !fired {
			finished = true
			break
		}
	}
	testing.expect(t, finished, "the sweep must run past the last allocation of open_file")
	rig_stop(t, &rig)
}

// --- allocation failure inside the internal builders ----------------------------------------

@(test)
test_text_builders_report_allocation_failure :: proc(t: ^testing.T) {
	fault := Fault_Allocator {
		backing = context.temp_allocator,
		fail_at = 0,
	}
	failing := mem.Allocator {
		procedure = fault_proc,
		data      = &fault,
	}
	{
		context.allocator = failing
		fault.count, fault.fail_at = 0, 0
		out, err := fold_runes("abc")
		testing.expect_value(t, err, Error.Allocation)
		testing.expect_value(t, len(out), 0) // never a short slice that a caller could index
		fault.count, fault.fail_at = 0, 0
		_, perr := parse_query("alpha beta")
		testing.expect_value(t, perr, Error.Allocation)
		fault.count, fault.fail_at = 0, 0
		_, qerr := fts_phrase(`a"b`)
		testing.expect_value(t, qerr, Error.Allocation)
		fault.count, fault.fail_at = 0, 0
		offs, oerr := rune_offsets("abc")
		testing.expect_value(t, oerr, Error.Allocation)
		testing.expect_value(t, len(offs), 0)
		fault.count, fault.fail_at = 0, 0
		_, rerr := fold_runes("")
		testing.expect_value(t, rerr, Error.None) // nothing to allocate, nothing to fail
	}
	// Every request of the full parse, one at a time, with a working allocator behind.
	context.allocator = failing
	for n in 0 ..< 16 {
		fault.count, fault.fail_at, fault.fired = 0, n, false
		parsed, err := parse_query(`  a"b OR  ünï  😀 `)
		fired := fault.fired
		fault.fail_at = -1
		testing.expectf(t, err == .None || err == .Allocation, "request %d: got %v", n, err)
		testing.expectf(t, fired || err == .None, "request %d: no failure injected but got %v", n, err)
		if err == .None {
			testing.expect_value(t, len(parsed.terms), 4)
		}
	}
}

// --- query transaction recovery -----------------------------------------------------------

@(private = "file")
end_read_transaction :: proc(db: rawptr) {
	// What SQLite does by itself after some errors: the transaction is gone.
	exec_sql(db, "ROLLBACK")
}

@(test)
test_query_keeps_handle_when_transaction_already_ended :: proc(t: ^testing.T) {
	ix := open_ok(t)
	defer close(ix)
	put(t, ix, mk("a", .Message, "m1", 0, "alpha"))
	ix.after_begin = end_read_transaction
	hits, err := query(ix, q_of("a", .Message, "alpha"))
	ix.after_begin = nil
	// A result without its snapshot is not trusted, but the handle is not at fault.
	testing.expect_value(t, err, Error.Storage)
	testing.expect(t, hits == nil, "no result without a snapshot")
	testing.expect(t, !ix.retired, "a vanished read transaction must not retire the handle")
	expect_ids(t, ix, q_of("a", .Message, "alpha"), "m1")
	put(t, ix, mk("a", .Message, "m2", 0, "alpha two"))
	expect_ids(t, ix, q_of("a", .Message, "alpha"), "m1,m2")
	// No transaction may leak out of query, whichever way it ended.
	testing.expect(t, sqlite3_get_autocommit(ix.db) != 0, "query left a transaction open")
}

// --- repeated terms in the relaxed substring stage ----------------------------------------

@(test)
test_relaxed_repeated_term_falls_back_to_its_distinct_term :: proc(t: ^testing.T) {
	ix := open_ok(t)
	defer close(ix)
	put(t, ix, mk("r", .Message, "m1", 0, "football fans"))
	put(t, ix, mk("r", .Message, "m2", 0, "日本語検索結果"))
	put(t, ix, mk("r", .Message, "m3", 0, "unrelated"))

	cases := []struct {
		text:    string,
		relaxed: bool,
		want:    string,
	}{{"foo  FOO", true, "m1"}, {"foo  FOO", false, ""}, {"検索 検索", true, "m2"}, {"検索 検索", false, ""}, {"FOO", true, "m1"}, {"検索", false, "m2"}}
	for c in cases {
		hits, err := query(ix, q_of("r", .Message, c.text, relaxed = c.relaxed))
		testing.expect_value(t, err, Error.None)
		testing.expectf(t, ids_of(hits) == c.want, "%q relaxed=%v: got [%s] want [%s]", c.text, c.relaxed, ids_of(hits), c.want)
		for h in hits {
			testing.expect_value(t, h.stage, Stage.Substring)
			testing.expect_value(t, h.coverage, 1.0)
			testing.expect(t, h.match_count >= 1, "the distinct term is highlighted")
		}
		free_hits(hits)
	}
}

// --- highlight runs --------------------------------------------------------------------------

@(private = "file")
expect_alternating :: proc(t: ^testing.T, h: Hit, loc := #caller_location) {
	for s, i in h.spans {
		testing.expect(t, s.start < s.end, "run is nonempty", loc = loc)
		if i > 0 {
			testing.expect_value(t, s.start, h.spans[i - 1].end, loc = loc)
			testing.expect(t, s.is_match != h.spans[i - 1].is_match, "matched and plain runs alternate", loc = loc)
		}
	}
}

@(test)
test_touching_occurrences_keep_their_count_and_one_run :: proc(t: ^testing.T) {
	ix := open_ok(t)
	defer close(ix)
	Case :: struct {
		body, text: string,
		count:      int,
		spans:      []Span,
	}
	hundred := strings.repeat("ab", 100, context.temp_allocator)
	cases := []Case {
		{"abab", "ab", 2, {{0, 4, true}}},
		{"needleneedle", "needle", 2, {{0, 12, true}}},
		{"検索検索", "検索", 2, {{0, 12, true}}},
		{"xxababyy", "ab", 2, {{0, 2, false}, {2, 6, true}, {6, 8, false}}},
		{"ab ab", "ab", 2, {{0, 2, true}, {2, 3, false}, {3, 5, true}}},
		// 100 occurrences are counted, though only the first 42 scalars fit the window.
		{hundred, "ab", 100, {{0, 42, true}}},
	}
	for c, i in cases {
		scope := fmt.tprintf("t%d", i)
		put(t, ix, mk(scope, .Message, "m", 0, c.body))
		hits, err := query(ix, q_of(scope, .Message, c.text))
		testing.expect_value(t, err, Error.None)
		if !testing.expectf(t, len(hits) == 1, "case %d: want one hit, got %d", i, len(hits)) {
			free_hits(hits)
			continue
		}
		h := hits[0]
		testing.expectf(t, h.match_count == c.count, "case %d: count %d want %d", i, h.match_count, c.count)
		testing.expectf(t, len(h.spans) == len(c.spans), "case %d: spans %v want %v", i, h.spans, c.spans)
		if len(h.spans) == len(c.spans) {
			for want, k in c.spans {
				testing.expectf(t, h.spans[k] == want, "case %d span %d: %v want %v", i, k, h.spans[k], want)
			}
		}
		expect_alternating(t, h)
		free_hits(hits)
	}
}

// --- ranking of relaxed hits ----------------------------------------------------------------

@(test)
test_relaxed_fusion_orders_equal_coverage_by_reciprocal_rank :: proc(t: ^testing.T) {
	ix := open_ok(t)
	defer close(ix)
	filler := strings.repeat("filler ", 30, context.temp_allocator)
	// Red list by BM25 (shorter wins): m3, m2, m1. Blue list: m4. No row has both words.
	put(t, ix, mk("f", .Message, "m1", 0, fmt.tprintf("red %s", filler)))
	put(t, ix, mk("f", .Message, "m2", 0, "red filler filler filler filler filler filler"))
	put(t, ix, mk("f", .Message, "m3", 0, "red"))
	put(t, ix, mk("f", .Message, "m4", 0, "blue"))
	hits, err := query(ix, q_of("f", .Message, "red blue", relaxed = true))
	testing.expect_value(t, err, Error.None)
	defer free_hits(hits)
	// m3 and m4 are both rank 1 in their list, so they tie and the id decides. Then
	// rank 2 (m2), then rank 3 (m1). Plain id order (m1, m2, m3, m4) would differ.
	testing.expect_value(t, ids_of(hits), "m3,m4,m2,m1")
	for h, i in hits {
		testing.expect_value(t, h.stage, Stage.Relaxed)
		testing.expect_value(t, h.coverage, 0.5)
		if i > 0 {
			testing.expectf(t, hits[i - 1].score >= h.score, "relaxed scores must not increase at %d", i)
		}
	}
	if len(hits) == 4 {
		testing.expect_value(t, hits[0].score, 1.0 / 61.0)
		testing.expect_value(t, hits[1].score, 1.0 / 61.0)
		testing.expect_value(t, hits[2].score, 1.0 / 62.0)
		testing.expect_value(t, hits[3].score, 1.0 / 63.0)
	}
	// A row in both lists beats a row in one, whatever its rank.
	put(t, ix, mk("f", .Message, "m5", 0, "red blue filler filler filler filler filler filler filler filler"))
	both, berr := query(ix, q_of("f", .Message, "red blue", relaxed = true))
	defer free_hits(both)
	testing.expect_value(t, berr, Error.None)
	if len(both) > 0 {
		testing.expect_value(t, both[0].record.key.id, "m5")
		testing.expect_value(t, both[0].stage, Stage.Strict)
	}
}

// --- files -------------------------------------------------------------------------------------

foreign import libc_for_tests "system:c"

@(default_calling_convention = "c")
foreign libc_for_tests {
	@(link_name = "symlink", private = "file")
	make_symlink :: proc(target, link_path: cstring) -> c.int ---
}

@(test)
test_symlinks_are_refused_and_never_followed :: proc(t: ^testing.T) {
	dir := fresh_dir("symlinks")
	defer os.remove_all(dir)
	real := fmt.tprintf("%s/real.db", dir)

	ix, err := open_file(real)
	testing.expect_value(t, err, Error.None)
	if err != .None {
		return
	}
	put(t, ix, mk("w", .Message, "m1", 0, "kept"))
	testing.expect_value(t, close(ix), Error.None)
	before := strings.clone(read_all(real), context.temp_allocator)
	testing.expect(t, len(before) > 0, "real database written")

	// A link to a valid index.
	good_link := fmt.tprintf("%s/good-link.db", dir)
	good_c, _ := strings.clone_to_cstring(good_link, context.temp_allocator)
	testing.expect_value(t, int(make_symlink("real.db", good_c)), 0)
	_, good_err := open_file(good_link)
	testing.expect_value(t, good_err, Error.Invalid)
	testing.expect(t, is_symlink(good_c), "the link itself is untouched")
	testing.expect(t, read_all(real) == before, "the target bytes are untouched")

	// A dangling link must not be created through.
	dangling := fmt.tprintf("%s/dangling.db", dir)
	dangling_c, _ := strings.clone_to_cstring(dangling, context.temp_allocator)
	testing.expect_value(t, int(make_symlink("missing.db", dangling_c)), 0)
	_, dangling_err := open_file(dangling)
	testing.expect_value(t, dangling_err, Error.Invalid)
	testing.expect(t, is_symlink(dangling_c), "the dangling link itself is untouched")
	testing.expect(t, !os.exists(fmt.tprintf("%s/missing.db", dir)), "nothing was created behind the link")

	// The real file still opens normally and still has its data.
	again, aerr := open_file(real)
	testing.expect_value(t, aerr, Error.None)
	if aerr == .None {
		expect_ids(t, again, q_of("w", .Message, "kept"), "m1")
		testing.expect_value(t, close(again), Error.None)
	}
}

@(private = "file")
release_lock_later :: proc(db: rawptr) {
	time.sleep(60 * time.Millisecond)
	exec_sql(db, "ROLLBACK")
}

@(test)
test_open_waits_for_a_briefly_locked_index :: proc(t: ^testing.T) {
	dir := fresh_dir("busy-open")
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/hako.db", dir)
	a, aerr := open_file(path)
	testing.expect_value(t, aerr, Error.None)
	if aerr != .None {
		return
	}
	defer close(a)
	put(t, a, mk("w", .Message, "m1", 0, "present"))
	// An exclusive lock keeps even readers out until the thread lets go after 60 ms. The
	// read-only precheck must wait for it (the timeout is 200 ms) instead of failing.
	testing.expect_value(t, exec_sql(a.db, "BEGIN EXCLUSIVE"), Error.None)
	releaser := thread.create_and_start_with_poly_data(a.db, release_lock_later)
	b, berr := open_file(path)
	thread.join(releaser)
	thread.destroy(releaser)
	testing.expect_value(t, berr, Error.None)
	if berr == .None {
		expect_ids(t, b, q_of("w", .Message, "present"), "m1")
		testing.expect_value(t, close(b), Error.None)
	}
}

// --- schema definition and bind errors ---------------------------------------------------------

@(test)
test_definition_check_only_trusts_tables :: proc(t: ^testing.T) {
	db: rawptr
	rc := sqlite3_open_v2(":memory:", &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
	testing.expect_value(t, int(rc), SQLITE_OK)
	defer sqlite3_close_v2(db)
	testing.expect_value(t, exec_sql(db, "CREATE TABLE other(x)"), Error.None)
	// The trigger is stored first and has the same name as the table that follows.
	testing.expect_value(t, exec_sql(db, "CREATE TRIGGER records AFTER INSERT ON other BEGIN SELECT 1; END"), Error.None)
	testing.expect_value(t, exec_sql(db, SQL_RECORDS), Error.None)
	testing.expect_value(t, expect_definition(db, "records", SQL_RECORDS), Error.None)
	testing.expect_value(t, expect_definition(db, "records", "CREATE TABLE records(x)"), Error.Incompatible)
	// A trigger alone never stands in for a table.
	testing.expect_value(t, exec_sql(db, "CREATE TRIGGER ghost AFTER INSERT ON other BEGIN SELECT 1; END"), Error.None)
	testing.expect_value(t, expect_definition(db, "ghost", "anything"), Error.Incompatible)
}

@(test)
test_bind_errors_are_classified :: proc(t: ^testing.T) {
	testing.expect_value(t, bind_rc(SQLITE_OK), Error.None)
	testing.expect_value(t, bind_rc(SQLITE_NOMEM), Error.Allocation)
	testing.expect_value(t, bind_rc(SQLITE_TOOBIG), Error.Invalid)
	testing.expect_value(t, bind_rc(SQLITE_RANGE), Error.Storage)
	testing.expect_value(t, bind_rc(SQLITE_ERROR), Error.Storage)
	testing.expect_value(t, rc_error(SQLITE_NOMEM), Error.Allocation)

	db: rawptr
	rc := sqlite3_open_v2(":memory:", &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
	testing.expect_value(t, int(rc), SQLITE_OK)
	defer sqlite3_close_v2(db)
	st, perr := stmt_prepare(db, "SELECT ?1")
	testing.expect_value(t, perr, Error.None)
	if perr != .None {
		return
	}
	testing.expect_value(t, bind_text(st, 1, "fits"), Error.None)
	testing.expect_value(t, bind_i64(st, 1, 7), Error.None)
	testing.expect_value(t, bind_text(st, 7, "no such parameter"), Error.Storage)
	testing.expect_value(t, bind_i64(st, 0, 1), Error.Storage)
	// SQLite clamps SQLITE_LIMIT_LENGTH to at least 30 bytes.
	sqlite3_limit(db, SQLITE_LIMIT_LENGTH, 32)
	testing.expect_value(t, int(sqlite3_limit(db, SQLITE_LIMIT_LENGTH, -1)), 32)
	testing.expect_value(t, bind_text(st, 1, "012345678901234567890123456789012"), Error.Invalid)
	testing.expect_value(t, bind_all(st, []Arg{"012345678901234567890123456789012"}), Error.Invalid)
	testing.expect_value(t, bind_all(st, []Arg{i64(1), "x"}), Error.Storage) // index 2 does not exist
	testing.expect_value(t, stmt_close(&st), Error.None)
}

@(test)
test_oversized_value_is_invalid_and_rolls_back :: proc(t: ^testing.T) {
	ix := open_ok(t)
	defer close(ix)
	put(t, ix, mk("a", .Message, "m1", 0, "short"))
	sqlite3_limit(ix.db, SQLITE_LIMIT_LENGTH, 100_000)
	big := strings.repeat("x", 200_000, context.temp_allocator)
	testing.expect_value(t, upsert(ix, mk("a", .Message, "m2", 0, big)), Error.Invalid)
	testing.expect_value(t, upsert(ix, mk("a", .Message, "m1", 0, big)), Error.Invalid)
	sqlite3_limit(ix.db, SQLITE_LIMIT_LENGTH, 1_000_000_000)
	// Neither failed write changed anything or retired the handle.
	got, found, gerr := get(ix, Key{"a", .Message, "m2"})
	testing.expect_value(t, gerr, Error.None)
	testing.expect(t, !found, "failed insert left no row")
	free_record(&got)
	expect_ids(t, ix, q_of("a", .Message, "short"), "m1")
	put(t, ix, mk("a", .Message, "m2", 0, "later write works"))
	expect_ids(t, ix, q_of("a", .Message, "later"), "m2")
}
