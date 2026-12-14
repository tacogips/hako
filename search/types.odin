// Package search is Hako's embedded SQLite FTS5 search engine for Odin.
//
// See search/design.md for the contract and search/implementation.md for what is built.
// Inputs are borrowed for the duration of a call. Outputs are deep copies allocated with
// the caller's context.allocator and released with free_record and free_hits.
package search

Kind :: enum {
	Document,
	Page,
	Message,
}

Key :: struct {
	scope: string,
	kind:  Kind,
	id:    string,
}

Record :: struct {
	key:                                                 Key,
	page:                                                u32,
	title, body, tags, context_text, metadata: string,
}

Query :: struct {
	scope:       string,
	kind:        Kind,
	text:        string,
	filter_page: bool,
	page:        u32,
	relaxed:     bool,
	limit:       int,
}

Stage :: enum {
	Strict,
	Relaxed,
	Substring,
}

Field :: enum {
	Title,
	Body,
	Tags,
	Context,
}

// Half-open byte range into the chosen original field text.
Span :: struct {
	start, end: int,
	is_match:   bool,
}

Hit :: struct {
	record:                Record,
	stage:                 Stage,
	score, coverage:       f64,
	field:                 Field,
	match_count:           int,
	spans:                 []Span,
}

Error :: enum {
	None,
	Invalid,
	Incompatible,
	Closed,
	Storage,
	Allocation,
}
