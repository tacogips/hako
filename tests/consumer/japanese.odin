package main

import "core:fmt"
import "core:os"
import "hako:search"

// The query is internal to one Japanese token. Verify byte ranges after a
// supplementary character, and never rely on scores from a different corpus.
PREFIX :: "🍵本棚の"
BODY :: PREFIX + "検索語一覧"

check_partition :: proc(index: ^search.Index, scope: string, kind: search.Kind, expected: string) {
	for needle in ([]string{"検", "検索", "検索語"}) {
		hits, err := search.query(index, {scope = scope, kind = kind, text = needle, limit = 2})
		assert(err == .None)
		defer search.free_hits(hits)
		if expected == "" {
			assert(len(hits) == 0)
			continue
		}
		assert(len(hits) == 1)
		h := hits[0]
		assert(h.record.key == search.Key{scope, kind, expected})
		assert(h.record.body == BODY && h.record.metadata == "付記")
		assert(h.stage == .Substring && h.field == .Body && h.coverage == 1)
		assert(h.match_count == 1)
		matched := 0
		for span in h.spans {
			if span.is_match {
				assert(span.start == len(PREFIX) && span.end == len(PREFIX) + len(needle))
				assert(h.record.body[span.start:span.end] == needle)
				matched += 1
			}
		}
		assert(matched == 1)
	}
}

check_matrix :: proc(index: ^search.Index, expected: string) {
	check_partition(index, "棚", .Document, expected)
	check_partition(index, "棚/別", .Document, "a")
	check_partition(index, "棚", .Message, "a")
}

// Each call runs in a new process. Check the state left by the previous one
// before making a change, then check visibility on the same open handle.
japanese :: proc(path, action: string) {
	assert(os.exists(path) == (action != "seed"))
	index, err := search.open_file(path)
	assert(err == .None)
	defer {
		close_err := search.close(index)
		assert(close_err == .None)
	}
	row := search.Record{key = {"棚", .Document, "a"}, body = BODY, metadata = "付記"}
	other := row
	other.key.scope = "棚/別"
	fresh := row
	fresh.key.id = "b"
	switch action {
	case "seed":
		for entry in ([]search.Record{row, other, {key = {"棚", .Message, "a"}, body = BODY, metadata = "付記"}}) {
			err = search.upsert(index, entry)
			assert(err == .None)
		}
		check_matrix(index, "a")
	case "replace":
		check_matrix(index, "a")
		row.body = "差し替え"
		err = search.upsert(index, row)
		assert(err == .None)
		check_matrix(index, "")
		check(index, "差し替え", "棚", "a")
	case "rebuild":
		check_matrix(index, "")
		check(index, "差し替え", "棚", "a")
		err = search.rebuild(index, "棚", .Document, []search.Record{fresh})
		assert(err == .None)
		check(index, "差し替え", "棚", "")
		check_matrix(index, "b")
	case "reject":
		check_matrix(index, "b")
		for invalid in ([]search.Record{row, other}) {
			err = search.rebuild(index, "棚", .Document, []search.Record{row, invalid})
			assert(err == .Invalid)
			check_matrix(index, "b")
		}
	case "delete":
		check_matrix(index, "b")
		err = search.remove(index, fresh.key)
		assert(err == .None)
		check_matrix(index, "")
	case "reopen":
		check_matrix(index, "")
	case:
		panic("unknown Japanese persistence operation")
	}
	fmt.println("Japanese search and isolation passed", action)
}
