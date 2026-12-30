# Hako through raven commands, without the link `.raven`

Base commit `c54525a`, which pins Raven `a3db4be`. Two goals:

- (a) all formal work runs through raven commands, with no copied or deleted Python helper;
- (b) nothing uses the link `.raven`. Verification output goes to the directory that Raven names.

The change was tried in a scratch clone. "Run" below means observed there or in this checkout. "Read" means taken from the source.

## 0. What does not apply

- Rust reference: none. The reference is the behaviour of the base commit.
- Java: no check of this project starts TLC or Apalache. The `java` entry in `mise.toml` is unused and goes.
- Veil: the one model has no exhaustive check today, and Veil gives no verdict within the limit (section 6).
- Copies of Raven's tests, demo project or setup script (`tests/build_paths.py`, `tests/negative.py`, `tests/stage3_quint_connect.py`, `scripts/raven-setup.py`): this repository has none (`git ls-files`).
- `raven.model.json`, checked-in Lean bindings, extractions, exported oracles: none.
- Metal, windows, event input: none. Section 11 says so for the Gekko list.

## 1. Verified gap

| Gap | Where | Evidence |
| --- | --- | --- |
| Every task fails at the base commit. `builds:prepare` starts `vendor/raven/cli/build_paths.py`, which the pinned Raven deleted | `mise.toml:112`, `:115` | run: `can't open file` |
| The SQLite builder starts the same file, so a consumer cannot build the archive either | `scripts/sqlite.py:14`, `:35` | run: `CalledProcessError` |
| The dependency helper needs it too, and demands the link | `.agents/skills/odin-package-design/scripts/deps.py:11`, `:69-93` | read |
| The first Raven binary is written through the link | `mise.toml:33-34` | read |
| The library links an archive through the link | `search/sqlite.odin:13`, `tests/sqlite/main.odin:7` | read |
| Test fixtures live in `.raven` | `search/search_test.odin:630`, `search/diff_test.odin:1157` | read |
| Fixed output names in `.raven` | `mise.toml:53-63`, `:97-98`, `scripts/audit.py:9` | read |
| No `verify:formal`. Proof, model and replay are hand-written lines | `mise.toml:89-100` | read |

`raven verify --list` already finds everything without configuration: 1 proof, 1 build, 1 model, 2 replays, 0 skipped, 0 unresolved (run).

## 2. User journey

```text
git clone --recurse-submodules https://github.com/tacogips/hako.git && cd hako
mise run test                       # builds bin/raven and lib/ first; creates no link
mise run verify:formal              # only the formal part
mise exec -- bin/raven verify --list
```

An application that embeds Hako needs only the SQLite submodule, no longer Raven:

```text
git -C vendor/hako submodule update --init --depth 1 vendor/sqlite
python3 vendor/hako/scripts/sqlite.py
odin build app -collection:hako=vendor/hako
```

An older checkout runs `mise run builds:migrate` once. It moves the output of a real `.raven` directory and removes the links.

## 3. Decisions

### 3.1 Three places

| What | Where | Why |
| --- | --- | --- |
| Raven binary | `bin/raven`, ignored | a clean clone can build it before any output directory exists |
| SQLite archive, amalgamation, stamp and lock | `lib/`, ignored | see below |
| Everything that a check writes | `$RAVEN_RUN_DIR` of `bin/raven builds run`, or the directories `raven verify` makes | private to each run, removed on success |

`lib/` is the one build product that does not go to Raven's directory. `foreign import` takes a path relative to its source file. Raven's directory depends on
the user's settings and on a hash, so reaching it needs either the link or a define in every build of every consumer. The archive is a dependency of the
product and not output of a verification. The same rule was chosen for the TLS tree of `odin-http-client`.

Rejected: `#config` with an absolute path (each consumer build and each foreign import in the consumers would need it); keeping a second copy below `.raven` (goal b).

### 3.2 The builder no longer knows Raven

