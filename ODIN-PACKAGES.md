# Hako package decisions

Keep one import for embedded callers, `hako:search`. Index operations,
transaction handling, FTS5 queries, Japanese short-term matching and
highlighting operate on the same records. Organize these by file and keep
SQLite handles, statements and binding details private. Exposing them to
separate single-purpose packages would spread close and rollback duties.

The caller owns returned hits and uses free_hits. Validate offsets against
the original UTF-8 bytes. The replay driver imports search and stays outside
the embedded library. Consider separating text matching only if another
consumer needs that logic without linking SQLite. Preserve exact byte
ranges and short-query behavior in differential tests.

Mark test sources with `#+test` so importing the library excludes them.
After the SQLite build, check an external consumer and the replay driver. Inspect its linked
libraries separately because the source list cannot establish static linkage.

```sh
mise exec -- python .agents/skills/odin-package-design/scripts/deps.py tests/consumer --collection hako=. --require search --forbid search/replay --forbid-tests-under search
mise exec -- python .agents/skills/odin-package-design/scripts/deps.py search/replay --require search --forbid-tests-under search
```
