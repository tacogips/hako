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
KINDS := [2]string{"page", "message"}
WORDS := [3]string{"old", "new", "mid"}
PROBES := [3]int{-1, 0, 1}

ids_for :: proc(kind: string) -> [2]string {
	if kind == "page" {
		return {"0", "1"}
	}
	return {"m1", "m2"}
}

kind_of :: proc(name: string) -> (search.Kind, bool) {
	switch name {
	case "page":
		return .Page, true
	case "message":
		return .Message, true
	}
	return .Document, false
}

// The record the model stands for: the word is both title and body.
record_for :: proc(scope, kind_name, id: string, page: int, word: string) -> (search.Record, bool) {
	kind, ok := kind_of(kind_name)
	if !ok || page < 0 {
		return {}, false
	}
	return search.Record {
			key = search.Key{scope, kind, id},
			page = u32(page),
			title = word,
			body = word,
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
					       got.body == want.word &&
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
					want, built := expected_ids(posts, scope, kind_name, word, probe)
					if !built {
						fmt.eprintln("malformed expected posting")
						return false
					}
					request := search.Query {
						scope       = scope,
						kind        = kind,
						text        = word,
						filter_page = probe >= 0,
						page        = u32(max(probe, 0)),
						limit       = 100,
					}
					hits, err := search.query(p.ix, request)
					if err != .None {
						fmt.eprintln("query failed:", err)
						return false
					}
					actual := make([dynamic]string, context.temp_allocator)
					for hit in hits {
						append(&actual, hit.record.key.id)
					}
					defer search.free_hits(hits)
					slice.sort(actual[:])
					if !slice.equal(actual[:], want) {
						fmt.eprintfln(
							"query scope=%s kind=%s word=%s page=%d: expected [%s] actual [%s]",
							scope,
							kind_name,
							word,
							probe,
							join(want),
							join(actual[:]),
						)
						return false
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
