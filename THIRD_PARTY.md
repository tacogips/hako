# Embedded dependencies

Hako builds SQLite 3.55.0 with FTS5 from
[the pinned upstream commit](https://github.com/sqlite/sqlite/tree/65ceee7c97b1ec3db2c2e76a78f3c254abc1d473).
SQLite dedicates the deliverable library, the extension sources and the
amalgamation to the public domain. See [the upstream statement](https://sqlite.org/copyright.html)
and [the source repository license](vendor/sqlite/LICENSE.md).

The macOS build generates sqlite3.c and sqlite3.h in .raven/amalgamation.
Only sqlite3.c enters the static archive as sqlite3.o. The build disables
extension loading. No Groonga, LGPL tokenizer or external search service is
part of the library. The macOS link probe allows only libSystem dynamically.
The archive check enforces a single object. These checks complement review
of source provenance. They do not determine the license of arbitrary code.

Upstream configuration tools have separate terms. Keep source checkouts,
build scripts, test programs, generated traces, the verification toolchain
and the Raven submodule out of application distribution packages. Review
the license of each additional dependency before changing the allowlist.
Preserve the [Odin toolchain notice](https://github.com/odin-lang/Odin/blob/master/LICENSE)
when redistributing its source. Applications must audit their other inputs
and final linked binaries separately.
