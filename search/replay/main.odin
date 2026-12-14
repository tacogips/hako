#+feature dynamic-literals
package main

// Replays Quint ITF traces of search/index.qnt against a real in-memory search index.
//
// Only the inputs of each row (op, scope, kind, id, page, word, batch) drive the index.
// The expected state (accepted, rows, posts) is decoded separately and compared with what
// the real index returns through get and query, for every key and probe in the finite
// model domain. A fresh index is opened per trace. The first divergence is reported by
// quint-odin with the trace path and step, and by this file with the exact probe.
//
// Replay covers the sampled traces only. It is evidence, not a proof.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import q "../../quint-odin"
import search ".."

State :: struct {
	ix:       ^search.Index,
	accepted: bool,
}

SCOPES := [2]string{"s1", "s2"}
KINDS := [3]string{"page", "message", "document"}
WORDS := [3]string{"old", "new", "mid"}
PROBES := [3]int{-1, 0, 1}

// The id "0" is shared by all three kinds, so a cross-kind collision is part of every trace.
PAGE_IDS := [2]string{"0", "1"}
MESSAGE_IDS := [3]string{"0", "m1", "m2"}
DOCUMENT_IDS := [2]string{"0", "d1"}

ids_for :: proc(kind: string) -> []string {
	switch kind {
	case "page":
		return PAGE_IDS[:]
	case "document":
		return DOCUMENT_IDS[:]
	}
	return MESSAGE_IDS[:]
}

kind_of :: proc(name: string) -> (search.Kind, bool) {
	switch name {
	case "page":
		return .Page, true
	case "message":
		return .Message, true
	case "document":
		return .Document, true
	}
	return .Document, false
}

// The body wraps the word in a letter on each side, so the word is a token of the title
// only and a mere substring of the body. Word probes reach the strict path through the
// title, and prefix probes reach the substring paths through both fields.
body_of :: proc(word: string) -> string {
	return fmt.tprintf("x%sx", word)
}

// The record the model stands for: the title is the word and the body wraps it.
record_for :: proc(scope, kind_name, id: string, page: int, word: string) -> (search.Record, bool) {
	kind, ok := kind_of(kind_name)
	if !ok || page < 0 {
		return {}, false
	}
	return search.Record {
			key = search.Key{scope, kind, id},
			page = u32(page),
			title = word,
			body = body_of(word),
			metadata = fmt.tprintf("m-%s", word),
		},
		true
}

// --- ITF access --------------------------------------------------------------------

text :: proc(row: q.Row, name: string) -> (string, bool) {
	s, ok := row[name].(string)
	return s, ok
}

number :: proc(row: q.Row, name: string) -> (int, bool) {
	n, ok := q.integer(row[name])
	return int(n), ok
}

// ITF encodes Quint maps as {"#map": [[key, value], ...]}.
map_entries :: proc(v: json.Value) -> (json.Array, bool) {
	obj, ok := v.(json.Object)
	if !ok || len(obj) != 1 {
		return nil, false
	}
	entries, found := obj["#map"].(json.Array)
	return entries, found
}

// ITF encodes Quint sets as {"#set": [...]}.
set_items :: proc(v: json.Value) -> (json.Array, bool) {
	obj, ok := v.(json.Object)
	if !ok || len(obj) != 1 {
		return nil, false
	}
	items, found := obj["#set"].(json.Array)
	return items, found
}

as_row :: proc(v: json.Value) -> (q.Row, bool) {
	obj, ok := v.(json.Object)
	return q.Row(obj), ok
}

// --- actions: inputs only ---------------------------------------------------------------

fresh :: proc(p: ^State) -> bool {
	if p.ix != nil {
		search.close(p.ix)
		p.ix = nil
	}
	ix, err := search.open_memory()
	if err != .None {
		fmt.eprintln("open_memory failed:", err)
		return false
	}
	p.ix = ix
	p.accepted = true
	return true
}

// Accepted and Invalid are the only outcomes the model knows. Anything else is a bug.
settle :: proc(p: ^State, what: string, err: search.Error) -> bool {
	#partial switch err {
	case .None:
		p.accepted = true
		return true
	case .Invalid:
		p.accepted = false
		return true
	}
	fmt.eprintln(what, "failed unexpectedly:", err)
	return false
}

act_init :: proc(p: ^State, row: q.Row) -> bool {
	return fresh(p)
}

act_read :: proc(p: ^State, row: q.Row) -> bool {
	p.accepted = true
	return p.ix != nil
}

act_upsert :: proc(p: ^State, row: q.Row) -> bool {
	scope, ok1 := text(row, "scope")
	kind, ok2 := text(row, "kind")
	id, ok3 := text(row, "id")
	word, ok4 := text(row, "word")
	page, ok5 := number(row, "page")
	if !(ok1 && ok2 && ok3 && ok4 && ok5) || p.ix == nil {
		return false
	}
	rec, ok := record_for(scope, kind, id, page, word)
	if !ok {
		return false
	}
	return settle(p, "upsert", search.upsert(p.ix, rec))
}

