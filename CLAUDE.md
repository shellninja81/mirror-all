# CLAUDE.md

Guidelines for working on this repository.

## Project

`mirror-all` is a single, self-contained Bash script that mirrors a Git
repository and all of its submodules (recursively) one way, from `origin`
(the single source of truth) to a second GitHub account or organization.

- Everything lives in the `mirror-all` file: no helper scripts, no `source`d
  libraries.
- `install.sh` installs a released `mirror-all` into `~/.local/bin` and
  creates the `mall -> mirror-all` symlink.
- `tools/package.sh` builds the release tarball and `SHA256SUMS.txt`.
- `tests/run_tests.sh` is the end-to-end test suite; `tests/stubs/gh` fakes
  the GitHub CLI.
- `README.md` and `docs/` describe commands and options: update them whenever
  an option or command is added or changed.

## Code style

- Bash >= 4.4, `set -Eeuo pipefail`, `IFS=$'\n\t'`.
- `readonly VERSION="dev"` stays as is in the repository: `tools/package.sh`
  injects the real version from the release tag (`vX.Y.Z`).
- `SCRIPT_NAME` is derived from `$0`, so help and hints show `mall` when the
  script is invoked through the alias.
- Every command that changes state (local or remote) goes through the `run`
  wrapper, so `--dry-run` prints it instead of executing it. Read-only
  commands always run.
- Use the `log_*` helpers for output. The default output is concise
  (`QUIET`): `log_info`, `log_action`, `log_ok`, `log_step` and `log_kv` only
  show with `-v`; warnings and errors always show, under the header of their
  repository (`log_repo` + `flush_repo`); results of management commands
  (`config`, `exclude`, `repos`, `update`) use `say`. `-vv` sets `VERBOSE`
  (commands and git output). Per-repository outcomes are recorded
  with `record` and printed in the final summary; the exit code is non-zero
  when at least one repository FAILs.
- Functions called in an `if` / `||` context run without `set -e`, so they
  must check the result of every step explicitly.
- Comments, messages and help text are in English.

## Verification before pushing

1. ShellCheck must be clean:
   ```bash
   shellcheck mirror-all install.sh tests/run_tests.sh tests/stubs/gh tools/package.sh
   ```
   If `shellcheck` is missing: `pip install shellcheck-py`.
2. The test suite must pass (it is the same suite CI runs):
   ```bash
   tests/run_tests.sh            # all tests
   tests/run_tests.sh compare    # only tests whose name contains "compare"
   ```
   Every new behaviour or bug fix needs an assertion in `tests/run_tests.sh`.
   The suite never talks to GitHub: origin and target repositories are local
   bare repositories, `gh` is replaced by `tests/stubs/gh`,
   `MIRROR_URL_TEMPLATE="<dir>/{owner}/{name}.git"` points pushes at them,
   and git runs with an isolated global config (`GIT_CONFIG_GLOBAL`, with
   `protocol.file.allow=always` for local submodule paths).
   Tests run with `MIRROR_ALL_VERBOSITY=1`; `test_concise_output` covers
   the default level.
3. Mirrors are checked by comparing `git ls-remote` of origin and target:
   branches and tags must match 1:1.

## Git

- Every change starts from an up-to-date `main` on a new branch:
  `features/<short-description>` or `fix/<short-description>` (lowercase,
  kebab-case). Never reuse a branch that is already merged.
- Commit author and committer:
  `shellninja81 <39485575+shellninja81@users.noreply.github.com>`.
- No AI trailers or references in commits, pull requests or merge messages
  (no `Co-Authored-By`, no session links, no "Generated with ...").
- No force pushes to `main` or to published branches.
- Releases are cut by pushing a `vX.Y.Z` tag; `.github/workflows/release.yml`
  tests, packages and publishes the GitHub Release.
