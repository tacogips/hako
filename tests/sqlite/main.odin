// Verify the exact archive linked by Odin independently of Hako's query planner.
package main

import "core:c"
import "core:fmt"

foreign import sqlite "../../.raven/libhako_sqlite.a"

@(default_calling_convention="c")
foreign sqlite {
	sqlite3_open :: proc(name: cstring, db: ^rawptr) -> c.int ---
	sqlite3_close :: proc(db: rawptr) -> c.int ---
	sqlite3_libversion :: proc() -> cstring ---
	sqlite3_errmsg :: proc(db: rawptr) -> cstring ---
	sqlite3_exec :: proc(db: rawptr, sql: cstring, cb, arg, err: rawptr) -> c.int ---
}

main :: proc() {
	db: rawptr
	if sqlite3_open(":memory:", &db) != 0 {panic("in-memory SQLite unavailable")}
	defer if sqlite3_close(db) != 0 {panic("database did not close")}
	// A failed expectation aborts the script with SQLITE_CONSTRAINT.
	checks: cstring = `
CREATE TABLE ok(value INTEGER NOT NULL CHECK(value=1));
CREATE VIRTUAL TABLE words USING fts5(body, tokenize='unicode61 remove_diacritics 0');
INSERT INTO words(rowid,body) VALUES(1,'apple'),(2,'apple 𬺰'),(3,'𬺰');
INSERT INTO ok SELECT count(*)=2 AND min(rowid)=2 AND max(rowid)=3 FROM words WHERE words MATCH '"𬺰"';
INSERT INTO ok SELECT count(*)=1 AND min(rowid)=2 FROM words WHERE words MATCH '"apple" AND "𬺰"';
INSERT INTO ok SELECT count(*)=1 AND min(rowid)=2 FROM words WHERE words MATCH '"𬺰" AND "apple"';
DELETE FROM words;
INSERT INTO words(rowid,body) VALUES(1,'apple'),(2,'apple ᦰ'),(3,'ᦰ');
INSERT INTO ok SELECT count(*)=0 FROM words WHERE words MATCH '"ᦰ"';
INSERT INTO ok SELECT count(*)=0 FROM words WHERE words MATCH '"apple" AND "ᦰ"';
INSERT INTO ok SELECT count(*)=0 FROM words WHERE words MATCH '"ᦰ" AND "apple"';
DELETE FROM words;
INSERT INTO words(rowid,body) VALUES(1,'apple'),(2,'apple !'),(3,'!');
INSERT INTO ok SELECT count(*)=0 FROM words WHERE words MATCH '"!"';
INSERT INTO ok SELECT count(*)=0 FROM words WHERE words MATCH '"apple" AND "!"';
INSERT INTO ok SELECT count(*)=0 FROM words WHERE words MATCH '"!" AND "apple"';
INSERT INTO ok VALUES(sqlite_compileoption_used('ENABLE_FTS5'));
CREATE VIRTUAL TABLE docs USING fts5(body, tokenize='trigram');
INSERT INTO docs(rowid,body) VALUES(1,'本棚で日本語検索を試す'), (2,'検索結果一覧'), (3,'入力と編集');
INSERT INTO ok SELECT count(*)=1 AND min(rowid)=1 FROM docs WHERE docs MATCH '"日本語検索"';
INSERT INTO ok SELECT count(*)=2 FROM docs WHERE instr(body,'検索')>0;
INSERT INTO ok SELECT count(*)=1 AND min(rowid)=1 FROM docs WHERE instr(body,'本')>0;
BEGIN;
UPDATE docs SET body='更新された文書' WHERE rowid=1;
INSERT INTO ok SELECT count(*)=0 FROM docs WHERE docs MATCH '"日本語検索"';
ROLLBACK;
INSERT INTO ok SELECT count(*)=1 FROM docs WHERE docs MATCH '"日本語検索"';
DELETE FROM docs WHERE rowid=1;
INSERT INTO ok SELECT count(*)=0 FROM docs WHERE docs MATCH '"日本語検索"';
`
	if sqlite3_exec(db, checks, nil, nil, nil) != 0 {panic(string(sqlite3_errmsg(db)))}
	fmt.println("SQLite", sqlite3_libversion(), "FTS5, Japanese substring and transaction checks passed")
}
