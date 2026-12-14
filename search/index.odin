package search

// Index handles, file safety, schema, atomic mutations and keyed reads.

import "core:c"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"

@(private)
APPLICATION_ID :: 1212238671 // "HAKO"
@(private)
SCHEMA_VERSION :: 1

// Wait for a competing writer this long before reporting Storage.
@(private)
BUSY_TIMEOUT_MS :: 200

@(private)
SQL_RECORDS ::
	"CREATE TABLE records(" +
	"rowid INTEGER PRIMARY KEY, " +
	"scope TEXT NOT NULL, kind INTEGER NOT NULL CHECK(kind IN (0, 1, 2)), id TEXT NOT NULL, " +
	"page INTEGER NOT NULL CHECK(page >= 0 AND page <= 4294967295), " +
	"title TEXT NOT NULL, body TEXT NOT NULL, tags TEXT NOT NULL, " +
	"context_text TEXT NOT NULL, metadata TEXT NOT NULL, UNIQUE(scope, kind, id))"
@(private)
SQL_WORDS ::
	"CREATE VIRTUAL TABLE words USING fts5(title, body, tags, context_text, " +
	"tokenize = 'unicode61 remove_diacritics 0')"
@(private)
SQL_GRAMS ::
	"CREATE VIRTUAL TABLE grams USING fts5(title, body, tags, context_text, " +
	"tokenize = 'trigram')"

// Opaque to callers. All fields are private to the package.
Index :: struct {
	db:          rawptr,
	allocator:   mem.Allocator,
	mu:          sync.Mutex,
	retired:     bool,
	// Test hook: fail the write statement after this many succeed. Negative disables it.
	fault_after: int,
	writes:      int,
	// Test hook: runs inside query right after its read transaction begins. Nil in use.
	after_begin: proc(db: rawptr),
	// Test hook: wraps the per-query scratch allocator so every scratch request can be
	// failed on demand. Nil in use.
	wrap_scratch: proc(inner: mem.Allocator, user: rawptr) -> mem.Allocator,
	wrap_user:    rawptr,
}

