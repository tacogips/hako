package search

// Thin, checked wrappers over the pinned SQLite archive built by `mise run build:sqlite`.
// Every statement uses bound parameters. Text is passed with an explicit byte length and
// SQLITE_TRANSIENT, and column bytes are copied before the statement moves on.
//
// Nothing in this file is exported: the C ABI declarations and result codes are internal.

import "core:c"
import "core:mem"
import "core:strings"

foreign import sqlite "../.raven/libhako_sqlite.a"

@(private)
SQLITE_OK :: 0
@(private)
SQLITE_ERROR :: 1
@(private)
SQLITE_NOMEM :: 7
@(private)
SQLITE_CORRUPT :: 11
@(private)
SQLITE_TOOBIG :: 18
@(private)
SQLITE_RANGE :: 25
@(private)
SQLITE_NOTADB :: 26
@(private)
SQLITE_ROW :: 100
@(private)
SQLITE_DONE :: 101
@(private)
SQLITE_NULL :: 5

@(private)
SQLITE_OPEN_READONLY :: 0x00000001
@(private)
SQLITE_OPEN_READWRITE :: 0x00000002
@(private)
SQLITE_OPEN_CREATE :: 0x00000004
@(private)
SQLITE_OPEN_FULLMUTEX :: 0x00010000

// sqlite3_limit selector for the longest string or blob.
@(private)
SQLITE_LIMIT_LENGTH :: 0

// Largest text value accepted anywhere. SQLite's default limit is 1e9 bytes.
@(private)
MAX_TEXT_BYTES :: 1_000_000_000

@(default_calling_convention = "c")
foreign sqlite {
	@(private)
	sqlite3_open_v2 :: proc(filename: cstring, db: ^rawptr, flags: c.int, vfs: cstring) -> c.int ---
	@(private)
	sqlite3_close_v2 :: proc(db: rawptr) -> c.int ---
	@(private)
	sqlite3_exec :: proc(db: rawptr, sql: cstring, callback: rawptr, arg: rawptr, errmsg: ^cstring) -> c.int ---
	@(private)
	sqlite3_prepare_v2 :: proc(db: rawptr, sql: cstring, nbyte: c.int, stmt: ^rawptr, tail: ^cstring) -> c.int ---
	@(private)
	sqlite3_step :: proc(stmt: rawptr) -> c.int ---
	@(private)
	sqlite3_finalize :: proc(stmt: rawptr) -> c.int ---
	@(private)
	sqlite3_bind_text :: proc(stmt: rawptr, index: c.int, text: [^]u8, nbyte: c.int, destructor: uintptr) -> c.int ---
	@(private)
	sqlite3_bind_int64 :: proc(stmt: rawptr, index: c.int, value: i64) -> c.int ---
	@(private)
	sqlite3_column_int64 :: proc(stmt: rawptr, index: c.int) -> i64 ---
	@(private)
	sqlite3_column_double :: proc(stmt: rawptr, index: c.int) -> f64 ---
	@(private)
	sqlite3_column_text :: proc(stmt: rawptr, index: c.int) -> [^]u8 ---
	@(private)
	sqlite3_column_bytes :: proc(stmt: rawptr, index: c.int) -> c.int ---
	@(private)
	sqlite3_column_type :: proc(stmt: rawptr, index: c.int) -> c.int ---
	@(private)
	sqlite3_busy_timeout :: proc(db: rawptr, ms: c.int) -> c.int ---
	@(private)
	sqlite3_get_autocommit :: proc(db: rawptr) -> c.int ---
	@(private)
	sqlite3_last_insert_rowid :: proc(db: rawptr) -> i64 ---
	@(private)
	sqlite3_limit :: proc(db: rawptr, id: c.int, new_value: c.int) -> c.int ---
}

// Backing storage so that empty text is bound as an empty string and never as NULL.
@(private)
EMPTY_BYTES: [1]u8

// General result mapping for prepare, step, finalize and exec.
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

// Result mapping for binding. Running out of memory is an allocation failure, a value over
// the connection's length limit is the caller's invalid input, and anything else (such as
// a parameter index out of range) is an internal storage fault.
@(private)
bind_rc :: proc(rc: c.int) -> Error {
	switch rc {
	case SQLITE_OK:
		return .None
	case SQLITE_NOMEM:
		return .Allocation
	case SQLITE_TOOBIG:
		return .Invalid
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
bind_text :: proc(st: Stmt, index: int, s: string) -> Error {
	if len(s) > MAX_TEXT_BYTES {
		return .Invalid
	}
	data: [^]u8 = raw_data(s)
	if len(s) == 0 {
		data = raw_data(EMPTY_BYTES[:])
	}
	transient := ~uintptr(0)
	return bind_rc(sqlite3_bind_text(st.h, c.int(index), data, c.int(len(s)), transient))
}

@(private)
bind_i64 :: proc(st: Stmt, index: int, v: i64) -> Error {
	return bind_rc(sqlite3_bind_int64(st.h, c.int(index), v))
}

@(private)
Arg :: union {
	i64,
	string,
}

@(private)
bind_all :: proc(st: Stmt, args: []Arg) -> Error {
	for a, i in args {
		err := Error.None
		switch v in a {
		case i64:
			err = bind_i64(st, i + 1, v)
		case string:
			err = bind_text(st, i + 1, v)
		case:
			err = .Invalid
		}
		if err != .None {
			return err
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
