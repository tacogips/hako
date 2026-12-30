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