open_memory :: proc() -> (^Index, Error) {
	db: rawptr
	rc := sqlite3_open_v2(":memory:", &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
	if rc != SQLITE_OK {
		if db != nil {
			sqlite3_close_v2(db)
		}
		return nil, rc_error(rc)
	}
	if err := configure(db); err != .None {
		sqlite3_close_v2(db)
		return nil, err
	}
	if err := init_schema(db); err != .None {
		sqlite3_close_v2(db)
		return nil, err
	}
	handle, herr := wrap_handle(db)
	if herr != .None {
		// The connection has no owner yet, so it must not outlive a failed allocation.
		sqlite3_close_v2(db)
		return nil, herr
	}
	return handle, .None
}

// Opens or creates a Hako index at an explicit local path. A new file is created
// exclusively and initialized. An existing file must already be a compatible Hako index
// and is never truncated, replaced or deleted.
open_file :: proc(path: string) -> (^Index, Error) {
	if !valid_text(path) || is_blank(path) || len(path) > 4096 {
		return nil, .Invalid
	}
	if strings.has_prefix(path, ":") || looks_like_uri(path) {
		return nil, .Invalid
	}
	cpath, cerr := strings.clone_to_cstring(path)
	if cerr != nil {
		return nil, .Allocation
	}
	defer delete(cpath)
	if is_symlink(cpath) {
		return nil, .Invalid
	}

	created := false
	if !os.exists(path) {
		file, oerr := os.open(path, {.Write, .Create, .Excl})
		if oerr != nil {
			return nil, .Storage
		}
		if os.close(file) != nil {
			os.remove(path)
			return nil, .Storage
		}
		created = true
	} else {
		if !os.is_file(path) {
			return nil, .Invalid
		}
		// Check read-only before any writable use.
		if err := check_existing(cpath); err != .None {
			return nil, err
		}
	}

	db: rawptr
	rc := sqlite3_open_v2(cpath, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil)
	if rc != SQLITE_OK {
		if db != nil {
			sqlite3_close_v2(db)
		}
		if created {
			os.remove(path)
		}
		return nil, rc_error(rc)
	}
	err := configure(db)
	if err == .None {
		if created {
			err = init_schema(db)
		} else {
			err = recheck_schema(db)
		}
	}
	if err != .None {
		sqlite3_close_v2(db)
		if created {
			os.remove(path)
		}
		return nil, err
	}
	handle, herr := wrap_handle(db)
	if herr != .None {
		sqlite3_close_v2(db)
		if created {
			os.remove(path)
		}
		return nil, herr
	}
	return handle, .None
}

// Rejects `file:` URIs in any letter case. Paths are never interpreted as URIs.
@(private)
looks_like_uri :: proc(path: string) -> bool {
	if len(path) < 5 {
		return false
	}
	prefix := "file:"
	for i in 0 ..< 5 {
		ch := path[i]
		if ch >= 'A' && ch <= 'Z' {
			ch += 'a' - 'A'
		}
		if ch != prefix[i] {
			return false
		}
	}
	return true
}

@(private)
wrap_handle :: proc(db: rawptr) -> (^Index, Error) {
	ix, merr := new(Index)
	if merr != nil {
		return nil, .Allocation
	}
	ix.db = db
	ix.allocator = context.allocator
	ix.fault_after = -1
	return ix, .None
}

// Releases the handle. The pointer must not be used afterwards.
close :: proc(index: ^Index) -> Error {
	if index == nil {
		return .Closed
	}
	allocator := index.allocator
	sync.mutex_lock(&index.mu)
	result := Error.None
	if index.db == nil {
		result = .Closed
	} else {
		if sqlite3_close_v2(index.db) != SQLITE_OK {
			result = .Storage
		}
		index.db = nil
	}
	sync.mutex_unlock(&index.mu)
	free(index, allocator)
	return result
}

@(private)
configure :: proc(db: rawptr) -> Error {
	if sqlite3_busy_timeout(db, BUSY_TIMEOUT_MS) != SQLITE_OK {
		return .Storage
	}
	// Temporary storage never touches the filesystem.
	return exec_sql(db, "PRAGMA temp_store = MEMORY")
}

@(private)
init_schema :: proc(db: rawptr) -> Error {
	if err := exec_sql(db, "BEGIN IMMEDIATE"); err != .None {
		return err
	}
	err := exec_sql(db, SQL_RECORDS)
	if err == .None {
		err = exec_sql(db, SQL_WORDS)
	}
	if err == .None {
		err = exec_sql(db, SQL_GRAMS)
	}
	if err == .None {
		err = exec_sql(db, "PRAGMA application_id = 1212238671")
	}
	if err == .None {
		err = exec_sql(db, "PRAGMA user_version = 1")
	}
	if err == .None {
		err = verify_schema(db)
	}
	if err == .None {
		err = exec_sql(db, "COMMIT")
	}
	if err != .None && sqlite3_get_autocommit(db) == 0 {
		exec_sql(db, "ROLLBACK")
	}
	return err
}

// Re-verifies an existing file under the write lock.
@(private)
recheck_schema :: proc(db: rawptr) -> Error {
	if err := exec_sql(db, "BEGIN IMMEDIATE"); err != .None {
		return err
	}
	err := verify_schema(db)
	if err == .None {
		err = exec_sql(db, "COMMIT")
	}
	if err != .None && sqlite3_get_autocommit(db) == 0 {
		exec_sql(db, "ROLLBACK")
	}
	return err
}

@(private)
check_existing :: proc(cpath: cstring) -> Error {
	db: rawptr
	rc := sqlite3_open_v2(cpath, &db, SQLITE_OPEN_READONLY, nil)
	if rc != SQLITE_OK {
		if db != nil {
			sqlite3_close_v2(db)
		}
		return rc_error(rc)
	}
	// A writer that briefly holds a lock must not make a valid index look unreadable.
	err := Error.None
	if sqlite3_busy_timeout(db, BUSY_TIMEOUT_MS) != SQLITE_OK {
		err = .Storage
	} else {
		err = verify_schema(db)
	}
	if sqlite3_close_v2(db) != SQLITE_OK && err == .None {
		err = .Storage
	}
	return err
}

// Hako application id, supported user_version and the exact table definitions.
@(private)
verify_schema :: proc(db: rawptr) -> Error {
	app, err := pragma_int(db, "PRAGMA application_id")
	if err != .None {
		return err
	}
	if app != APPLICATION_ID {
		return .Incompatible
	}
	version: i64
	version, err = pragma_int(db, "PRAGMA user_version")
	if err != .None {
		return err
	}
	if version != SCHEMA_VERSION {
		return .Incompatible
	}
	err = expect_definition(db, "records", SQL_RECORDS)
	if err == .None {
		err = expect_definition(db, "words", SQL_WORDS)
	}
	if err == .None {
		err = expect_definition(db, "grams", SQL_GRAMS)
	}
	return err
}

@(private)
pragma_int :: proc(db: rawptr, sql: cstring) -> (v: i64, err: Error) {
	st, perr := stmt_prepare(db, sql)
	if perr != .None {
		return 0, perr
	}
	rc := sqlite3_step(st.h)
	switch rc {
	case SQLITE_ROW:
		v = col_i64(st, 0)
	case:
		err = rc_error(rc)
	}
	ferr := stmt_close(&st)
	if err == .None {
		err = ferr
	}
	return v, err
}

@(private)
expect_definition :: proc(db: rawptr, name: string, expected: string) -> Error {
	// Only a table counts. A trigger or index that shares the name must not stand in for it.
	st, perr := stmt_prepare(db, "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = ?1")
	if perr != .None {
		return perr
	}
	err := bind_text(st, 1, name)
	if err == .None {
		rc := sqlite3_step(st.h)
		switch rc {
		case SQLITE_ROW:
			sql, serr := col_view(st, 0)
			if serr != .None {
				err = serr
			} else if sql != expected {
				err = .Incompatible
			}
		case SQLITE_DONE:
			err = .Incompatible
		case:
			err = rc_error(rc)
		}
	}
	ferr := stmt_close(&st)
	if err == .None {
		err = ferr
	}
	return err
}

// readlink succeeds only for a symbolic link.
@(private)
is_symlink :: proc(path: cstring) -> bool {
	buf: [8]u8
	return readlink(path, raw_data(buf[:]), len(buf)) >= 0
}

foreign import libc "system:c"

@(default_calling_convention = "c")
foreign libc {
	@(private)
	readlink :: proc(path: cstring, buf: [^]u8, size: c.size_t) -> c.ssize_t ---
}

// --- transactions ---------------------------------------------------------------

@(private)
usable :: proc(ix: ^Index) -> bool {
	return ix != nil && ix.db != nil && !ix.retired
}

@(private)
begin_write :: proc(ix: ^Index) -> Error {
	ix.writes = 0
	return exec_sql(ix.db, "BEGIN IMMEDIATE")
}

// Commits on success. Rolls back any active transaction on failure, including after a
// failed COMMIT. If rollback itself fails the handle is retired until close.
@(private)
end_txn :: proc(ix: ^Index, err: Error) -> Error {
	result := err
	if result == .None {
		result = exec_sql(ix.db, "COMMIT")
	}
	if result != .None && sqlite3_get_autocommit(ix.db) == 0 {
		if exec_sql(ix.db, "ROLLBACK") != .None {
			ix.retired = true
		}
	}
	return result
}

@(private)
fault_hit :: proc(ix: ^Index) -> bool {
	if ix.fault_after < 0 {
		return false
	}
	if ix.writes >= ix.fault_after {
		return true
	}
	ix.writes += 1
	return false
}

// Runs one write statement that returns no rows.
@(private)
run_write :: proc(ix: ^Index, sql: cstring, args: ..Arg) -> Error {
	if fault_hit(ix) {
		return .Storage
	}
	st, err := stmt_prepare(ix.db, sql)
	if err != .None {
		return err
	}
	err = bind_all(st, args)
	if err == .None {
		rc := sqlite3_step(st.h)
		if rc != SQLITE_DONE {
			err = rc_error(rc)
		}
	}
	ferr := stmt_close(&st)
	if err == .None {
		err = ferr
	}
	return err
}

// --- validation -----------------------------------------------------------------

@(private)
valid_key :: proc(key: Key) -> bool {
	return valid_ident(key.scope) && valid_ident(key.id) && valid_kind(key.kind)
}

@(private)
valid_record :: proc(row: Record) -> bool {
	if !valid_key(row.key) {
		return false
	}
	if !valid_text(row.title) || !valid_text(row.body) || !valid_text(row.tags) {
		return false
	}
	if !valid_text(row.context_text) || !valid_text(row.metadata) {
		return false
	}
	switch row.key.kind {
	case .Document:
		return row.page == 0
	case .Page:
		return page_id_matches(row.key.id, row.page)
	case .Message:
		return true
	}
	return false
}

// --- mutations ------------------------------------------------------------------

// Inserts or replaces one record atomically in the table and both FTS indexes.
upsert :: proc(index: ^Index, row: Record) -> Error {
	if index == nil {
		return .Closed
	}
	sync.mutex_lock(&index.mu)
	defer sync.mutex_unlock(&index.mu)
	if !usable(index) {
		return .Closed
	}
	if !valid_record(row) {
		return .Invalid
	}
	if err := begin_write(index); err != .None {
		return err
	}
	return end_txn(index, store_record(index, row))
}

// Removes one record. A missing key succeeds.
remove :: proc(index: ^Index, key: Key) -> Error {
	if index == nil {
		return .Closed
	}
	sync.mutex_lock(&index.mu)
	defer sync.mutex_unlock(&index.mu)
	if !usable(index) {
		return .Closed
	}
	if !valid_key(key) {
		return .Invalid
	}
	if err := begin_write(index); err != .None {
		return err
	}
	return end_txn(index, delete_record(index, key))
}

// Replaces exactly the (scope, kind) partition with rows. Empty rows clear it.
rebuild :: proc(index: ^Index, scope: string, kind: Kind, rows: []Record) -> Error {
	if index == nil {
		return .Closed
	}
	sync.mutex_lock(&index.mu)
	defer sync.mutex_unlock(&index.mu)
	if !usable(index) {
		return .Closed
	}
	if !valid_ident(scope) || !valid_kind(kind) {
		return .Invalid
	}
	for row in rows {
		if row.key.scope != scope || row.key.kind != kind || !valid_record(row) {
			return .Invalid
		}
	}
	if dup, derr := has_duplicate_ids(rows); derr != .None {
		return derr
	} else if dup {
		return .Invalid
	}
	if err := begin_write(index); err != .None {
		return err
	}
	return end_txn(index, replace_partition(index, scope, kind, rows))
}

// Reports whether two rows share an id. The rows of one rebuild already share scope and
// kind, so ids alone identify them. The sorted copy is a checked caller-allocator slice
// (no hidden map growth), and a failure to get it is Allocation, never a missed duplicate.
@(private)
has_duplicate_ids :: proc(rows: []Record) -> (dup: bool, err: Error) {
	if len(rows) < 2 {
		return false, .None
	}
	ids, merr := make([]string, len(rows))
	if merr != nil {
		return false, .Allocation
	}
	defer delete(ids)
	for row, i in rows {
		ids[i] = row.key.id
	}
	slice.sort(ids)
	for i in 1 ..< len(ids) {
		if ids[i] == ids[i - 1] {
			return true, .None
		}
	}
	return false, .None
}

@(private)
replace_partition :: proc(ix: ^Index, scope: string, kind: Kind, rows: []Record) -> Error {
	k := i64(kind)
	err := run_write(ix, "DELETE FROM words WHERE rowid IN (SELECT rowid FROM records WHERE scope = ?1 AND kind = ?2)", scope, k)
	if err == .None {
		err = run_write(ix, "DELETE FROM grams WHERE rowid IN (SELECT rowid FROM records WHERE scope = ?1 AND kind = ?2)", scope, k)
	}
	if err == .None {
		err = run_write(ix, "DELETE FROM records WHERE scope = ?1 AND kind = ?2", scope, k)
	}
	for row in rows {
		if err != .None {
			break
		}
		err = insert_record(ix, row)
	}
	return err
}

// Binds (scope, kind, id) as parameters 1 to 3.
@(private)
bind_key :: proc(st: Stmt, key: Key) -> Error {
	err := bind_text(st, 1, key.scope)
	if err == .None {
		err = bind_i64(st, 2, i64(key.kind))
	}
	if err == .None {
		err = bind_text(st, 3, key.id)
	}
	return err
}

@(private)
lookup_rowid :: proc(ix: ^Index, key: Key) -> (rowid: i64, found: bool, err: Error) {
	st, perr := stmt_prepare(ix.db, "SELECT rowid FROM records WHERE scope = ?1 AND kind = ?2 AND id = ?3")
	if perr != .None {
		return 0, false, perr
	}
	err = bind_key(st, key)
	if err == .None {
		rc := sqlite3_step(st.h)
		switch rc {
		case SQLITE_ROW:
			rowid = col_i64(st, 0)
			found = true
		case SQLITE_DONE:
		case:
			err = rc_error(rc)
		}
	}
	ferr := stmt_close(&st)
	if err == .None {
		err = ferr
	}
	if err != .None {
		return 0, false, err
	}
	return rowid, found, .None
}

@(private)
drop_postings :: proc(ix: ^Index, rowid: i64) -> Error {
	err := run_write(ix, "DELETE FROM words WHERE rowid = ?1", rowid)
	if err == .None {
		err = run_write(ix, "DELETE FROM grams WHERE rowid = ?1", rowid)
	}
	return err
}

@(private)
add_postings :: proc(ix: ^Index, rowid: i64, row: Record) -> Error {
	err := run_write(
		ix,
		"INSERT INTO words(rowid, title, body, tags, context_text) VALUES(?1, ?2, ?3, ?4, ?5)",
		rowid,
		row.title,
		row.body,
		row.tags,
		row.context_text,
	)
	if err == .None {
		err = run_write(
			ix,
			"INSERT INTO grams(rowid, title, body, tags, context_text) VALUES(?1, ?2, ?3, ?4, ?5)",
			rowid,
			row.title,
			row.body,
			row.tags,
			row.context_text,
		)
	}
	return err
}

// Insert for a key known to be absent (rebuild after clearing the partition).
@(private)
insert_record :: proc(ix: ^Index, row: Record) -> Error {
	err := run_write(
		ix,
		"INSERT INTO records(scope, kind, id, page, title, body, tags, context_text, metadata) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
		row.key.scope,
		i64(row.key.kind),
		row.key.id,
		i64(row.page),
		row.title,
		row.body,
		row.tags,
		row.context_text,
		row.metadata,
	)
	if err != .None {
		return err
	}
	return add_postings(ix, sqlite3_last_insert_rowid(ix.db), row)
}

@(private)
store_record :: proc(ix: ^Index, row: Record) -> Error {
	rowid, found, err := lookup_rowid(ix, row.key)
	if err != .None {
		return err
	}
	if !found {
		return insert_record(ix, row)
	}
	err = drop_postings(ix, rowid)
	if err == .None {
		err = run_write(
			ix,
			"UPDATE records SET page = ?2, title = ?3, body = ?4, tags = ?5, context_text = ?6, metadata = ?7 WHERE rowid = ?1",
			rowid,
			i64(row.page),
			row.title,
			row.body,
			row.tags,
			row.context_text,
			row.metadata,
		)
	}
	if err == .None {
		err = add_postings(ix, rowid, row)
	}
	return err
}

@(private)
delete_record :: proc(ix: ^Index, key: Key) -> Error {
	rowid, found, err := lookup_rowid(ix, key)
	if err != .None || !found {
		return err
	}
	err = drop_postings(ix, rowid)
	if err == .None {
		err = run_write(ix, "DELETE FROM records WHERE rowid = ?1", rowid)
	}
	return err
}

// --- keyed reads and ownership --------------------------------------------------

// Returns a deep copy of the stored record. A missing key is (zero record, false, None).
get :: proc(index: ^Index, key: Key) -> (Record, bool, Error) {
	if index == nil {
		return Record{}, false, .Closed
	}
	sync.mutex_lock(&index.mu)
	defer sync.mutex_unlock(&index.mu)
	if !usable(index) {
		return Record{}, false, .Closed
	}
	if !valid_key(key) {
		return Record{}, false, .Invalid
	}
	return load_record(index, key, context.allocator)
}

@(private)
load_record :: proc(ix: ^Index, key: Key, allocator: mem.Allocator) -> (rec: Record, found: bool, err: Error) {
	st, perr := stmt_prepare(
		ix.db,
		"SELECT page, title, body, tags, context_text, metadata FROM records WHERE scope = ?1 AND kind = ?2 AND id = ?3",
	)
	if perr != .None {
		return Record{}, false, perr
	}
	err = bind_key(st, key)
	if err == .None {
		rc := sqlite3_step(st.h)
		switch rc {
		case SQLITE_ROW:
			rec, err = read_record(st, key, allocator)
			found = err == .None
		case SQLITE_DONE:
		case:
			err = rc_error(rc)
		}
	}
	ferr := stmt_close(&st)
	if err == .None {
		err = ferr
	}
	if err != .None {
		free_record_in(&rec, allocator)
		return Record{}, false, err
	}
	return rec, found, .None
}

@(private)
read_record :: proc(st: Stmt, key: Key, allocator: mem.Allocator) -> (rec: Record, err: Error) {
	page := col_i64(st, 0)
	if page < 0 || page > 0xFFFF_FFFF {
		return Record{}, .Incompatible
	}
	rec.page = u32(page)
	rec.key.kind = key.kind
	ok: bool
	if rec.key.scope, ok = dup_str(key.scope, allocator); !ok {
		return rec, .Allocation
	}
	if rec.key.id, ok = dup_str(key.id, allocator); !ok {
		return rec, .Allocation
	}
	if rec.title, err = col_text(st, 1, allocator); err != .None {
		return rec, err
	}
	if rec.body, err = col_text(st, 2, allocator); err != .None {
		return rec, err
	}
	if rec.tags, err = col_text(st, 3, allocator); err != .None {
		return rec, err
	}
	if rec.context_text, err = col_text(st, 4, allocator); err != .None {
		return rec, err
	}
	if rec.metadata, err = col_text(st, 5, allocator); err != .None {
		return rec, err
	}
	return rec, .None
}

@(private)
dup_str :: proc(s: string, allocator: mem.Allocator) -> (string, bool) {
	if len(s) == 0 {
		return "", true
	}
	copied, err := strings.clone(s, allocator)
	return copied, err == nil
}

@(private)
free_str :: proc(s: string, allocator: mem.Allocator) {
	if len(s) > 0 {
		delete(s, allocator)
	}
}

@(private)
free_record_in :: proc(row: ^Record, allocator: mem.Allocator) {
	free_str(row.key.scope, allocator)
	free_str(row.key.id, allocator)
	free_str(row.title, allocator)
	free_str(row.body, allocator)
	free_str(row.tags, allocator)
	free_str(row.context_text, allocator)
	free_str(row.metadata, allocator)
	row^ = Record{}
}

// Releases a record returned by get with the same context allocator.
free_record :: proc(row: ^Record) {
	if row == nil {
		return
	}
	free_record_in(row, context.allocator)
}

// Releases a query result, including each hit's record and spans.
free_hits :: proc(hits: []Hit) {
	free_hits_in(hits, context.allocator)
}

@(private)
free_hits_in :: proc(hits: []Hit, allocator: mem.Allocator) {
	if len(hits) == 0 {
		return
	}
	for i in 0 ..< len(hits) {
		free_record_in(&hits[i].record, allocator)
		if len(hits[i].spans) > 0 {
			delete(hits[i].spans, allocator)
		}
	}
	delete(hits, allocator)
}