`scripts/sqlite.py` writes `lib/` of its own checkout and calls no other program for the place. It refuses a `lib` that is a link or a file and leaves it as it is.
It ignores any `.raven`.

### 3.3 Tasks

The gate refuses removed tasks. `test:lean` and `test:quint` stay as names that depend on `verify:formal`, as `prove` and `model` do in Viko.
`builds:prepare` and `builds:migrate` stay and call raven commands.

### 3.4 `lean-odin`

The tracked link `lean-odin` has no user (`git grep -n lean-odin -- ':!vendor'` prints nothing). The gate refuses deleted files, so it stays. The notes name it for the operator.
`quint-odin` is used by `search/replay/main.odin` and stays.

## 4. Invariants

1. No task, script or source reads or writes `.raven` or `_apalache-out` of this checkout. Exceptions are listed in step 9 of section 10.
2. A run in a fresh clone adds only ignored entries: `bin/` and `lib/`.
3. Two checks that run at once share no output name. Each has its own `RAVEN_RUN_DIR`. The archive has one writer at a time through `lib/sqlite-build.lock`, and the hash check is repeated under the lock, as today.
4. `lib/` is read only when warm. A warm cache on a read-only mount still passes, as today.
5. Test fixtures never fall back to another place. Without `RAVEN_RUN_DIR` the tests stop with a message.
6. The archive is byte for byte the product of the same recipe: same pin, flags, source checks and stamp.
7. Every formal check of the base commit still runs, with at least the same samples, steps, traces and seed.

## 5. Packages, API, ownership and failure

The public API of `hako:search` does not change. `search/sqlite.odin` changes one path. No import changes, so `ODIN-PACKAGES.md` keeps its rules.

One private test helper in `search/search_test.odin`:

```odin
// The private directory of `raven builds run`. Fixtures never fall back to another place.
@(private)
run_dir :: proc() -> string {
	dir := os.get_env("RAVEN_RUN_DIR", context.temp_allocator)
	if dir == "" {
		panic("RAVEN_RUN_DIR is not set. Start the tests with: raven builds run -- odin test search ...")
	}
	return dir
}
```

The string belongs to the temporary allocator of the test and is not kept. `fresh_dir` passes `run_dir()` where it passed `".raven"`. No thread, handle or pointer is added.

| Case | Result |
| --- | --- |
| `lib` is a link, a dangling link or a file | exit 1, `... is not a directory; move it away before building SQLite`; nothing changed |
| two first builds at once | `mkdir` of the loser finds a real directory and goes on; the lock orders the rest |
| `vendor/sqlite` missing or at another commit | exit 1, as today |
| build interrupted | the private directory below `lib/` is removed by its owner; the stamp is published last, as today |
| `raven` missing for `deps.py` | exit 1, `Raven command not found; build or install raven before continuing` |
| a check fails | Raven keeps its run directory and prints it |

## 6. Lean and Quint

No new proof or model: there is no new state or arithmetic. `search/Query.lean` and `search/index.qnt` are not edited.

| File | Check at the base commit | Now | Verdict |
| --- | --- | --- | --- |
| `search/Query.lean` | `lean prove` | the same through `raven verify` | proved, 146 declarations, 72 theorems (run) |
| `search/index.qnt`, `safe` | simulator, 100 samples of 60 steps, seed 12345 | simulator, 1000 samples of 60 steps, seed 12345 | no violation (run) |
| `search/index.qnt`, replay | 100 traces on the real index | 100 traces on the real index | all accepted (run) |
| `tests/regression/hit-id.itf.json` | replayed | replayed | accepted (run) |
| `search/index.qnt`, `safe`, Veil | never checked | tried for 180 s | **no verdict** |