act_remove :: proc(p: ^State, row: q.Row) -> bool {
	scope, ok1 := text(row, "scope")
	kind_name, ok2 := text(row, "kind")
	id, ok3 := text(row, "id")
	kind, ok4 := kind_of(kind_name)
	if !(ok1 && ok2 && ok3 && ok4) || p.ix == nil {
		return false
	}
	return settle(p, "remove", search.remove(p.ix, search.Key{scope, kind, id}))
}

act_rebuild :: proc(p: ^State, row: q.Row) -> bool {
	scope, ok1 := text(row, "scope")
	kind_name, ok2 := text(row, "kind")
	kind, ok3 := kind_of(kind_name)
	items, ok4 := row["batch"].(json.Array)
	if !(ok1 && ok2 && ok3 && ok4) || p.ix == nil {
		return false
	}
	rows := make([dynamic]search.Record, context.temp_allocator)
	for item in items {
		fields, is_row := as_row(item)
		if !is_row {
			return false
		}
		s, a1 := text(fields, "scope")
		k, a2 := text(fields, "kind")
		i, a3 := text(fields, "id")
		w, a4 := text(fields, "word")
		pg, a5 := number(fields, "page")
		if !(a1 && a2 && a3 && a4 && a5) {
			return false
		}
		rec, built := record_for(s, k, i, pg, w)
		if !built {
			return false
		}
		append(&rows, rec)
	}
	return settle(p, "rebuild", search.rebuild(p.ix, scope, kind, rows[:]))
}

// --- comparison against the expected state -----------------------------------------------

Expected_Row :: struct {
	page: int,
	word: string,
}

// Looks a key up in the expected rows map.
expected_row :: proc(entries: json.Array, scope, kind, id: string) -> (Expected_Row, bool, bool) {
	for entry in entries {
		pair, is_pair := entry.(json.Array)
		if !is_pair || len(pair) != 2 {
			return {}, false, false
		}
		key, is_key := as_row(pair[0])
		value, is_value := as_row(pair[1])
		if !is_key || !is_value {
			return {}, false, false
		}
		s, ok1 := text(key, "scope")
		k, ok2 := text(key, "kind")
		i, ok3 := text(key, "id")
		if !(ok1 && ok2 && ok3) {
			return {}, false, false
		}
		if s == scope && k == kind && i == id {
			page, ok4 := number(value, "page")
			word, ok5 := text(value, "word")
			return Expected_Row{page, word}, ok4 && ok5, ok4 && ok5
		}
	}
	return {}, false, true
}

// Expected ids for a probe, from the model's postings, sorted.
expected_ids :: proc(posts: json.Array, scope, kind, word: string, probe: int) -> ([]string, bool) {
	ids := make([dynamic]string, context.temp_allocator)
	for item in posts {
		fields, is_row := as_row(item)
		if !is_row {
			return nil, false
		}
		s, ok1 := text(fields, "scope")
		k, ok2 := text(fields, "kind")
		i, ok3 := text(fields, "id")
		w, ok4 := text(fields, "word")
		pg, ok5 := number(fields, "page")
		if !(ok1 && ok2 && ok3 && ok4 && ok5) {
			return nil, false
		}
		if s == scope && k == kind && w == word && (probe < 0 || pg == probe) {
			append(&ids, i)
		}
	}
	slice.sort(ids[:])
	return ids[:], true
}

join :: proc(ids: []string) -> string {
	return strings.join(ids, ",", context.temp_allocator)
}

// One spelling of a probe and the stage that must serve it.
Variant :: struct {
	word:    string,
	text:    string,
	relaxed: bool,
	stage:   search.Stage,
}

probe_variants :: proc(word: string) -> [4]Variant {
	return [4]Variant {
		{word, word, false, .Strict},
		{word, fmt.tprintf("%s %s", strings.to_upper(word, context.temp_allocator), word), true, .Strict},
		{word, word[:2], false, .Substring},
		{word, fmt.tprintf("x%s", word[:2]), false, .Substring},
	}
}

// Compares a real result with the model: exact key set, no duplicates, and for every hit
// the scope, kind, page filter, stage, stored fields and a counted, nonempty highlight.
check_hits :: proc(hits: []search.Hit, request: search.Query, variant: Variant, want: []string, probe: int) -> bool {
	actual := make([dynamic]string, context.temp_allocator)
	for hit in hits {
		key := hit.record.key
		if key.scope != request.scope || key.kind != request.kind {
			fmt.eprintln("hit from another scope or kind:", key)
			return false
		}
		if probe >= 0 && int(hit.record.page) != probe {
			fmt.eprintln("hit outside the page filter:", key.id, hit.record.page)
			return false
		}
		if hit.stage != variant.stage {
			fmt.eprintln("hit", key.id, "served by", hit.stage, "expected", variant.stage)
			return false
		}
		if hit.record.title != variant.word || hit.record.body != body_of(variant.word) {
			fmt.eprintln("hit", key.id, "carries other fields:", hit.record.title, hit.record.body)
			return false
		}
		if hit.match_count < 1 || len(hit.spans) == 0 {
			fmt.eprintln("hit", key.id, "has no counted highlight")
			return false
		}
		append(&actual, key.id)
	}
	slice.sort(actual[:])
	for i in 1 ..< len(actual) {
		if actual[i] == actual[i - 1] {
			fmt.eprintln("duplicate hit", actual[i])
			return false
		}
	}
	if !slice.equal(actual[:], want) {
		fmt.eprintfln("actual [%s]", join(actual[:]))
		return false
	}
	return true
}

