# Workflows

`origin` is the single source of truth. The target is a copy: `mirror` makes
it match origin, and `push target origin` brings work done on the target back
to origin. Examples use the short alias `mall`.

## 1. First mirror

```bash
git clone --recurse-submodules git@github.com:acme-org/my-app.git
cd my-app
mall config origin acme-org work-user        # once per machine
mall config target acme-backup backup-user

mall all --dry-run                           # preview both steps
mall all                                     # sync with work-user, mirror with backup-user
```

`mirror` creates `acme-backup/my-app` and one repository per submodule
(`acme-backup/lib-core`, ...), private by default, with GitHub Actions
disabled before the first push.

## 2. Keeping the target up to date

```bash
mall sync                    # origin → local clone
mall mirror                  # local clone → target (create and update only)
mall mirror --prune          # also delete on the target what origin deleted
mall all --prune --force     # exact copy everywhere, local work saved first
mall status                  # what differs, read-only
```

`sync` never touches branches with local-only commits and refuses to start
with local changes (`--force` turns them into warnings; `--prune --force`
saves them to a stash and bundles and makes an exact copy). `mirror` never
contacts origin: it copies the refs fetched by the last `sync`.

## 3. Bringing changes back from the target

Someone fixed a bug directly on the target, on branch `fix/login`, maybe
with a change in the `libs/core` submodule too.

```bash
mall compare target origin
```

```
▸ my-app (root)
      target → origin fix/login · only on target
      → target → origin: mall push target origin fix/login
▸ lib-core (libs/core)
      target → origin fix/login · target has 2 more commits
```

`compare` fetches both sides first (branches only, nothing else changes), so
it sees origin as it is now, not as it was at the last `sync`.

```bash
mall push target origin fix/login --dry-run   # the exact git push commands
mall push target origin fix/login             # submodules first, then the root
mall sync                                     # the local branches pick it up
mall mirror                                   # the target is realigned
```

What `push` guarantees:

- **Plain push, never forced.** A branch is created on origin or
  fast-forwarded. If origin has commits the target lacks, it stops.
- **Submodules first.** Every submodule is pushed before its parent, so the
  commits a root branch points to are already on origin.
- **No dangling submodule commits.** A root branch that points to a submodule
  commit origin does not have (for example a commit on a submodule branch
  with another name) is not pushed: push that submodule branch in the same
  command, e.g. `mall push target origin wip fix/login`.
- **Same name, blocked together.** If a submodule branch could not be pushed,
  the parent repository skips the branch with the same name.
- **Right account.** With `config`, origin is fetched with the origin
  account and the push uses the account of the receiving side.

`--all` pushes every branch the source side has ahead of the other one:
`mall push target origin --all`.

Tags are not pushed back: they flow from origin to the target only.

## 4. Diverged branches

When both sides moved, `compare` shows the branch as diverged:

```
      ⚠ diverged   main · origin +1, target +2 · merge by hand
      → diverged: in the root, on BRANCH run git merge target/BRANCH (or rebase), git push origin BRANCH, then mall sync and mall mirror
```

Merge it by hand in the local clone, push to origin, then realign:

```bash
git switch main
git merge target/main          # or: git rebase target/main
git push origin main
mall sync && mall mirror
```

For a submodule, do the same inside the submodule first, then commit the new
submodule commit in the parent and push the parent.

## 5. Starting over

```bash
mall unmirror --dry-run        # which target repositories would be deleted
mall unmirror                  # asks to type the owner name to confirm
```

`unmirror` only deletes repositories that the `target` remotes point to,
never one that is the origin of any repository of the tree, and never touches
origin or the working tree.