**Why Veil gives none.** The model is finite but too large to visit. In one scope the page, document and message records can take 4² · 4² · 7³ = 87,808 forms, so `rows` alone
has 87,808² ≈ 7.7 · 10⁹ values. The recorded operation multiplies this. `rebuild` offers 18 · 60² = 64,800 choices in each state. A harness that counts steps would show only one step in
reasonable time. TLC would visit the same states. So there is no `verify` entry, and `raven verify` says `1 model was simulated only`.
Do not add an entry, shrink the domain or raise the limit. The notes list the model as "without an exhaustive verdict", as it was before.

## 7. Acceptance tests

`scripts/test_sqlite_entry.py` tested where Raven's resolver put the output. That resolver is gone. The file keeps its purpose, direct callers write only where they may:

| Case at the base commit | New case | Expected, derived by hand |
| --- | --- | --- |
| cold run prepares links | `test_cold_run_writes_only_lib` | the checkout holds exactly `scripts/sqlite.py`, `lib`, `lib/sqlite-build.lock`; the run ends at the missing `vendor/sqlite` |
| warm repeat keeps links | `test_warm_repeat_keeps_directory_and_lock` | same inode and time of `lib` and the lock |
| real directory conflicts | `test_file_in_the_way_is_untouched` | refused, content kept |
| link to a previous root | `test_link_in_the_way_is_untouched` | refused, link text and target kept |
| dangling link | `test_dangling_link_is_untouched` | refused, target not created |
| resolver missing fails closed | `test_old_raven_entries_are_ignored`: the fixture has no Raven at all, and `.raven` is a link, a dangling link, then a directory | the builder reaches the missing `vendor/sqlite`; the old entry is unchanged |
| import creates nothing | unchanged | unchanged |

Each case also checks that HOME, the working directory and `RAVEN_BUILD_ROOT` stay empty.

Others:

- **A1, fresh clone.** Clone to a private directory with spaces in the path, check out both submodules, run `test`. Expected: exit 0, no `.raven`, no `_apalache-out`, `git status` clean.
- **A2, inventory.** `bin/raven verify --list`: the five parts of section 1, `0 skipped`, `0 unresolved`, exit 0.
- **A3, old checkouts.** `builds:migrate` with no entry, with links and with a real `.raven` directory: exit 0, no link left, a marker file is in the directory that `bin/raven home` prints.
- **A4, consumer.** An application with its own link `.raven` and `vendor/hako` without Raven: the archive builds, the example runs, `cd vendor/hako && python3 scripts/audit.py BINARY` passes, and no `.raven` appears in `vendor/hako`.

### Mutation controls

In scratch copies. The unchanged copy must pass first.

| Mutant | Must fail with | Tried |
| --- | --- | --- |
| C1: in `scripts/sqlite.py` drop `out.is_symlink() or` | `test_link_in_the_way_is_untouched` only | yes |
| C2: in `removeAny` of `search/index.qnt` keep the posting (`posts' = posts`) | `raven quint refute search/index.qnt safe` exits 0 with `violated safe` | yes, 23 states |
| C3: in `hit-id.itf.json` flip `accepted` of the last state | the replay exits 1: `accepted: expected false actual true` | yes |
| C4: start one file test without `RAVEN_RUN_DIR` | the panic of section 5 | yes |

## 8. The tasks

`verify:formal`, exactly:

```toml
[tasks."verify:formal"]
depends = ["build:raven", "build:sqlite"]
description = "Prove, simulate and replay everything raven verify --list names"
run = "bin/raven verify --jobs 2"
```

`build:sqlite` is needed because the replay program links the archive. `raven.json`, exactly:

```json
{
  "version": 1,
  "replays": {
    "search/replay": {
      "models": ["search/index.qnt"],
      "flags": ["-vet", "-vet-packages:main,search"]
    }
  }
}
```

Discovery finds the same without the file. The entry keeps the compiler checks of the old build line and states the model.

The other tasks:

