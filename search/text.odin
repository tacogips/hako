package search

// Text rules shared by validation, the FTS5 expression builder and highlighting.

import "core:slice"
import "core:strconv"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"

// Well-formed UTF-8, no NUL, representable length.
@(private)
valid_text :: proc(s: string) -> bool {
	if len(s) > MAX_TEXT_BYTES {
		return false
	}
	for i in 0 ..< len(s) {
		if s[i] == 0 {
			return false
		}
	}
	return utf8.valid_string(s)
}

@(private)
is_blank :: proc(s: string) -> bool {
	for r in s {
		if !unicode.is_space(r) {
			return false
		}
	}
	return true
}

// Identity components must be valid, nonempty and not whitespace only.
@(private)
valid_ident :: proc(s: string) -> bool {
	return valid_text(s) && !is_blank(s)
}

@(private)
valid_kind :: proc(k: Kind) -> bool {
	switch k {
	case .Document, .Page, .Message:
		return true
	}
	return false
}

@(private)
page_id_matches :: proc(id: string, page: u32) -> bool {
	buf: [24]u8
	decimal, ok := strconv.write_int(buf[:], i64(page), 10)
	return ok && id == decimal
}

@(private)
has_non_ascii :: proc(s: string) -> bool {
	for i in 0 ..< len(s) {
		if s[i] >= 0x80 {
			return true
		}
	}
	return false
}

// One-to-one Unicode lowercase: a scalar is replaced by exactly one scalar.
@(private)
fold_rune :: proc(r: rune) -> rune {
	return unicode.to_lower(r)
}

@(private)
fold_runes :: proc(s: string) -> []rune {
	out := make([]rune, utf8.rune_count_in_string(s))
	k := 0
	for r in s {
		out[k] = fold_rune(r)
		k += 1
	}
	return out
}

@(private)
fold_into :: proc(buf: ^[dynamic]rune, s: string) {
	clear(buf)
	for r in s {
		append(buf, fold_rune(r))
	}
}

// First index of needle within hay, or -1. A needle must not be empty.
@(private)
index_runes :: proc(hay, needle: []rune) -> int {
	n, m := len(hay), len(needle)
	if m == 0 || m > n {
		return -1
	}
	for i in 0 ..= n - m {
		if hay[i] != needle[0] {
			continue
		}
		matched := true
		for j in 1 ..< m {
			if hay[i + j] != needle[j] {
				matched = false
				break
			}
		}
		if matched {
			return i
		}
	}
	return -1
}

// A term can take part in a word MATCH only if unicode61 would produce a token from it.
// Letters and decimal digits always do. Other token classes are routed to the literal
// substring path instead of being dropped from an AND.
@(private)
term_has_tokens :: proc(folded: []rune) -> bool {
	for r in folded {
		if unicode.is_letter(r) || unicode.is_digit(r) || (r >= 0xE000 && r <= 0xF8FF) {
			return true
		}
	}
	return false
}

@(private)
Term :: struct {
	text:   string, // first spelling, a slice of the trimmed query
	folded: []rune,
	usable: bool,
}

@(private)
Parsed :: struct {
	trimmed:    string,
	whole:      []rune,
	terms:      []Term,
	non_ascii:  bool,
	all_usable: bool,
}

// Trims Unicode whitespace, splits on whitespace and keeps the first spelling of each
// distinct case-insensitive term. Allocates from context.allocator (a scratch arena).
@(private)
parse_query :: proc(text: string) -> Parsed {
	first, last := -1, 0
	for r, i in text {
		if !unicode.is_space(r) {
			if first < 0 {
				first = i
			}
			last = i + utf8.rune_size(r)
		}
	}
	if first < 0 {
		return Parsed{}
	}
	trimmed := text[first:last]
	terms := make([dynamic]Term)
	start := -1
	for r, i in trimmed {
		if unicode.is_space(r) {
			if start >= 0 {
				add_term(&terms, trimmed[start:i])
				start = -1
			}
		} else if start < 0 {
			start = i
		}
	}
	if start >= 0 {
		add_term(&terms, trimmed[start:])
	}
	all_usable := true
	for t in terms {
		if !t.usable {
			all_usable = false
		}
	}
	return Parsed {
		trimmed = trimmed,
		whole = fold_runes(trimmed),
		terms = terms[:],
		non_ascii = has_non_ascii(trimmed),
		all_usable = all_usable,
	}
}

// SQLite ext/fts5/fts5Int.h truncates longer tokens. Route them through
// verified literal matching to avoid treating a shared prefix as equality.
@(private)
FTS5_TOKEN_BYTES :: 32768

@(private)
add_term :: proc(terms: ^[dynamic]Term, text: string) {
	folded := fold_runes(text)
	for t in terms {
		if slice.equal(t.folded, folded) {
			return
		}
	}
	append(terms, Term{text = text, folded = folded, usable = len(text) < FTS5_TOKEN_BYTES && term_has_tokens(folded)})
}

// A literal FTS5 phrase: surrounded by double quotes with each internal quote doubled.
@(private)
fts_phrase :: proc(term: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_byte(&b, '"')
	for i in 0 ..< len(term) {
		ch := term[i]
		if ch == '"' {
			strings.write_byte(&b, '"')
		}
		strings.write_byte(&b, ch)
	}
	strings.write_byte(&b, '"')
	return strings.to_string(b)
}

// Quoted phrases joined by AND. Only this builder emits operators.
@(private)
fts_and :: proc(terms: []Term, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	for t, i in terms {
		if i > 0 {
			strings.write_string(&b, " AND ")
		}
		p := fts_phrase(t.text, allocator)
		strings.write_string(&b, p)
		delete(p, allocator)
	}
	return strings.to_string(b)
}

// Tie order inside every ranked list: numeric page for pages, then binary id.
@(private)
Cand :: struct {
	id:         string,
	page:       u32,
	order_page: u32,
	stage:      Stage,
	score:      f64,
	coverage:   f64,
}

@(private)
tie_less :: proc(a, b: Cand) -> bool {
	if a.order_page != b.order_page {
		return a.order_page < b.order_page
	}
	return strings.compare(a.id, b.id) < 0
}
