package search

// Thin, checked wrappers over the pinned SQLite archive built by `mise run build:sqlite`.
// Every statement uses bound parameters. Text is passed with an explicit byte length and
// SQLITE_TRANSIENT, and column bytes are copied before the statement moves on.

import "core:c"
import "core:mem"
import "core:strings"

foreign import sqlite "../.raven/libhako_sqlite.a"

SQLITE_OK :: 0
SQLITE_ERROR :: 1
SQLITE_NOMEM :: 7
SQLITE_CORRUPT :: 11
SQLITE_NOTADB :: 26
SQLITE_ROW :: 100
SQLITE_DONE :: 101
SQLITE_NULL :: 5

SQLITE_OPEN_READONLY :: 0x00000001
SQLITE_OPEN_READWRITE :: 0x00000002
SQLITE_OPEN_CREATE :: 0x00000004
SQLITE_OPEN_FULLMUTEX :: 0x00010000

// Largest text value accepted anywhere. SQLite's default limit is 1e9 bytes.
MAX_TEXT_BYTES :: 1_000_000_000

@(default_calling_convention = "c")
foreign sqlite {
	sqlite3_open_v2 :: proc(filename: cstring, db: ^rawptr, flags: c.int, vfs: cstring) -> c.int ---
	sqlite3_close_v2 :: proc(db: rawptr) -> c.int ---
	sqlite3_exec :: proc(db: rawptr, sql: cstring, callback: rawptr, arg: rawptr, errmsg: ^cstring) -> c.int ---
	sqlite3_prepare_v2 :: proc(db: rawptr, sql: cstring, nbyte: c.int, stmt: ^rawptr, tail: ^cstring) -> c.int ---
	sqlite3_step :: proc(stmt: rawptr) -> c.int ---
	sqlite3_finalize :: proc(stmt: rawptr) -> c.int ---
	sqlite3_bind_text :: proc(stmt: rawptr, index: c.int, text: [^]u8, nbyte: c.int, destructor: uintptr) -> c.int ---
	sqlite3_bind_int64 :: proc(stmt: rawptr, index: c.int, value: i64) -> c.int ---
	sqlite3_column_int64 :: proc(stmt: rawptr, index: c.int) -> i64 ---
	sqlite3_column_double :: proc(stmt: rawptr, index: c.int) -> f64 ---
	sqlite3_column_text :: proc(stmt: rawptr, index: c.int) -> [^]u8 ---
	sqlite3_column_bytes :: proc(stmt: rawptr, index: c.int) -> c.int ---
	sqlite3_column_type :: proc(stmt: rawptr, index: c.int) -> c.int ---
	sqlite3_busy_timeout :: proc(db: rawptr, ms: c.int) -> c.int ---
	sqlite3_get_autocommit :: proc(db: rawptr) -> c.int ---
	sqlite3_last_insert_rowid :: proc(db: rawptr) -> i64 ---
}

// Backing storage so that empty text is bound as an empty string and never as NULL.
@(private)
EMPTY_BYTES: [1]u8

@(private)
rc_error :: proc(rc: c.int) -> Error {
	switch rc {
	case SQLITE_NOMEM:
		return .Allocation
	case SQLITE_NOTADB, SQLITE_CORRUPT:
		return .Incompatible
	}
	return .Storage
}

@(private)
exec_sql :: proc(db: rawptr, sql: cstring) -> Error {
	rc := sqlite3_exec(db, sql, nil, nil, nil)
	if rc != SQLITE_OK {
		return rc_error(rc)
	}
	return .None
}

@(private)
Stmt :: struct {
	h: rawptr,
}

@(private)
stmt_prepare :: proc(db: rawptr, sql: cstring) -> (st: Stmt, err: Error) {
	rc := sqlite3_prepare_v2(db, sql, -1, &st.h, nil)
	if rc != SQLITE_OK {
		// A failed prepare leaves no statement to finalize.
		return Stmt{}, rc_error(rc)
	}
	if st.h == nil {
		return Stmt{}, .Storage
	}
	return st, .None
}

// Finalizes exactly once. A nil handle is a no-op, so early exits stay simple.
@(private)
stmt_close :: proc(st: ^Stmt) -> Error {
	if st.h == nil {
		return .None
	}
	rc := sqlite3_finalize(st.h)
	st.h = nil
	if rc != SQLITE_OK {
		return rc_error(rc)
	}
	return .None
}

@(private)
bind_text :: proc(st: Stmt, index: int, s: string) -> bool {
	if len(s) > MAX_TEXT_BYTES {
		return false
	}
	data: [^]u8 = raw_data(s)
	if len(s) == 0 {
		data = raw_data(EMPTY_BYTES[:])
	}
	transient := ~uintptr(0)
	return sqlite3_bind_text(st.h, c.int(index), data, c.int(len(s)), transient) == SQLITE_OK
}

@(private)
bind_i64 :: proc(st: Stmt, index: int, v: i64) -> bool {
	return sqlite3_bind_int64(st.h, c.int(index), v) == SQLITE_OK
}

@(private)
Arg :: union {
	i64,
	string,
}

@(private)
bind_all :: proc(st: Stmt, args: []Arg) -> Error {
	for a, i in args {
		switch v in a {
		case i64:
			if !bind_i64(st, i + 1, v) {
				return .Storage
			}
		case string:
			if !bind_text(st, i + 1, v) {
				return .Storage
			}
		case:
			return .Invalid
		}
	}
	return .None
}

// Borrowed view of a text column. Valid only until the statement is stepped, reset or closed.
@(private)
col_view :: proc(st: Stmt, index: int) -> (s: string, err: Error) {
	p := sqlite3_column_text(st.h, c.int(index))
	n := int(sqlite3_column_bytes(st.h, c.int(index)))
	if p == nil {
		if n == 0 && sqlite3_column_type(st.h, c.int(index)) == SQLITE_NULL {
			return "", .None
		}
		return "", .Allocation
	}
	if n == 0 {
		return "", .None
	}
	return string(p[:n]), .None
}

// Owned copy of a text column.
@(private)
col_text :: proc(st: Stmt, index: int, allocator: mem.Allocator) -> (s: string, err: Error) {
	view, verr := col_view(st, index)
	if verr != .None {
		return "", verr
	}
	if len(view) == 0 {
		return "", .None
	}
	copied, cerr := strings.clone(view, allocator)
	if cerr != nil {
		return "", .Allocation
	}
	return copied, .None
}

@(private)
col_i64 :: proc(st: Stmt, index: int) -> i64 {
	return sqlite3_column_int64(st.h, c.int(index))
}

@(private)
col_f64 :: proc(st: Stmt, index: int) -> f64 {
	return sqlite3_column_double(st.h, c.int(index))
}
