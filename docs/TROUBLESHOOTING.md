# Troubleshooting

Run the command again with `-v` (progress and full lists) or `-vv` (also the
commands and the git output) to see what happens.

## "Local changes found: not starting"

`sync` and `mirror` refuse to start when a repository of the tree has
modified, staged or untracked files, a git operation in progress (merge,
rebase, cherry-pick) or a detached HEAD with commits that are not on origin.
Commit and push, stash or clean up, then run again. `-vv` lists the files.
`--force` turns these problems into warnings: `sync` still fetches
everything, but skips the pull of the current branch and the submodule update
in the dirty repositories.

Unpushed commits on a branch are not a problem: `sync` never moves such a
branch and only warns.

To throw the local state away and get an exact copy of origin, use
`--prune --force`: local work is saved first (stash for files, bundles in
`.git/mirror-all-backup/` for commits), see
[Exact copy](COMMANDS.md#exact-copy---prune---force).

## "ambiguous source remote"

The repository has no `origin` remote and several others. Pick the source with
`--origin NAME`, or declare the origin owner once
(`mall config origin acme-org`): the source is then the remote that points to
that owner.

## "no remote points to acme-org: 'origin' points to acme-backup (target)"

The clone was made from the target, or a submodule's `origin` was pointed to
the target (older `git submodule sync` runs did this when the current branch
tracked the target). Check and repair:

```bash
mall remotes                 # what points where, root and submodules
mall remotes fix --dry-run
mall remotes fix             # origin → origin owner, target → target owner
mall remotes fix --force-origin   # when origin and target both point to the target
```

## Submodule URLs point to the target after `git submodule sync`

Plain `git submodule sync` resolves relative URLs (`../lib-core.git`) against
the remote of the current branch's upstream. If that branch tracks the target,
every submodule ends up with `origin` = target. `mall sync` resolves relative
URLs against the parent's source remote instead and repairs submodules whose
`origin` points to the target. Avoid `git submodule sync` on such branches,
or run `mall sync` afterwards.

## "gh account 'X' (origin) is not logged in"

Log that account in once: `gh auth login`, then check with `mall config`
(it shows the logged-in accounts and the active one).

## "Missing 'delete_repo' scope"

`unmirror` needs it: `gh auth refresh -h github.com -s delete_repo`.

## "cannot disable GitHub Actions"

The target owner's policy or your permissions do not allow it. `mirror` stops
before pushing, so no workflow runs on the mirror. Fix the permissions or
accept that workflows may run, with `--keep-actions`.

## "fetch check failed: the local refs do not match origin"

Someone pushed to origin during the sync. Run `mall sync` again.

## A diverged branch in `compare` or `push`

Both sides have commits the other lacks. Nothing is forced: merge by hand,
push to origin, then `mall sync && mall mirror`. See
[WORKFLOWS.md](WORKFLOWS.md#4-diverged-branches).

## "it points to the submodule commit ... which origin does not have"

`push target origin BRANCH` refused to push a root branch whose submodule
commit is not on origin. Find the submodule branch that contains it on the
target (`mall compare target origin` lists it) and push both in one command:
`mall push target origin SUBMODULE_BRANCH BRANCH`.

## "Corrupted local ref" or "Corrupted submodule"

An interrupted fetch or a crash left empty files in `.git`. Corrupted refs
are deleted and fetched again automatically. A submodule with empty object
files is re-cloned from origin when it holds no local-only work (the old
`.git` is kept in `.git/mirror-all-backup/`); otherwise the error message
gives the commands to repair it by hand.

## Name collision on the target

Two different submodules would end up in the same target repository. Rename
one with `--map PATH=NAME` or prefix all of them with `--sub-prefix PREFIX`.
