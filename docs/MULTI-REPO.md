# Several repositories

`repos` drives a list of repositories together. The list is a plain text
file, `.mirror-all-repos`, in the folder **above** the repositories. That
folder must not be a git repository itself.

```
~/work/                      ← run 'mall repos ...' here (or -C ~/work)
├── .mirror-all-repos
├── my-app/
├── lib-core/
└── tools-scripts/
```

## Managing the list

```bash
cd ~/work
mall repos add my-app lib-core          # relative or absolute paths
mall repos add 'tools-*'                # quoted pattern, expanded right away
mall repos                              # list them and check they exist
mall repos remove lib-core
mall repos clear                        # delete the list
```

Each entry is one repository root (not a submodule: submodules are handled by
their parent). A pattern adds the repositories it matches now; new folders are
not picked up later, add them again.

The file looks like this and can be edited by hand:

```
# Repositories handled by mirror-all (one per line, relative to this folder)
#@origin acme-org work-user
#@target acme-backup backup-user
my-app
tools-scripts
```

## Owners and accounts for the list

```bash
mall repos config origin acme-org work-user
mall repos config target acme-backup backup-user
mall repos config                       # show them
mall repos config target --user other-user
mall repos config origin --unset user
```

They are saved as `#@origin` / `#@target` lines in the list and win over
the global `mall config`. `-` as owner means "not set, account only".

## Running a command on every repository

```bash
mall repos sync
mall repos mirror --prune
mall repos all --dry-run
mall repos status
mall repos compare target origin
mall repos push target origin fix/x
mall repos remotes fix
```

Each repository runs in turn with the same options; a failure does not stop
the others. A project summary closes the run, with the exit code 1 when at
least one repository failed:

```
━━ Project summary · /home/me/work ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
STATE REPOSITORY     NOTE
OK    my-app         sync root OK · submodules 2: 2 OK, 0 FAIL, 0 SKIP
OK    tools-scripts  sync root OK · submodules 0: 0 OK, 0 FAIL, 0 SKIP

2 repositories: 2 OK, 0 FAIL
```

## Only some repositories

```bash
mall repos sync --only my-app                  # just one
mall repos mirror --only 'lib-*' --only my-app # repeatable
mall repos status --skip tools-scripts         # all but one
```

`--only` and `--skip` take a glob that matches the entry as listed or its
folder name (`*` also crosses `/`). `--skip` wins over `--only`. A glob that
matches nothing is reported, so a typo does not go unnoticed. They apply to
`sync`, `mirror`, `all`, `status`, `compare`, `push` and `remotes`; the
submodule option `--exclude` is a different thing.

## Several lists (projects)

```bash
cd ~/work
mall repos --list tools.repos add tools-scripts
mall repos --list tools.repos config target acme-backup backup-user
mall repos --list tools.repos sync
mall repos sync --list ~/work/tools.repos      # from anywhere
```

`--list FILE` uses FILE instead of `.mirror-all-repos`, for every `repos`
action. Entries are relative to the folder of FILE, and each list keeps its
own owners and accounts.

`unmirror` never runs on the list: run it inside each repository.

Inside a repository, `sync`, `mirror`, ... work on that repository only,
even when a list exists in a parent folder.
