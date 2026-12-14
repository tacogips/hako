package search

// A small insertion-ordered hash table keyed by record id, used only for per-query scratch.
//
// Built-in maps hide allocation failure inside their assignment operator. This table
// reports every growth failure as Allocation and keeps its entries and its index
// consistent when a step fails, so a failed insert never leaves a half-registered key.
// All storage comes from context.allocator, which query sets to its scratch arena.

@(private)
Slot :: struct {
	key:   string, // owned by the table's allocator
	page:  u32,
	whole: bool,
	count: int,
	rr:    f64,
}

@(private)
Slot_Table :: struct {
	entries: [dynamic]Slot,
	// Open addressing over entries: -1 is empty, otherwise an entry index. The length is
	// zero or a power of two and at most half full, so a probe always meets an empty slot.
	index:   []int,
}

@(private)
hash_id :: proc(s: string) -> u64 {
	h := u64(14695981039346656037)
	for i in 0 ..< len(s) {
		h ~= u64(s[i])
		h *= 1099511628211
	}
	return h
}

// Entry index for key, or -1.
@(private)
table_find :: proc(t: ^Slot_Table, key: string) -> int {
	if len(t.index) == 0 {
		return -1
	}
	mask := u64(len(t.index) - 1)
	at := hash_id(key) & mask
	for {
		e := t.index[at]
		if e < 0 {
			return -1
		}
		if t.entries[e].key == key {
			return e
		}
		at = (at + 1) & mask
	}
}

@(private)
table_place :: proc(index: []int, key: string, entry: int) {
	mask := u64(len(index) - 1)
	at := hash_id(key) & mask
	for index[at] >= 0 {
		at = (at + 1) & mask
	}
	index[at] = entry
}

@(private)
table_grow :: proc(t: ^Slot_Table) -> Error {
	size := 16 if len(t.index) == 0 else len(t.index) * 2
	fresh, merr := make([]int, size)
	if merr != nil {
		return .Allocation
	}
	for i in 0 ..< len(fresh) {
		fresh[i] = -1
	}
	for e, i in t.entries {
		table_place(fresh, e.key, i)
	}
	t.index = fresh
	return .None
}

// Adds a key known to be absent and returns its entry index. The old index array is left
// to the scratch allocator. On failure the table is exactly as it was before the call.
@(private)
table_add :: proc(t: ^Slot_Table, s: Slot) -> (at: int, err: Error) {
	if (len(t.entries) + 1) * 2 > len(t.index) {
		if gerr := table_grow(t); gerr != .None {
			return -1, gerr
		}
	}
	if _, aerr := append(&t.entries, s); aerr != nil {
		return -1, .Allocation
	}
	at = len(t.entries) - 1
	table_place(t.index, s.key, at)
	return at, .None
}