```toml
[tasks."build:raven"]
description = "Build the pinned Raven to the ignored bin/raven"
run = ["mkdir -p bin", "odin build vendor/raven/cli -o:none -out:bin/raven"]

[tasks."build:sqlite"]
description = "Build the pinned SQLite archive to the ignored lib/"
run = "python -B scripts/sqlite.py"

[tasks."builds:prepare"]
depends = ["build:raven"]
description = "Create the output directory that Raven names and print it"
run = "bin/raven home --create"

[tasks."builds:migrate"]
depends = ["build:raven"]
description = "Move the output of an older checkout and remove its links, while idle"
run = ["bin/raven builds migrate", "bin/raven builds unlink"]

[tasks.test]
depends = ["verify:packages", "test:public", "verify:formal", "test:lean", "test:quint"]

[tasks."test:lean"]
depends = ["verify:formal"]
description = "Covered by verify:formal"

[tasks."test:quint"]
depends = ["verify:formal"]
description = "Covered by verify:formal"
```

`test:public` is unchanged. `test:sqlite`, `test:embedded`, `test:consumer` and `test:search` get
`depends = ["build:sqlite", "build:raven"]`, `shell = "bin/raven builds run -- sh -e -c"` and a script that starts with `set -eu` and
`work="$RAVEN_RUN_DIR"`. Their commands stay in the same order; `.raven/X` becomes `"$work/X"`. `verify:packages` gets the same `depends`; its two commands stay.

What the retired lines did, for the notes:

| Old line | Line of `raven verify --list` |
| --- | --- |
| `raven lean prove search/Query.lean` | `proof search/Query.lean` |
| `raven quint check search/index.qnt` | `model search/index.qnt (simulate 1000x60)`, which type checks first |
| `odin build search/replay ...` | `build search/replay` |
| `hako-regression tests/regression/hit-id.itf.json` | `replay search/replay (1 checked-in trace)` |
| `raven quint test search/index.qnt safe 100 60 12345` | `model search/index.qnt (simulate 1000x60)` and `replay search/replay (search/index.qnt)` |

## 9. Files

- **By hand:** `mise.toml`, `raven.json` (new), `.gitignore`, `scripts/sqlite.py`, `scripts/audit.py`, `scripts/test_sqlite_entry.py`, `scripts/test_sqlite_lock.py`,
  `search/search_test.odin`, `README.md`, `AGENTS.md`, `THIRD_PARTY.md`, `search/design.md`, `.agents/skills/odin-package-design/SKILL.md`.
- **Copied:** `.agents/skills/odin-package-design/scripts/deps.py`, byte for byte from `vendor/raven`.
- **Rule 1.** `.raven/libhako_sqlite.a` becomes `lib/libhako_sqlite.a`. Search: `git grep -n 'raven/libhako_sqlite' -- ':!vendor' ':!search/review.md' ':!docs/migration'`.
- **Rule 2.** Text that says fixtures or output live under `.raven` says "the private directory of `raven builds run`" or "Raven's output directory".
  Search: `git grep -n '\.raven' -- '*.odin' search/tests.md search/implementation.md .riela`. In the four prompts `.raven/baseline/` becomes `baseline/ in the directory that bin/raven home prints`.

`search/review.md` is a record of past runs and stays. `lean-odin` and `quint-odin` stay.

## 10. Instructions

A tested version of the code part is `design-prototype.patch` in the notes directory, with `design-raven.json`. Read it against this text; the text decides.
After each edit run the type check of the workflow. Build only what a step runs.