matches :: proc(p: ^State, row: q.Row) -> bool {
	if p.ix == nil {
		fmt.eprintln("no index")
		return false
	}
	accepted, ok := row["accepted"].(bool)
	if !ok || accepted != p.accepted {
		fmt.eprintln("accepted: expected", row["accepted"], "actual", p.accepted)
		return false
	}
	rows_map, rows_ok := map_entries(row["rows"])
	posts, posts_ok := set_items(row["posts"])
	if !rows_ok || !posts_ok {
		fmt.eprintln("rows or posts are not ITF map and set values")
		return false
	}

	// Every key of the finite domain: stored payloads, including absence.
	for scope in SCOPES {
		for kind_name in KINDS {
			kind, _ := kind_of(kind_name)
			for id in ids_for(kind_name) {
				want, present, valid := expected_row(rows_map, scope, kind_name, id)
				if !valid {
					fmt.eprintln("malformed expected row for", scope, kind_name, id)
					return false
				}
				got, found, err := search.get(p.ix, search.Key{scope, kind, id})
				if err != .None {
					fmt.eprintln("get failed:", err)
					return false
				}
				if found != present {
					fmt.eprintln("get", scope, kind_name, id, "found", found, "expected", present)
					search.free_record(&got)
					return false
				}
				good := true
				if found {
					good = int(got.page) == want.page &&
					       got.body == body_of(want.word) &&
					       got.title == want.word &&
					       got.metadata == fmt.tprintf("m-%s", want.word)
					if !good {
						fmt.eprintln("get", scope, kind_name, id, "payload", got, "expected", want)
					}
				}
				search.free_record(&got)
				if !good {
					return false
				}
			}
		}
	}

	// Every query probe: stale words, page filters and colliding ids across scopes.
	for scope in SCOPES {
		for kind_name in KINDS {
			kind, _ := kind_of(kind_name)
			for word in WORDS {
				for probe in PROBES {
					if kind == .Document && probe >= 0 {
						// Documents have no page. The index refuses the filter and returns nothing.
						refused, refusal := search.query(
							p.ix,
							search.Query{scope = scope, kind = kind, text = word, filter_page = true, page = u32(probe), limit = 100},
						)
						if refusal != .Invalid || refused != nil {
							fmt.eprintln("document page filter: got", refusal, "expected Invalid and no hits")
							return false
						}
						continue
					}
					want, built := expected_ids(posts, scope, kind_name, word, probe)
					if !built {
						fmt.eprintln("malformed expected posting")
						return false
					}
					// Every spelling reaches the same rows by a different route: the word as a
					// token (strict), a repeated relaxed term (strict, one distinct term), a
					// two letter prefix (short path) and a three letter piece of the body
					// (trigram path). The latter two are substring stage hits.
					for variant in probe_variants(word) {
						request := search.Query {
							scope       = scope,
							kind        = kind,
							text        = variant.text,
							relaxed     = variant.relaxed,
							filter_page = probe >= 0,
							page        = u32(max(probe, 0)),
							limit       = 100,
						}
						hits, err := search.query(p.ix, request)
						if err != .None {
							fmt.eprintln("query failed:", err)
							return false
						}
						good := check_hits(hits, request, variant, want, probe)
						if !good {
							fmt.eprintfln(
								"query scope=%s kind=%s text=%q relaxed=%v page=%d: expected [%s]",
								scope,
								kind_name,
								variant.text,
								variant.relaxed,
								probe,
								join(want),
							)
						}
						search.free_hits(hits)
						if !good {
							return false
						}
					}
				}
			}
		}
	}
	return true
}

main :: proc() {
	model := q.Model(State) {
		selector = "op",
		actions = {"init" = act_init, "upsert" = act_upsert, "remove" = act_remove, "rebuild" = act_rebuild, "read" = act_read},
		matches = matches,
	}
	defer delete(model.actions)
	if len(os.args) < 2 {
		os.exit(2)
	}
	for path in os.args[1:] {
		state: State
		ok := q.replay(model, &state, path)
		if state.ix != nil {
			search.close(state.ix)
		}
		if !ok {
			os.exit(1)
		}
		free_all(context.temp_allocator)
	}
	fmt.println("Replayed", len(os.args) - 1, "traces against a fresh memory index each")
}
