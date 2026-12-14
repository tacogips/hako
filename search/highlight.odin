package search

// Counted highlight spans. Offsets are absolute half-open byte offsets into the chosen
// original field, always on UTF-8 scalar boundaries.

import "core:mem"
import "core:slice"
import "core:unicode/utf8"

@(private)
Range :: [2]int // rune indices, half-open

@(private)
context_width :: proc(kind: Kind) -> int {
	return 60 if kind == .Document else 40
}

@(private)
field_text :: proc(rec: Record, f: Field) -> string {
	switch f {
	case .Title:
		return rec.title
	case .Body:
		return rec.body
	case .Tags:
		return rec.tags
	case .Context:
		return rec.context_text
	}
	return ""
}

// Non-overlapping, leftmost occurrences of needle in hay as rune ranges.
@(private)
find_all :: proc(hay, needle: []rune, out: ^[dynamic]Range) {
	if len(needle) == 0 {
		return
	}
	i := 0
	for i + len(needle) <= len(hay) {
		at := index_runes(hay[i:], needle)
		if at < 0 {
			return
		}
		append(out, Range{i + at, i + at + len(needle)})
		i += at + len(needle)
	}
}

@(private)
range_less :: proc(a, b: Range) -> bool {
	if a[0] != b[0] {
		return a[0] < b[0]
	}
	return a[1] < b[1]
}

// Sorts and merges touching or overlapping ranges.
@(private)
merge_ranges :: proc(ranges: [dynamic]Range) -> [dynamic]Range {
	slice.sort_by(ranges[:], range_less)
	merged := make([dynamic]Range)
	for r in ranges {
		n := len(merged)
		if n > 0 && r[0] <= merged[n - 1][1] {
			if r[1] > merged[n - 1][1] {
				merged[n - 1][1] = r[1]
			}
		} else {
			append(&merged, r)
		}
	}
	return merged
}

// Computes the chosen field, the match count over the entire field, and the clipped
// window runs. Scratch memory comes from context.allocator at call time; the returned
// spans use out. The record must hold valid UTF-8.
@(private)
build_highlight :: proc(
	rec: Record,
	p: Parsed,
	out: mem.Allocator,
) -> (
	field: Field,
	count: int,
	spans: []Span,
	err: Error,
) {
	width := context_width(rec.key.kind)
	order := [4]Field{.Body, .Title, .Tags, .Context}
	for f in order {
		text := field_text(rec, f)
		if len(text) == 0 {
			continue
		}
		hay := fold_runes(text)
		ranges := make([dynamic]Range)
		find_all(hay, p.whole, &ranges)
		if len(ranges) == 0 {
			loose := make([dynamic]Range)
			for t in p.terms {
				find_all(hay, t.folded, &loose)
			}
			ranges = merge_ranges(loose)
		}
		if len(ranges) == 0 {
			continue
		}
		offs := rune_offsets(text)
		window, werr := window_spans(ranges[:], offs, len(hay), width, out)
		if werr != .None {
			return f, 0, nil, werr
		}
		return f, len(ranges), window, .None
	}

	// Tokenization matched without a literal: unmarked leading window, no count.
	chosen := Field.Body
	for f in order {
		if len(field_text(rec, f)) > 0 {
			chosen = f
			break
		}
	}
	text := field_text(rec, chosen)
	if len(text) == 0 {
		return chosen, 0, nil, .None
	}
	offs := rune_offsets(text)
	n := len(offs) - 1
	end := min(n, 2 * width)
	lead, merr := make([]Span, 1, out)
	if merr != nil {
		return chosen, 0, nil, .Allocation
	}
	lead[0] = Span{0, offs[end], false}
	return chosen, 0, lead, .None
}

// Byte offset of each scalar plus a final entry for len(text).
@(private)
rune_offsets :: proc(text: string) -> []int {
	offs := make([]int, utf8.rune_count_in_string(text) + 1)
	k := 0
	for _, i in text {
		offs[k] = i
		k += 1
	}
	offs[k] = len(text)
	return offs
}

// Window of `width` scalars on each side of the first match, saturating at the field
// bounds. Matches clipped to the window alternate with plain runs; both are nonempty.
@(private)
window_spans :: proc(
	ranges: []Range,
	offs: []int,
	n: int,
	width: int,
	out: mem.Allocator,
) -> (
	spans: []Span,
	err: Error,
) {
	first := ranges[0]
	lo := max(0, first[0] - width)
	hi := min(n, first[1] + width)
	list := make([dynamic]Span, out)
	cursor := lo
	for r in ranges {
		if r[1] <= lo {
			continue
		}
		if r[0] >= hi {
			break
		}
		s := max(r[0], lo)
		e := min(r[1], hi)
		if s > cursor {
			append(&list, Span{offs[cursor], offs[s], false})
		}
		append(&list, Span{offs[s], offs[e], true})
		cursor = e
	}
	if cursor < hi {
		append(&list, Span{offs[cursor], offs[hi], false})
	}
	if len(list) == 0 {
		delete(list)
		return nil, .None
	}
	// Shrink to an exact slice so free_hits can release it with delete.
	exact, merr := make([]Span, len(list), out)
	if merr != nil {
		delete(list)
		return nil, .Allocation
	}
	copy(exact, list[:])
	delete(list)
	return exact, .None
}