1. `git grep -n -i -E '\.raven|_apalache-out|build_paths|run_dir\.py|audit_axioms|shrink\.py|codegen\.py' -- ':!vendor' ':!docs/migration'`. Save it as the before list. If it shows a use that this text does not name, add it to the notes.
2. `(cd vendor/raven && git rev-parse HEAD)` must print `a3db4be...`. Write `.gitignore`: remove `/.raven` and `/_apalache-out`, add `/bin/` and `/lib/`, keep the rest.
3. `mise.toml` by section 8. Remove the line `java = ...`. Run `mise run build:raven`, then `bin/raven veil install --check`. It must say `ready`; otherwise stop and report. Never install, clean or move Veil.
4. `scripts/sqlite.py`: `out = root / "lib"`, delete `resolver`, correct the module text and the comments that name `.raven`. `prepare_output` calls `out.mkdir()`; on `FileExistsError` it ends with the message of section 5 if `out.is_symlink() or not out.is_dir()`. Keep Python 3.9 syntax. Change nothing else in the recipe.
5. `scripts/audit.py`: `from sqlite import archive`, and `str(archive)` instead of the relative path. It then works from any directory; the arguments stay.
6. The two script tests. In `test_sqlite_lock.py` the four `dir=sqlite.out` become `dir=SCRATCH` with `SCRATCH = os.environ["RAVEN_RUN_DIR"]`; no assertion changes. `test_sqlite_entry.py` by section 7. Run C1.
7. Rule 1. In `search/search_test.odin` add `run_dir` and use it in `fresh_dir`. In `search/diff_test.odin:1157` the prefix is `fmt.tprintf("%s/", run_dir())`. Run `test:sqlite`, `test:embedded`, `test:consumer` and `test:search`, and C4.
8. `raven.json`, `deps.py`, and in `SKILL.md` only the two places that describe the link (lines 49-52 and 57); keep Hako's paragraph about `#+test`, which Raven's copy does not have. Run `bin/raven verify --list` and `verify:packages`.
9. Rule 2 and the documents:
   - `README.md`: the embedding commands of section 2, with the example built to a directory from `mktemp -d`; `lib/` and `lib/sqlite-build.json`; `verify:formal`, `raven verify --list`; 1000 samples and 100 replayed traces; one line that an old checkout runs `mise run builds:migrate`, which ends with `raven builds unlink`.
   - `AGENTS.md`: `verify:formal` and `--list`; checks write to `RAVEN_RUN_DIR`, lasting output to `"$(bin/raven home --create)"`; capture that path before changing HOME; and these rules:
     - While coding: `odin check` and the tests of the changed package.
     - Part finished: only its proof, model and replay (`bin/raven verify search`).
     - Review: read the logs; repeat only what is missing, failed or outdated.
     - Same inputs, options and Raven commit already passed: reuse the result.
     - Complete suite: once, before the merge.
   - `.riela` prompts: rule 2. In `review.md` and `test.md` add one sentence with the third and fourth rule.
   - `THIRD_PARTY.md:9`: `lib/amalgamation`. `search/design.md`: lines 127, 227, 234, 247 and the command block at 249-256, which becomes `mise run test:search`, `mise run verify:formal`, `mise run test`.
   - Repeat the search of step 1. What may remain: `search/review.md`; the search for a binary in `deps.py` (an exact copy); the old entries that `test_sqlite_entry.py` creates in its own fixture; the lines about `raven builds unlink`; the skill's mention of old layouts, if any.
10. In this checkout run `bin/raven builds unlink`. `bin/raven home` must print the same directory before and after.
11. A1 to A4 and C2, C3, in `$TMPDIR`. A scratch clone needs `MISE_TRUSTED_CONFIG_PATHS` in the environment of that command, because the compiler launcher may read `mise.toml`; do not change the user's settings. The first SQLite build takes one to three minutes.
12. `mise run --jobs 3 test` once in the foreground with a complete log, the safety check of the workflow, `git diff --check`, and a search for machine paths and user names in the changed files.

### Notes to write

