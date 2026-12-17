package main

import "core:fmt"
import "core:os"
import "hako:search"

check :: proc(index: ^search.Index, text, scope, expected_id: string) {
	hits, err := search.query(index, {
		scope = scope, kind = .Document, text = text, limit = 10,
	})
	assert(err == .None)
	defer search.free_hits(hits)
	if expected_id == "" {
		assert(len(hits) == 0)
		return
	}
	assert(len(hits) == 1)
	hit := hits[0]
	assert(hit.record.key.scope == scope && hit.record.key.id == expected_id)
	assert(hit.record.metadata == "付記" && hit.match_count > 0)
}

main :: proc() {
	if len(os.args) == 3 {
		japanese(os.args[1], os.args[2])
		return
	}
	assert(len(os.args) == 2)
	path := os.args[1]
	assert(!os.exists(path))
	index, err := search.open_file(path)
	assert(err == .None)
	for scope in ([]string{"棚", "棚/別"}) {
		err = search.upsert(index, {
			key = {scope = scope, kind = .Document, id = "a"},
			body = "日本語の全文検索とOdin", metadata = "付記",
		})
		assert(err == .None)
	}
	err = search.close(index)
	assert(err == .None)

	index, err = search.open_file(path)
	assert(err == .None)
	defer {
		close_err := search.close(index)
		assert(close_err == .None)
	}
	for text in ([]string{"日本語", "本語の", "検索", "語", "odin"}) {
		check(index, text, "棚", "a")
	}
	key := search.Key{scope = "棚", kind = .Document, id = "a"}
	err = search.upsert(index, {key = key, body = "差し替え", metadata = "付記"})
	assert(err == .None)
	check(index, "日本語", "棚", "")
	check(index, "差し替え", "棚", "a")
	err = search.remove(index, key)
	assert(err == .None)
	check(index, "差し替え", "棚", "")
	check(index, "検索", "棚/別", "a")
	check(index, "日本語", "棚/別", "a")
	fmt.println("Reopen, Japanese and Latin search, replacement, deletion and scope isolation passed")
}
