# Odin development

Use the odin-coding skill for package changes, raven-quint for state machines
and raven-lean for verified algorithms. Work from a reviewed invariant or theorem
and implement the smallest change that satisfies it. Check in a minimized
failing trace under tests when it becomes a regression test.

Run `mise run verify:formal` for proofs, models and replays. Use
`mise exec -- bin/raven verify --list` to see what the task covers.

- While coding, run `odin check` and the tests of the changed package.
- When a part is finished, run its proof, model and replay only, for example
  `mise exec -- bin/raven verify search`.
- During review, read the logs and repeat checks only when results are missing,
  failed or outdated.
- Reuse passing results for the same inputs, options and Raven commit.
- Run the complete suite with `mise run test` once before the merge.

Use the homebrew-release skill for Odin CLI archives, GitHub Releases for
Homebrew, tap formula updates and installation checks.

For Odin package boundaries and dependency checks, use the
[odin-package-design skill](.agents/skills/odin-package-design/SKILL.md).

## Time budget

A slow check is a defect of the check. On an otherwise idle machine the complete
test takes at most 30 minutes, at most 10 when nothing changed, and one task at
most 5. When a check exceeds this, measure what its time is spent on and remove
work before running more of it in parallel. State the cause in the report.

- After a failure repeat only the checks that failed or whose inputs changed. A
  script or agent workflow that retries follows the same rule.
- Every model and proof runs through one `raven verify`, never one after another
  in a list of commands, and never again in a second task.
- Compile a package once for each set of compile-time flags and select its tests
  at run time.
- Injected faults prove that a check can fail. Run them when that check changed,
  on request, and before a release, not in the complete test.
- Count whole test runs, builds and agents of all checkouts together when choosing
  how many run at once. A large Odin build uses every core and several gigabytes.
- One whole test of a repository at a time on a machine. An agent never starts one
  to prove its own change, and it leaves no process behind.
- Before the whole test look for fault controls whose text the change removed. This
  takes seconds, and the whole test would find them an hour later.
- Take the number and names of tests from the source. Never write a fixed count
  that every new test has to change.
- Run the complete test of a joined branch before the next branch is joined.
- A whole test reports failures while it runs. Do not call a running test clean
  because its log shows none yet.
- The commit message of a repair has lines `Problem:`, `Cause:`, `Fix:` and
  `Checked:`, with numbers before and after and with what was not checked.

## Temporary files

Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME.
This creates `$ODIN_BUILD_ROOT/<checkout>-<hash>`, where ODIN_BUILD_ROOT
defaults to `$HOME/.builds/odin`. The hash is the first 12 hexadecimal digits
of SHA-256 of the canonical absolute checkout path. Never hardcode a checkout
name in the build root. For isolated runs use `mktemp -d "$root/run.XXXXXXXX"`.
Point TMPDIR, TMP and TEMP at that private run directory and clean up only
that run on exit.

Checks write disposable files to `RAVEN_RUN_DIR` under `bin/raven builds run`.
For lasting output, capture the path with `out="$(bin/raven home --create)"`
before changing HOME and quote it when using it.

Use `python3 -B scripts/odin_paths.py --logical` to display paths through
the configured root, including `~/.builds` symlinks. The default form returns
the same directory with links resolved for tools that require it. Always
quote the result. Run checks in the foreground without opening a terminal window or creating a `.command` launcher.
