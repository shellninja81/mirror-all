# Command reference

```
mirror-all <command> [options]       (or: mall <command> [options])
```

Without arguments the script prints the help. `mirror-all <command> --help`
shows the help of `config`, `exclude`, `remotes` and `repos`.

- [Common options](#common-options)
- [sync](#sync) · [mirror](#mirror) · [all](#all) · [status](#status)
- [compare](#compare) · [push](#push)
- [remotes](#remotes) · [config](#config) · [exclude](#exclude) · [repos](#repos)
- [unmirror](#unmirror) · [update](#update)
- [Environment variables](#environment-variables)

## Common options

| Option | Meaning |
|---|---|
| `-n`, `--dry-run` | Print the exact commands that change state, run only the read-only ones |
| `-v`, `--verbose` | More detail: progress messages, full lists and the git output. `-vv`: also the commands run |
| `-C`, `--repo DIR` | Repository root (default: current directory); with `repos`, the folder of the list |
| `--origin-owner OWNER` | Owner of the origin repositories: the source is the remote that points to it |
| `--origin NAME` | Source remote. Default: `origin`; if missing, the only remote other than the target one |
| `--exclude GLOB` | Skip submodules whose path matches GLOB, and their submodules (repeatable; `*` also crosses `/`) |
| `--no-submodules` | Root repository only |
| `--force` | Start even with local changes (they become warnings) |
| `--prune --force` | Exact copy of origin, even with local changes: see [Exact copy](#exact-copy---prune---force) |
| `--version` | Print the version |
| `-h`, `--help` | Show the help |

The source of each repository is, in order: the remote that points to the
origin owner (when declared), the remote named with `--origin`, `origin`, or
the only remote other than the target one. A remote that points to the target
owner is never used as the source.

## sync

Step 1, origin credentials: align the local clone with origin.

```bash
mall sync [--prune-local | --prune] [--force] [--dry-run]
```

For the root and every submodule (recursively, parent before children):

1. checks origin is reachable and reads its default branch;
2. fetches every branch and tag with prune (`refs/remotes/origin/*`, `refs/tags/*`);
3. verifies that every origin branch and tag is present locally with the same SHA;
4. updates `origin/HEAD`;
5. fast-forwards every local branch that tracks origin (the current one with
   a pull, the others without checkout); a branch whose history was rewritten
   on origin is realigned only when it holds no local-only commits;
6. updates the submodules to the commit recorded in the parent, resolving
   relative URLs against the parent's source remote.

Branches with local-only commits are never touched. Submodules declared only
on other branches are fetched into bare local copies in
`.git/mirror-all/submodules/`, so `mirror` can copy them too.

| Option | Meaning |
|---|---|
| `--prune-local` | Delete local branches whose origin branch is gone (except the current one); branches with local-only commits are first saved to a bundle in `.git/mirror-all-backup/` |
| `--prune` | Same as `--prune-local` |
| `--prune --force` | Exact copy of origin: see [Exact copy](#exact-copy---prune---force) |
| `--include-external` | Also sync submodules with an absolute URL |

`sync` does not use `gh`.

## mirror

Step 2, target credentials: copy the local origin refs to the target. Never
contacts origin.

```bash
mall mirror [--prune] [-o OWNER] [--dry-run]
```

For every repository: creates the target repository if missing (with
`--visibility`), disables GitHub Actions before the first push, adds or
updates the `target` remote, pushes branches (create/update), aligns the
default branch, pushes tags, prunes (only with `--prune`) and verifies the
target against the local refs with `git ls-remote`.

| Option | Meaning |
|---|---|
| `--prune` | Exact 1:1 copy: delete branches and tags that no longer exist on origin |
| `--name NAME` | Target repository name for the root (default: origin name) |
| `-o`, `--owner OWNER` | Target owner (default: `config target`, then the gh user) |
| `-r`, `--remote NAME` | Name of the target remote (default: `target`) |
| `--visibility V` | `private` (default), `internal` or `public` for new repositories |
| `--keep-actions` | Do not disable GitHub Actions on the target |
| `--sub-prefix PREFIX` | Prefix for submodule repository names |
| `--map PATH=NAME` | Explicit name for the submodule at PATH (repeatable) |
| `--url-template TPL` | Target URL with `{owner}` and `{name}` (default: from `gh config get git_protocol`) |
| `--include-external` | Also mirror submodules with an absolute URL (they keep pointing to their original URL) |
| `--force` | Start even with local changes: `mirror` only pushes the origin refs, so local work is never pushed |

### Exact copy (`--prune --force`)

```bash
mall sync --prune --force      # local clone == origin
mall mirror --prune --force    # target == origin
mall all --prune --force       # both
```

`sync --prune --force` makes the local clone an exact copy of origin, without
losing local work. Before the sync, in the root and in every submodule:

- git operations in progress (merge, rebase, am, cherry-pick, revert) are
  aborted;
- modified, staged and untracked files go to a stash (`git stash list`, then
  `git stash pop` to get them back); ignored files are never touched;
- a detached HEAD with commits not on origin is saved to a bundle.

Then every local branch that tracks origin is aligned to it, local-only
commits included (each branch is first saved to a bundle), every branch gone
from origin is deleted (saved to a bundle when it holds local-only commits),
a current branch gone from origin is replaced by the origin default branch,
and every submodule is checked out at the commit recorded in its parent.
Local branches without an origin upstream are left alone.

Bundles are in `.git/mirror-all-backup/` of each repository (for a submodule,
in its own git directory, e.g. `.git/modules/<path>/mirror-all-backup/`).
Restore one with:

```bash
git fetch <file.bundle> refs/heads/<branch>:refs/heads/<branch>   # a branch
git fetch <file.bundle> HEAD:refs/heads/rescue                    # a detached HEAD
```

`mirror --prune --force` runs even with local changes and leaves them alone:
it pushes only the local origin refs, so the target becomes a 1:1 copy of
origin as of the last `sync`. Use `--dry-run` first to see what would change.

In dry-run, `mirror` lists what would be created, updated, rewritten and
deleted on each target repository.

## all

`sync`, then `mirror`, with the right account for each step. `mirror` does
not run if `sync` failed. Running the script with options and no command is
the same as `all`.

## status

Read-only. For the root and every submodule:

- **local ↔ origin**: every local branch against its upstream (origin read
  live; local refs when origin is unreachable): behind, ahead, upstream gone,
  no upstream, corrupted refs;
- **origin ↔ target**: what `mirror` would create, update, rewrite (history
  rewritten or tag moved on origin) and what exists only on the target.

The default output only shows the repositories that differ; `-v` shows every
section and every branch.

## compare

```bash
mall compare                    # both directions
mall compare target origin      # what target has that origin lacks
mall compare origin target      # what origin has that target lacks
```

Fetches both sides first (branches only: local branches and the working tree
do not change), then lists for the root and every submodule the branches that
exist only on one side, the branches one side has ahead, and the diverged
ones. Each list ends with the command to run.

## push

```bash
mall push FROM TO BRANCH... [--dry-run]
mall push FROM TO --all
```

Copies branches between origin and target: `push target origin fix/x` brings
`fix/x` from the target to origin, `push origin target fix/x` the opposite.

- Both sides are fetched first.
- Plain push, never forced: the branch is created or fast-forwarded. A branch
  that TO already has ahead is skipped; a diverged branch is refused.
- Submodules first, then the root.
- A parent skips a branch that could not be pushed in one of its submodules
  (same name), and never pushes a branch that points to a submodule commit TO
  does not have.
- `--all`: every branch FROM has ahead of TO.
- After `push target origin`, run `sync` and then `mirror`.

Tags are not pushed. See [WORKFLOWS.md](WORKFLOWS.md#3-bringing-changes-back-from-the-target).

## remotes

```bash
mall remotes [check]            # which remote points to which owner
mall remotes fix [--force-origin] [--dry-run]
```

Needs both owners (`config`, `repos config`, or `--origin-owner` and `-o`).
`check` reports mismatches, such as a clone made from the target. `fix`
renames, adds or repoints remotes so that `origin` points to the origin owner
and `target` to the target owner, then points the upstream of local branches
to `origin/<branch>`. A new origin is added only after checking that it is
reachable. `--force-origin` also repoints an `origin` that points to the
target owner when a `target` remote already exists.

## config

```bash
mall config                                 # show owners, accounts, gh logins
mall config SIDE OWNER [GH_USER]            # SIDE: origin or target
mall config SIDE --user GH_USER             # account only
mall config SIDE --unset [owner|user]       # remove both, or one
```

Saved in the global git config: `mirror-all.owner.origin`,
`mirror-all.owner.target`, `mirror-all.user.origin`, `mirror-all.user.target`.
Accounts must already be logged in with `gh auth login`. The script switches
to them with `gh auth switch` for each step and restores the active account
at exit, even when interrupted.

## exclude

```bash
mall exclude [list]
mall exclude add GLOB...
mall exclude remove GLOB...
mall exclude clear
```

Permanent submodule excludes in `git config mirror-all.exclude` of the root
repository (local, never committed), or of the global config with `--global`.
They apply on top of `--exclude` to every command.

## repos

```bash
mall repos [list] | add DIR|PATTERN... | remove DIR... | clear
mall repos config [SIDE OWNER [GH_USER] | SIDE --user GH_USER | SIDE --unset [owner|user]]
mall repos sync|mirror|all|status|compare|push|remotes [options]
```

| Option | Meaning |
|---|---|
| `--only GLOB` | Only the listed repositories that match GLOB (entry as listed, or folder name; repeatable) |
| `--skip GLOB` | Skip the listed repositories that match GLOB (repeatable; wins over `--only`) |
| `--list FILE` | Use FILE instead of `.mirror-all-repos` (entries relative to its folder) |

See [MULTI-REPO.md](MULTI-REPO.md).

## unmirror

```bash
mall unmirror [--dry-run] [-y] [--local-only] [-o OWNER]
```

Deletes the target repositories (root, submodules and local copies of
submodules from other branches) and removes the local `target` remotes.

- The repositories come only from the URLs of the `target` remotes.
- Only repositories of the expected owner (`-o`, default: gh user) are deleted.
- A repository that is the origin of any repository of the tree is never deleted.
- Asks to type the owner name, unless `-y` (`--force` is the same).
- `--local-only` only removes the local remotes.
- Needs the `delete_repo` scope: `gh auth refresh -s delete_repo`.

## update

```bash
mall update [--tag vX.Y.Z] [--dry-run]
```

Downloads the release with `gh`, checks it against `SHA256SUMS.txt` and
replaces the real file of the script atomically (the `mall` symlink keeps
working). Without `gh`, run the installer again.

## Environment variables

| Variable | Meaning |
|---|---|
| `MIRROR_ALL_VERBOSITY` | Default verbosity: `0` concise, `1` like `-v`, `2` like `-vv` |
| `MIRROR_ALL_USER_ORIGIN`, `MIRROR_ALL_USER_TARGET` | gh account of each side, over `config` |
| `MIRROR_URL_TEMPLATE` | Same as `--url-template` |
| `GH_HOST` | GitHub host (default: `github.com`) |
| `NO_COLOR` | Disable colors |
| `COLUMNS` | Force the output width |