- The table of section 6 and the table of retired lines. Remaining Java: none. Without an exhaustive verdict: `search/index.qnt`.
- Runs: no model checker ran before or runs now. The suite compiles the replay once instead of twice and type checks the model once. The simulation is ten times larger. Say this plainly: the saving comes from the rules in `AGENTS.md`, not from fewer checks in the suite.
- Raven defect, with this example: start `raven quint simulate search/index.qnt safe 1000 60` in its own session and send SIGTERM to `raven` only. It ends at once, and `quint` and `quint_evaluator` keep running with parent 1. The same happens with SIGINT sent to `raven` alone, and with a time limit on `raven quint verify`, where the Veil checker stays. A time limit must end the whole process group. No workaround in this project.
- The tracked link `lean-odin`, for the operator.
- What the consumers must change with the new pin (counted at their present commits; repeat the search):

| Consumer | Change |
| --- | --- |
| both | replace `vendor/hako/.raven` by `vendor/hako/lib` in code, `git grep -l 'vendor/hako/\.raven' -- '*.odin' '*.py' '*.sh' '*.toml'`: 70 files in Noko, 35 in Bukko. Also paths built from parts: `git grep -n '"hako"' -- '*.py'`. Run `raven builds unlink --project vendor/hako` once per checkout; the old link is no longer ignored there and makes the submodule look changed |
| Bukko | delete the resolver line for `vendor/hako` in `build:hako` (`mise.toml:444`); it would make the link again. Change the generators with their output: `odin/canvas_records/tools/gen_sqlite.py`, `odin/tag_records/abi_gen.py`. Parts: `tests/image-projection/check.py:216-217` |
| Noko | `PREPARED_TREES` in `scripts/noko_artifact.py:61` and its test `tests/noko_artifact/check.py:287`, `:447`, `:484`; `tests/service_records/integrity.py:24`; the stages in `tests/mesh_drone_ops`, `tests/meshlocal`, `tests/workdeliverables` that copy the archive |

  Unchanged for both: the calls of `scripts/sqlite.py` and of `scripts/audit.py`, and their own `.raven`. Emaki mentions Hako only in documents and does not link it.

## 11. Gekko gaps

None. Hako has no user interface or GPU code. No code duplicated between Emaki and Bukko was seen in this slice.

## 12. Left open

- An exhaustive check of `search/index.qnt`. It needs a smaller model of its own with a stated relation to this one, which is new verification work.
- Removing `lean-odin`, and the task names `test:lean` and `test:quint`.
- The edits in Bukko and Noko, with their next pin.
- Linux: the archive check and the build target stay macOS only.

## 13. Results of the trial

One run of the scratch clone with the prototype: `mise run --jobs 3 test` exit 0; 60 native tests of `search`, 4 and 7 script tests, both dependency checks, consumer and example with the link audit;
`raven verify`: 5 passed, 0 failed, 0 unresolved. It took 9 min 47 s on a busy machine, of which 193 s for the first SQLite build and 298 s for replaying 100 traces. No `.raven` or `_apalache-out` appeared.
A2, A3, A4 (with the prepared archive) and C1 to C4 were run as described. The type check of the workflow reported no failure and the safety check no finding. The documents and prompts were not part of the trial.

## 14. Implementation results

The focused native tasks and both package dependency checks passed. All 60
search tests ran with bad-memory failures enabled. The implementation run of
`mise run --jobs 2 verify:formal` passed all five parts. The Lean axiom audit
covered 146 declarations and 72 theorems. The Rust simulator found no violation
in 1000 samples of 60 steps at seed 12345. The replay accepted all 100 sampled
traces and the checked-in hit-ID trace.

The local-clone check built the SQLite archive from its pinned sources without
Raven present, linked and ran the consumer example, and passed the archive and
link audit. After initializing the Raven sources, the same clone bootstrapped
the CLI and listed all five parts. Hako's two legacy links stayed absent and
the clone's status stayed the same through bootstrap. The full fresh-clone
suite result is the reviewed trial in section 13. The independent gate owns
the full suite on the implementation.

A3 passed for all three layouts. C1, C3 and C4 rejected their intended faults.
C2 uses the reviewed refutation of the unchanged Quint model at the same Raven
pin. The model still has no exhaustive verdict.
