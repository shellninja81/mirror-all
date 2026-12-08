# mirror-all

One-way mirror of a Git repository **and all of its submodules** from one
GitHub account or organization (`origin`, the single source of truth) to
another (`target`), with a safe way to bring work done on the target back.

```
origin (acme-org)  ──sync──▶  local clone  ──mirror──▶  target (acme-backup)
        ▲                                                     │
        └────────────── push target origin BRANCH ◀───────────┘
```

- **Recursive**: root, submodules, nested submodules, and submodules that
  exist only on other branches.
- **Safe by default**: refuses to start with local changes, never deletes on
  the target without `--prune`, never force-pushes back to origin, checks
  every mirror with `git ls-remote` (branches and tags 1:1).
- **Exact copy on demand**: `--prune --force` aligns the local clone and the
  target 1:1 with origin, after saving local work to a stash and bundles.
- **Two accounts, no juggling**: `sync` uses the origin credentials, `mirror`
  the target ones; with `config` the right `gh` account is switched in for
  each step and restored at the end.
- **Dry-run everywhere**: `--dry-run` prints the exact commands.
- One self-contained Bash script, with the short alias `mall`.

## Install

```bash
curl -fsSL https://github.com/shellninja81/mirror-all/releases/latest/download/install.sh | bash
```

This installs `mirror-all` and the `mall` alias into `~/.local/bin` (or
`$XDG_BIN_HOME`), after checking the SHA256 of the release. Options:
`--version X.Y.Z`, `--bin-dir DIR`, `--dry-run`:

```bash
curl -fsSL https://github.com/shellninja81/mirror-all/releases/latest/download/install.sh | bash -s -- --version 1.0.0
```

Requirements: Bash ≥ 4.4, Git ≥ 2.20, and the [GitHub CLI](https://cli.github.com/)
(`gh`) for `mirror`, `unmirror` and `update`. On macOS, install a recent Bash
with Homebrew (`brew install bash`). For HTTPS remotes, run
`gh auth setup-git` so that git uses the `gh` credentials.

Update later with `mall update` (needs `gh`) or by running the installer again.

## Quick start

```bash
cd my-app                         # a clone of acme-org/my-app, with submodules

mall sync --dry-run               # preview: what would be fetched and updated
mall sync                         # 1. local clone == origin (ORIGIN account)
mall mirror --dry-run             # preview: what would be created on the target
mall mirror                       # 2. target == local origin refs (TARGET account)
mall status                       # where things stand, read-only
```

`mirror` creates the missing repositories on the target owner (private by
default), disables GitHub Actions on them before the first push, pushes
branches and tags, aligns the default branch and verifies the result. The
target owner defaults to the authenticated `gh` user; set it once with
`mall config target acme-backup` or pass `-o acme-backup`.

Submodules with relative URLs (`../lib-core.git`) are mirrored next to the
root, so the mirror works on its own. Submodules with absolute URLs
(third-party code) are skipped unless `--include-external` is given.

## Two accounts

```bash
mall config origin acme-org work-user        # owner and gh account of origin
mall config target acme-backup backup-user   # owner and gh account of the target
mall config                                  # show them
mall all                                     # sync + mirror, right account for each step
```

Owner and account are independent: `mall config target --user backup-user`
sets only the account, `mall config origin --unset user` removes only the
account. With an origin owner set, the source of every repository is the
remote that points to it, whatever its name.

## Output

The default output is short: a header line, warnings and errors under the
repository they belong to, and a summary with one line per repository.
`-v` adds progress messages, full lists and the git output, `-vv` also the
commands run. `MIRROR_ALL_VERBOSITY=1` makes `-v` the default.

```
▶ my-app · sync · mirror-all 1.0.0

━━ Summary · my-app ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
STATE KIND  REPOSITORY  PATH        NOTE
OK    root  my-app      .           synced · 12 branches, 3 tags · default main · …
OK    sub   lib-core    libs/core   synced · 4 branches, 1 tags · default main · …
SKIP  sub   -           vendor/x    external (absolute URL)

sync      root OK · submodules 2: 1 OK, 0 FAIL, 1 SKIP

✔ Finished without errors · took 4s
```

## Bringing changes back to origin

Work sometimes happens on the target (a fix pushed to the backup account,
for example). Bring it back with `compare` and `push`, never by hand:

```bash
mall compare target origin             # what target has that origin lacks
mall push target origin fix/x -n       # preview
mall push target origin fix/x          # plain push: create or fast-forward
mall sync && mall mirror               # realign the local clone and the target
```

Both sides are fetched before comparing. Submodules are pushed before the
root, and a root branch is never pushed while it points to a submodule commit
that origin does not have. Diverged branches are never forced: merge them by
hand first. The full workflow, with the diverged case, is in
[docs/WORKFLOWS.md](docs/WORKFLOWS.md).

## Several repositories

```bash
cd ~/work                              # the folder above the repositories
mall repos add my-app 'tools-*'        # list in ~/work/.mirror-all-repos
mall repos config origin acme-org work-user
mall repos config target acme-backup backup-user
mall repos sync                        # every listed repository
mall repos mirror --prune
mall repos status
mall repos sync --only 'lib-*'         # a subset (--only/--skip, repeatable)
mall repos --list tools.repos sync     # another list in the same folder
```

See [docs/MULTI-REPO.md](docs/MULTI-REPO.md).

## Commands

| Command | What it does |
|---|---|
| `sync` | Align the local clone with origin (fetch + prune, fast-forward, submodules) |
| `mirror` | Push the local origin refs to the target and verify them |
| `all` | `sync`, then `mirror` |
| `status` | Read-only branch status: local ↔ origin ↔ target |
| `compare [FROM TO]` | Branch-by-branch comparison of origin and target |
| `push FROM TO BRANCH...` | Copy branches between origin and target (never forced) |
| `remotes [check\|fix]` | Check or repair which remote points to which owner |
| `config` | Owner and gh account of each side |
| `exclude` | Permanent submodule excludes |
| `repos` | Repository list and commands on the whole list |
| `unmirror` | Delete the target repositories and the local `target` remotes |
| `update` | Update the script from the latest release |

Every option is described in [docs/COMMANDS.md](docs/COMMANDS.md) and in
`mall <command> --help`. Common problems are in
[docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md).

## Development

```bash
shellcheck mirror-all install.sh tests/run_tests.sh tests/stubs/gh tools/package.sh
tests/run_tests.sh            # end-to-end, local bare repositories, no network
tests/run_tests.sh compare    # only the tests whose name contains "compare"
```

Releases are built by `.github/workflows/release.yml` when a `vX.Y.Z` tag is
pushed. See [CHANGELOG.md](CHANGELOG.md).

## License

MIT, see [LICENSE](LICENSE).
