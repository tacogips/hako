package main

import "core:fmt"
import "hako:search"

main :: proc() {
    index, err := search.open_memory()
    assert(err == .None)
    defer {
        close_err := search.close(index)
        assert(close_err == .None)
    }

    for scope in ([]string{"notes", "other"}) {
        row := search.Record{
            key = {scope = scope, kind = .Document, id = "1"},
            title = "索引",
            body = "日本語の全文検索を試す",
        }
        err = search.upsert(index, row)
        assert(err == .None)
    }

    for text in ([]string{"日本語", "検索", "語"}) {
        hits, query_err := search.query(index, {
            scope = "notes", kind = .Document, text = text, limit = 10,
        })
        assert(query_err == .None)
        defer search.free_hits(hits)
        assert(len(hits) == 1 && hits[0].record.key.scope == "notes")
        fmt.println(text, hits[0].record.title, hits[0].record.body)
    }
}
