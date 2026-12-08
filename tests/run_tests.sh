#!/usr/bin/env bash
#
# run_tests.sh: end-to-end tests of mirror-all (sync, mirror, unmirror, update, ...).
#
# Everything is local, without network or GitHub:
#   - origin and targets are bare repositories in a temporary folder;
#   - `gh` is replaced by tests/stubs/gh (targets in $GHSTUB/<owner>/<repo>.git);
#   - MIRROR_URL_TEMPLATE makes mirror-all push to those targets;
#   - git uses an isolated global config (identity, protocol.file.allow, ...).
#
# Usage: tests/run_tests.sh [FILTER]   (FILTER = substring of the test name)
# Exit code 0 only if every test passes.

set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
MIRROR="$ROOT/mirror-all"
FILTER=${1:-}

if [[ -t 1 && -z ${NO_COLOR:-} ]]; then
    C_RED=$'\033[0;31m' C_GREEN=$'\033[0;32m' C_BOLD=$'\033[1m' C_NC=$'\033[0m'
else
    C_RED='' C_GREEN='' C_BOLD='' C_NC=''
fi
export NO_COLOR=1   # script output without colors: easier to compare
unset COLUMNS       # free-width layout; test_narrow_terminal sets it
export MIRROR_ALL_VERBOSITY=1   # detailed output by default; test_concise_output checks level 0

TMP_ROOT=$(mktemp -d)
trap 'rm -rf "$TMP_ROOT"' EXIT

PASSED=0
FAILED=0
declare -a FAILURES=()
CURRENT_TEST=""

# ASSERTIONS
# ASSERZIONI
# =============================================================================
pass() { PASSED=$((PASSED + 1)); }
fail() {
    FAILED=$((FAILED + 1))
    FAILURES+=("$CURRENT_TEST: $*")
    printf '  %s✗ %s%s\n' "$C_RED" "$*" "$C_NC"
}
assert_eq() {      # assert_eq EXPECTED ACTUAL DESCRIPTION
    if [[ $1 == "$2" ]]; then pass; else fail "$3 (expected: '$1', got: '$2')"; fi
}
assert_rc() {      # assert_rc EXPECTED ACTUAL DESCRIPTION
    assert_eq "$1" "$2" "$3: exit code"
}
assert_contains() {  # assert_contains TEXT SUBSTRING DESCRIPTION
    if [[ $1 == *"$2"* ]]; then pass; else fail "$3 (missing: '$2')"; printf '%s\n' "$1" | tail -n 15 | sed 's/^/      | /'; fi
}
assert_not_contains() {
    if [[ $1 != *"$2"* ]]; then pass; else fail "$3 (present: '$2')"; fi
}
assert_true() {    # assert_true DESCRIPTION CMD...
    local desc=$1; shift
    if "$@"; then pass; else fail "$desc"; fi
}

# =============================================================================
# FIXTURE
# =============================================================================
# Layout (relative URLs as in real projects):
#   app (root, default main)
#   ├── corelib -> ../lib-core.git
#   │   └── third_party/protobuf -> ../protobuf.git
#   │       └── third_party/benchmark -> ABSOLUTE URL (to skip)
#   └── tools -> ../tools.git (update = none)
# In app: branches feature, old; tags v1, v-old; .gitignore with build/.
setup_fixture() {
    T="$TMP_ROOT/$1"
    mkdir -p "$T/src" "$T/gh" "$T/bin" "$T/nogh" "$T/home"

    # git isolated from the user/machine config
    export HOME="$T/home"
    export GIT_CONFIG_NOSYSTEM=1
    export GIT_CONFIG_GLOBAL="$T/home/.gitconfig"
    git config --global user.name test
    git config --global user.email test@example.com
    git config --global init.defaultBranch main
    git config --global protocol.file.allow always
    git config --global advice.detachedHead false
# gh: working stub in bin/, stub that always fails in nogh/
    # gh: working stub in bin/, stub that always fails in nogh/
    cp "$ROOT/tests/stubs/gh" "$T/bin/gh"
    chmod +x "$T/bin/gh"
    printf '#!/bin/sh\necho "gh $*" >> "%s/nogh/calls.log"\nexit 1\n' "$T" > "$T/nogh/gh"
    chmod +x "$T/nogh/gh"
    export GHSTUB="$T/gh"
    export MIRROR_URL_TEMPLATE="$T/gh/{owner}/{name}.git"
    unset STUB_SCOPES STUB_ACTIONS_FAIL STUB_USER STUB_ACCOUNTS
S="$T/src"   # origin bare repos + working copies of whoever "works on origin" (w/)
    W="$S/work"  # the workspace the script runs on
    W="$S/work"  # the workspace the script runs on
    local r
    for r in benchmark protobuf lib-core tools app; do
        git init -q --bare "$S/$r.git"
        git clone -q "$S/$r.git" "$S/w/$r" 2>/dev/null
        git -C "$S/w/$r" commit -q --allow-empty -m "init $r"
        git -C "$S/w/$r" push -q origin main
    done
    (
        cd "$S/w/protobuf" || exit 1
        git submodule -q add "$S/benchmark.git" third_party/benchmark
        git commit -qm "add benchmark"
        git push -q origin main
    )
    (
        cd "$S/w/lib-core" || exit 1
        git submodule -q add ../protobuf.git third_party/protobuf
        git commit -qm "add protobuf"
        git push -q origin main
    )
    (
        cd "$S/w/app" || exit 1
        git submodule -q add ../lib-core.git corelib
        git submodule -q add ../tools.git tools
        git config -f .gitmodules submodule.tools.update none
        echo "build/" > .gitignore
        git add -A
        git commit -qm "add submodules"
        git branch feature
        git branch old
        git tag v1
        git tag -a v-old -m "annotated tag"
        git push -q origin main feature old v1 v-old
    )
    git clone -q --recurse-submodules "$S/app.git" "$W" 2>/dev/null
    git -C "$W" branch -q --track feature origin/feature
}

# Script runs: OUT = output (stdout+stderr), RC = exit code.
# No --exclude: benchmark (absolute URL) must be skipped automatically.
run_sync()   { OUT=$(PATH="$T/nogh:$PATH" "$MIRROR" sync -C "$W" "$@" 2>&1); RC=$?; }
run_mirror() { OUT=$(PATH="$T/bin:$PATH" "$MIRROR" mirror -C "$W" "$@" 2>&1); RC=$?; }
run_all()    { OUT=$(PATH="$T/bin:$PATH" "$MIRROR" -C "$W" "$@" 2>&1); RC=$?; }
run_unmirror() { OUT=$(PATH="$T/bin:$PATH" "$MIRROR" unmirror -C "$W" "$@" 2>&1 </dev/null); RC=$?; }

# Refs of a repo (branches and tags, without HEAD and without peeled ^{})
refs_of() { git ls-remote "$1" | grep -v -e 'HEAD$' -e '\^{}$' | sort; }
same_refs() { [[ "$(refs_of "$1")" == "$(refs_of "$2")" ]]; }
dest() { printf '%s/gh/me/%s.git\n' "$T" "$1"; }

# Overall local state of the workspace (to check that a dry-run changes nothing)
snapshot() {
    local p
    for p in . corelib corelib/third_party/protobuf; do
        git -C "$W/$p" for-each-ref
        git -C "$W/$p" rev-parse HEAD
        git -C "$W/$p" remote -v
    done | cksum
}

# Make origin unreachable keeping the repo names (as when only the target
# credentials are available); origin_online restores it.
declare -A SAVED_ORIGIN=()
origin_offline() {
    local p url
    for p in . corelib corelib/third_party/protobuf; do
        url=$(git -C "$W/$p" remote get-url origin)
        SAVED_ORIGIN[$p]=$url
        git -C "$W/$p" remote set-url origin "$T/unreachable/$(basename "$url")"
    done
}
origin_online() {
    local p
    for p in "${!SAVED_ORIGIN[@]}"; do
        git -C "$W/$p" remote set-url origin "${SAVED_ORIGIN[$p]}"
    done
}

# Changes on origin used by several tests:
#   app: new commit on main and feature, branch "never-fetched", branch old and tag
#        v-old deleted, tag v2; new lib-core commit recorded.
#   lib-core: default renamed main -> trunk.
#   protobuf: new commit, recorded in lib-core.
change_origin() {
    (
        set -e
        cd "$S/w/protobuf"
        git commit -q --allow-empty -m "pb 2"
        git push -q origin main

        cd "$S/w/lib-core"
        git submodule -q update --init
        git -C third_party/protobuf pull -q origin main
        git add third_party/protobuf
        git commit -qm "bump protobuf"
        git push -q origin main
        git push -q origin main:trunk
        git -C "$S/lib-core.git" symbolic-ref HEAD refs/heads/trunk
        git push -q origin :main

        cd "$S/w/app"
        git pull -q origin main
        git submodule -q update --init corelib
        git -C corelib fetch -q origin
        git -C corelib checkout -q origin/trunk
        git add corelib
        echo "new" > new.txt
        git add new.txt
        git commit -qm "bump lib-core + file"
        git push -q origin main
        git checkout -q -B feature origin/feature
        git commit -q --allow-empty -m "feature 2"
        git push -q origin feature
        git branch never-fetched
        git push -q origin never-fetched :old
        git tag v2
        git push -q origin v2 :refs/tags/v-old
        git checkout -q main
    )
}

# =============================================================================
# TESTS
# =============================================================================

test_help_and_version() {
    OUT=$("$MIRROR" --version 2>&1); RC=$?
    assert_rc 0 "$RC" "mirror-all --version"
    assert_eq "mirror-all dev" "$OUT" "development version"
    OUT=$("$MIRROR" --help 2>&1); RC=$?
    assert_rc 0 "$RC" "--help"
    assert_contains "$OUT" "Usage: mirror-all <command> [options]" "--help: usage"
    local c
    for c in sync mirror all unmirror status compare push remotes config exclude repos update; do
        assert_contains "$OUT" "  $c " "--help shows the command $c"
    done
    OUT=$(cd "$TMP_ROOT" && "$MIRROR" 2>&1); RC=$?
    assert_rc 0 "$RC" "no arguments: exit 0"
    assert_contains "$OUT" "Examples:" "no arguments: help with the examples"
    assert_contains "$OUT" "mirror --prune --dry-run" "no arguments: command examples"
    assert_not_contains "$OUT" "Pre-flight" "no arguments: no operation"
    OUT=$("$MIRROR" positional-name 2>&1); RC=$?
    assert_rc 1 "$RC" "positional argument refused"
    assert_contains "$OUT" "--name" "suggests --name"
}

test_clean_check_refuses() {
    setup_fixture clean

    touch "$W/new-untracked.txt"
    run_sync -n
    assert_rc 1 "$RC" "untracked file in the root"
    assert_contains "$OUT" "modified, staged or untracked files" "untracked file message"
    rm "$W/new-untracked.txt"

    echo x > "$W/corelib/third_party/protobuf/f.txt"
    git -C "$W/corelib/third_party/protobuf" add f.txt
    run_sync -n
    assert_rc 1 "$RC" "staged file in a nested submodule"
    assert_contains "$OUT" "corelib/third_party/protobuf:" "names the submodule"
    git -C "$W/corelib/third_party/protobuf" rm -q --cached f.txt
    rm "$W/corelib/third_party/protobuf/f.txt"

    # Script copied into the workspace root and ignored: allowed
    cp "$MIRROR" "$W/"
    printf 'mirror-all\n' >> "$W/.git/info/exclude"
    run_sync -n
    assert_rc 0 "$RC" "script in the root but ignored"
    rm "$W/mirror-all"

    mkdir -p "$W/build" && touch "$W/build/a.o"
    run_sync -n
    assert_rc 0 "$RC" "file ignored by .gitignore allowed"
    assert_contains "$OUT" "No local changes" "no changes found"
    rm -rf "$W/build"

    # Unpushed commits on a branch tracking origin: not blocking, sync leaves it alone
    git -C "$W" checkout -q feature
    git -C "$W" commit -q --allow-empty -m "local only"
    git -C "$W" checkout -q main
    local feature_local
    feature_local=$(git -C "$W" rev-parse feature)
    git -C "$S/w/app" fetch -q origin
    git -C "$S/w/app" checkout -q -B feature origin/feature
    git -C "$S/w/app" commit -q --allow-empty -m "feature ahead on origin"
    git -C "$S/w/app" push -q origin feature
    git -C "$S/w/app" checkout -q main
    run_sync
    assert_rc 0 "$RC" "unpushed commit does not block"
    assert_contains "$OUT" "branch 'feature' has 1 local-only commits (upstream origin/feature): sync leaves it alone" "unpushed commit warning"
    assert_eq "$feature_local" "$(git -C "$W" rev-parse feature)" "branch with unpushed commits unchanged"
    git -C "$W" branch -q -f feature origin/feature

    # Local commits on a branch WITHOUT upstream: sync leaves it alone, warning only
    git -C "$W" checkout -q -b local-no-upstream
    git -C "$W" commit -q --allow-empty -m "local work"
    git -C "$W" checkout -q main
    run_sync
    assert_rc 0 "$RC" "branch without upstream with local commits does not block"
    assert_contains "$OUT" "branch 'local-no-upstream' has 1 local-only commits (no upstream)" "branch without upstream warning"
    git -C "$W" branch -q -D local-no-upstream

    # Upstream deleted on origin ([gone]) and then recreated with the same name:
    # the check does not block (no upstream before the fetch) and sync must not
    # overwrite the local branch after the fetch.
    git -C "$W" checkout -q -b ephemeral
    git -C "$W" commit -q --allow-empty -m "ephemeral base"
    git -C "$W" push -q -u origin ephemeral
    git -C "$W" commit -q --allow-empty -m "ephemeral local only"
    git -C "$W" checkout -q main
    git -C "$S/app.git" update-ref -d refs/heads/ephemeral
    git -C "$W" fetch -q --prune origin
    local before_eff
    before_eff=$(git -C "$W" rev-parse ephemeral)
    run_sync -n
    assert_rc 0 "$RC" "upstream [gone] with local commits does not block"
    assert_contains "$OUT" "Local branch 'ephemeral': origin/ephemeral no longer exists on origin, left unchanged (--prune-local deletes it)" "upstream gone warning"
    git -C "$S/w/app" fetch -q origin
    git -C "$S/w/app" checkout -q -B ephemeral origin/main
    git -C "$S/w/app" commit -q --allow-empty -m "ephemeral recreated on origin"
    git -C "$S/w/app" push -q origin ephemeral
    git -C "$S/w/app" checkout -q main
    run_sync
    assert_rc 0 "$RC" "sync with the upstream recreated"
    assert_contains "$OUT" "Local branch 'ephemeral': 2 local-only commits, left unchanged" "branch with local commits protected"
    assert_eq "$before_eff" "$(git -C "$W" rev-parse ephemeral)" "local branch not overwritten"
    git -C "$W" branch -q -D ephemeral
    git -C "$S/w/app" push -q origin :ephemeral
    git -C "$S/w/app" branch -q -D ephemeral
    git -C "$W" fetch -q --prune origin

    git -C "$W" rev-parse HEAD > "$W/.git/MERGE_HEAD"
    run_sync -n
    assert_rc 1 "$RC" "merge in progress"
    assert_contains "$OUT" "git operation in progress (MERGE_HEAD)" "merge in progress message"
    rm "$W/.git/MERGE_HEAD"

    touch "$W/n.txt"
    run_mirror -n
    assert_rc 1 "$RC" "mirror (and dry-run) refuses too"
    rm "$W/n.txt"
}

test_sync() {
    setup_fixture sync
    change_origin

    local before
    before=$(snapshot)
    run_sync -n
    assert_rc 0 "$RC" "sync dry-run"
    assert_contains "$OUT" "Fetch preview" "fetch preview"
    assert_contains "$OUT" "Pull (current branch) 'main'" "dry-run computed on the real origin state"
    assert_eq "$before" "$(snapshot)" "dry-run changes nothing"

    run_sync
    assert_rc 0 "$RC" "sync"
    assert_contains "$(head -n1 <<<"$OUT")" "▶ src/app · sync" "first line: repository name"
    assert_contains "$OUT" "Folder:            $W" "folder in the header"
    assert_contains "$OUT" "Summary · src/app" "repository name in the summary"
    assert_contains "$OUT" "✔ Finished without errors" "final verdict"
    assert_eq "" "$(cat "$T/nogh/calls.log" 2>/dev/null)" "sync does not use gh"
    assert_contains "$OUT" "Pull (current branch) 'main' ← origin/main" "pull of the current branch"
    assert_contains "$OUT" "Fetch check:" "fetch check"
    assert_eq "$(git -C "$S/app.git" rev-parse main)" "$(git -C "$W" rev-parse main)" "local main == origin"
    assert_eq "new" "$(cat "$W/new.txt" 2>/dev/null)" "working tree updated"
    assert_eq "$(git -C "$S/app.git" rev-parse feature)" "$(git -C "$W" rev-parse feature)" "non-current local branch updated"
    assert_true "never-fetched branch present as origin/*" git -C "$W" show-ref -q --verify refs/remotes/origin/never-fetched
    assert_true "branch deleted on origin removed from origin/*" bash -c "! git -C '$W' show-ref -q --verify refs/remotes/origin/old"
    assert_eq "$(git -C "$S/app.git" tag | sort)" "$(git -C "$W" tag | sort)" "local tags == origin (v-old removed, v2 added)"
    assert_eq "origin/trunk" "$(git -C "$W/corelib" symbolic-ref --short refs/remotes/origin/HEAD)" "default renamed in the submodule"
    assert_eq "$(git -C "$W" rev-parse HEAD:corelib)" "$(git -C "$W/corelib" rev-parse HEAD)" "submodule on the recorded commit"
    assert_eq "$(git -C "$W/corelib" rev-parse HEAD:third_party/protobuf)" \
              "$(git -C "$W/corelib/third_party/protobuf" rev-parse HEAD)" "nested submodule on the recorded commit"
    assert_eq "" "$(git -C "$W" status --porcelain)" "clean working tree"
    assert_contains "$OUT" "▸ tools — SKIP: update = none" "update = none skipped"
    assert_contains "$OUT" "▸ corelib/third_party/protobuf/third_party/benchmark — SKIP: external submodule" "external submodule skipped automatically"

    run_sync
    assert_contains "$OUT" "Current branch 'main': already up to date" "second run: already up to date"
}

test_sync_force() {
    setup_fixture force
    change_origin
    local pb="$W/corelib/third_party/protobuf"
    touch "$W/untracked.txt"
    git -C "$W" checkout -q feature
    git -C "$W" commit -q --allow-empty -m "local only on feature"
    git -C "$W" checkout -q main
    echo local > "$pb/modified.txt"
    local main_before feature_before pb_head_before
    main_before=$(git -C "$W" rev-parse main)
    feature_before=$(git -C "$W" rev-parse feature)
    pb_head_before=$(git -C "$pb" rev-parse HEAD)

    run_sync
    assert_rc 1 "$RC" "stops without --force"
    assert_contains "$OUT" "--force" "suggests --force"

    run_sync --force
    assert_rc 0 "$RC" "sync --force"
    assert_contains "$OUT" "--force: going on" "--force warning"
    assert_true "new origin branch fetched" git -C "$W" show-ref -q --verify refs/remotes/origin/never-fetched
    assert_eq "$(git -C "$S/app.git" tag | sort)" "$(git -C "$W" tag | sort)" "tags aligned"
    assert_eq "$main_before" "$(git -C "$W" rev-parse main)" "current branch not pulled (modified working tree)"
    assert_contains "$OUT" "no pull (--force)" "pull skipped"
    assert_eq "$feature_before" "$(git -C "$W" rev-parse feature)" "branch with local-only commits intact"
    assert_true "untracked file intact" test -f "$W/untracked.txt"
    assert_eq "local" "$(cat "$pb/modified.txt")" "file in the submodule intact"
    assert_eq "$pb_head_before" "$(git -C "$pb" rev-parse HEAD)" "checkout of the modified submodule intact"
    assert_contains "$OUT" "Submodule update skipped: local changes (--force)" "submodule update skipped"
    assert_true "fetch done in the modified submodule too" \
        git -C "$pb" merge-base --is-ancestor "$(git -C "$S/protobuf.git" rev-parse main)" refs/remotes/origin/main

    run_mirror --force -n
    assert_rc 0 "$RC" "mirror --force with local changes"
}

test_exact_sync_and_mirror() {
    setup_fixture exact
    run_sync >/dev/null
    run_mirror --prune >/dev/null
    change_origin
    local pb="$W/corelib/third_party/protobuf"
    # Local work of every kind:
    #   root: untracked file, local-only commit on 'feature', current branch
    #         'old' (deleted on origin) with a local-only commit and a merge
    #         in progress, branch 'mine' without upstream;
    #   corelib: detached HEAD with a commit not on origin;
    #   protobuf: modified tracked file.
    touch "$W/untracked.txt"
    git -C "$W" checkout -q feature
    git -C "$W" commit -q --allow-empty -m "local only on feature"
    git -C "$W" branch -q mine
    git -C "$W" checkout -q -b old --track origin/old
    git -C "$W" commit -q --allow-empty -m "local only on old"
    git -C "$W" merge -q --no-ff --no-commit feature >/dev/null 2>&1
    git -C "$W/corelib" commit -q --allow-empty -m "local only, detached"
    echo local >> "$pb/.gitmodules"
    assert_true "merge in progress" test -f "$W/.git/MERGE_HEAD"
    local feature_sha old_sha corelib_sha before
    feature_sha=$(git -C "$W" rev-parse feature)
    old_sha=$(git -C "$W" rev-parse old)
    corelib_sha=$(git -C "$W/corelib" rev-parse HEAD)

    run_sync --prune
    assert_rc 1 "$RC" "sync --prune without --force stops on local changes"
    assert_contains "$OUT" "--prune --force makes an exact copy" "suggests --prune --force"

    before=$(snapshot)
    run_sync --prune --force -n
    assert_rc 0 "$RC" "sync --prune --force dry-run"
    assert_eq "$before" "$(snapshot)" "dry-run changes nothing"
    assert_true "dry-run keeps the untracked file" test -f "$W/untracked.txt"

    run_sync --prune --force
    assert_rc 0 "$RC" "sync --prune --force"
    assert_contains "$OUT" "--prune --force: going on" "exact copy warning"
    assert_contains "$OUT" "saved to a stash" "stash announced"
    assert_contains "$OUT" "root: abort the merge in progress" "merge aborted"
    assert_true "no merge in progress" test ! -e "$W/.git/MERGE_HEAD"
    assert_contains "$OUT" "switching to 'main'" "leaves the branch gone from origin"
    assert_eq "main" "$(git -C "$W" symbolic-ref --short HEAD)" "current branch is the origin default"
    assert_eq "$(git -C "$S/app.git" rev-parse main)" "$(git -C "$W" rev-parse main)" "main aligned"
    assert_eq "$(git -C "$S/app.git" rev-parse feature)" "$(git -C "$W" rev-parse feature)" "feature with local-only commits realigned"
    assert_true "branch gone from origin deleted" bash -c "! git -C '$W' show-ref -q --verify refs/heads/old"
    assert_true "branch without upstream kept" git -C "$W" show-ref -q --verify refs/heads/mine
    assert_eq "$(git -C "$S/app.git" tag | sort)" "$(git -C "$W" tag | sort)" "tags aligned"
    assert_eq "" "$(git -C "$W" status --porcelain --ignore-submodules=none)" "root clean, submodules on the recorded commits"
    assert_eq "" "$(git -C "$pb" status --porcelain)" "protobuf clean"
    assert_contains "$(git -C "$W" stash show --include-untracked --name-only 2>/dev/null)" "untracked.txt" "untracked file in the root stash"
    assert_contains "$(git -C "$pb" stash show --name-only 2>/dev/null)" ".gitmodules" "modified file in the protobuf stash"
    local b
    b=$(find "$W/.git/mirror-all-backup" -name 'feature-*.bundle' | head -n1)
    assert_contains "$(git -C "$W" bundle list-heads "$b" 2>/dev/null)" "$feature_sha refs/heads/feature" "feature saved to a bundle"
    b=$(find "$W/.git/mirror-all-backup" -name 'old-*.bundle' | head -n1)
    assert_contains "$(git -C "$W" bundle list-heads "$b" 2>/dev/null)" "$old_sha refs/heads/old" "old saved to a bundle"
    b=$(find "$W/.git/modules/corelib/mirror-all-backup" -name 'detached-HEAD-*.bundle' | head -n1)
    assert_contains "$(git -C "$W" bundle list-heads "$b" 2>/dev/null)" "$corelib_sha HEAD" "detached corelib commit saved to a bundle"

    # The local copy is now clean: a plain sync has nothing to object to.
    run_sync
    assert_rc 0 "$RC" "plain sync after the exact copy"

    # mirror --prune --force: runs with local changes, target == origin 1:1
    touch "$W/untracked.txt"
    git -C "$W/corelib" commit -q --allow-empty -m "local again"
    run_mirror --prune
    assert_rc 1 "$RC" "mirror --prune stops on local changes"
    run_mirror --prune --force
    assert_rc 0 "$RC" "mirror --prune --force"
    assert_contains "$OUT" "local work is never pushed" "mirror --force message"
    assert_true "app: target == origin" same_refs "$S/app.git" "$(dest app)"
    assert_true "lib-core: target == origin" same_refs "$S/lib-core.git" "$(dest lib-core)"
    assert_true "protobuf: target == origin" same_refs "$S/protobuf.git" "$(dest protobuf)"
    assert_true "mirror leaves local work alone" test -f "$W/untracked.txt"
}

test_sync_detects_incomplete_fetch() {
    setup_fixture fakefetch
    # fake git that downloads nothing: the check must notice
    mkdir -p "$T/fakegit"
    # shellcheck disable=SC2016  # "$@" must stay literal in the generated script
    printf '#!/bin/sh\nfor a in "$@"; do [ "$a" = fetch ] && exit 0; done\nexec %s "$@"\n' "$(command -v git)" > "$T/fakegit/git"
    chmod +x "$T/fakegit/git"
    git -C "$S/w/app" branch new-on-origin
    git -C "$S/w/app" push -q origin new-on-origin
    OUT=$(PATH="$T/fakegit:$T/nogh:$PATH" "$MIRROR" sync -C "$W" --no-submodules 2>&1); RC=$?
    assert_rc 1 "$RC" "incomplete fetch"
    assert_contains "$OUT" "not aligned locally: branch new-on-origin" "missing branch reported"
    assert_contains "$OUT" "fetch check failed" "check FAILs"
}

test_mirror_without_and_with_prune() {
    setup_fixture mirror
    run_sync >/dev/null
    origin_offline   # mirror must never contact origin

    run_mirror
    assert_rc 0 "$RC" "first mirror"
    assert_contains "$(head -n1 <<<"$OUT")" "/app · mirror" "mirror: first line with the repository name"
    local r
    for r in app lib-core protobuf; do
        assert_true "$r: target == origin" same_refs "$S/$r.git" "$(dest "$r")"
    done
    assert_true "no HEAD branch on the target" bash -c "! git ls-remote '$(dest app)' | grep -q 'refs/heads/HEAD'"
    assert_true "external submodule not created" test ! -d "$(dest benchmark)"
    assert_true "update=none submodule not created" test ! -d "$(dest tools)"
    assert_contains "$OUT" "verified" "check after the push"
    assert_eq "3" "$(sort -u "$T/gh/actions.log" | grep -c .)" "Actions disabled by default on 3 repos"
    : > "$T/gh/actions.log"
    run_mirror --keep-actions
    assert_rc 0 "$RC" "mirror with --keep-actions"
    assert_eq "" "$(cat "$T/gh/actions.log")" "--keep-actions leaves Actions alone"

    # Changes on origin: sync with the origin credentials, then mirror offline
    origin_online
    change_origin
    run_sync >/dev/null
    assert_rc 0 "$RC" "sync after the changes"
    origin_offline

    local d
    d=$(dest app)
    git -C "$d" update-ref refs/heads/stale "$(git -C "$d" rev-parse main)"

    run_mirror
    assert_rc 0 "$RC" "mirror without prune"
    assert_true "without prune: old stays" git -C "$d" show-ref -q --verify refs/heads/old
    assert_true "without prune: v-old stays" git -C "$d" show-ref -q --verify refs/tags/v-old
    assert_true "without prune: never-fetched created" git -C "$d" show-ref -q --verify refs/heads/never-fetched
    assert_contains "$OUT" "stay on the target" "reports the extra refs"

    local before
    before=$(refs_of "$d")
    run_mirror -n --prune
    assert_rc 0 "$RC" "preview with prune"
    assert_contains "$OUT" "✘ delete    branch stale" "preview: deletes stale"
    assert_contains "$OUT" "✘ delete    branch old" "preview: deletes old"
    assert_contains "$OUT" "✘ delete    tag v-old" "preview: deletes v-old"
    assert_not_contains "$OUT" "verified" "dry-run does not claim verified"
    assert_eq "$before" "$(refs_of "$d")" "dry-run does not change the target"

    run_mirror --prune
    assert_rc 0 "$RC" "mirror with prune"
    for r in app lib-core protobuf; do
        assert_true "$r: with prune target == origin 1:1" same_refs "$S/$r.git" "$(dest "$r")"
    done
    assert_eq "trunk" "$(git -C "$(dest lib-core)" symbolic-ref --short HEAD)" "default renamed on the target"
    assert_contains "$OUT" "verified 1:1" "1:1 check"
    origin_online
}

test_mirror_verify_detects_mismatch() {
    setup_fixture verify
    run_sync >/dev/null
    run_mirror --no-submodules >/dev/null
    local d sha
    d=$(dest app)
    sha=$(git -C "$d" rev-parse main)
    # "disobedient" target: the prune deletes "zombie", the hook recreates it
    git -C "$d" update-ref refs/heads/zombie "$sha"
    printf '#!/bin/sh\ngit update-ref refs/heads/zombie %s\n' "$sha" > "$d/hooks/post-receive"
    chmod +x "$d/hooks/post-receive"
    run_mirror --no-submodules --prune
    assert_rc 1 "$RC" "check failed"
    assert_contains "$OUT" "extra or different on the target: branch zombie" "difference listed"
}

test_mirror_preflight_and_failures() {
    setup_fixture preflight
    run_sync >/dev/null

    run_mirror -n
    assert_rc 0 "$RC" "absolute URL: no error"
    assert_contains "$OUT" "External, not mirrored: corelib/third_party/protobuf/third_party/benchmark" "external reported in the pre-flight"
    assert_contains "$OUT" "▸ corelib/third_party/protobuf/third_party/benchmark — SKIP: external submodule (absolute URL)" "external skipped"

    run_mirror --include-external -n
    assert_contains "$OUT" "External submodule mirrored (--include-external)" "--include-external warns"

    git -C "$W/corelib" submodule deinit -q -f third_party/protobuf
    run_mirror
    assert_rc 1 "$RC" "submodule not initialized"
    assert_contains "$OUT" "not initialized (run 'sync' first)" "suggests sync"
    run_sync >/dev/null

    export STUB_ACTIONS_FAIL=1
    run_mirror --no-submodules -o other
    run_mirror --no-submodules -o other
    unset STUB_ACTIONS_FAIL
    assert_rc 1 "$RC" "Actions cannot be disabled"
    assert_contains "$OUT" "cannot disable GitHub Actions" "Actions message"
    assert_eq "" "$(git ls-remote "$T/gh/other/app.git" 2>/dev/null | grep refs/heads/ || true)" "no push without Actions disabled"
}

test_external_and_exclude_options() {
    setup_fixture options
    # --include-external: benchmark (absolute URL) is synced and mirrored too
    run_sync --include-external
    assert_rc 0 "$RC" "sync --include-external"
    assert_contains "$OUT" "▸ benchmark (corelib/third_party/protobuf/third_party/benchmark)" "sync includes the external one"
    run_mirror --include-external
    assert_rc 0 "$RC" "mirror --include-external"
    assert_true "external mirrored" same_refs "$S/benchmark.git" "$(dest benchmark)"

    # --exclude: excludes one of "our" submodules and everything inside it
    rm -rf "$T/gh/me"
    run_sync --exclude corelib/third_party/protobuf
    assert_rc 0 "$RC" "sync --exclude"
    assert_contains "$OUT" "▸ corelib/third_party/protobuf — SKIP: excluded (--exclude)" "sync skips the excluded one"
    run_mirror --exclude corelib/third_party/protobuf
    assert_rc 0 "$RC" "mirror --exclude"
    assert_true "excluded one not created" test ! -d "$(dest protobuf)"
    assert_true "content of the excluded one not created" test ! -d "$(dest benchmark)"
    assert_true "the rest is mirrored" same_refs "$S/lib-core.git" "$(dest lib-core)"

    # git config mirror-all.exclude: permanent exclude, without --exclude
    rm -rf "$T/gh/me"
    git -C "$W" config --add mirror-all.exclude '*third_party/*'
    run_sync
    assert_rc 0 "$RC" "sync with mirror-all.exclude"
    assert_contains "$OUT" "--exclude *third_party/* (git config)" "banner: exclude from git config"
    assert_contains "$OUT" "▸ corelib/third_party/protobuf — SKIP: excluded (--exclude)" "sync skips third_party"
    run_mirror
    assert_rc 0 "$RC" "mirror with mirror-all.exclude"
    assert_true "third_party not created" test ! -d "$(dest protobuf)"
    assert_true "the rest is mirrored (config)" same_refs "$S/lib-core.git" "$(dest lib-core)"
    run_mirror -n --exclude '*third_party/*'
    assert_rc 0 "$RC" "same glob from CLI and config"
    assert_not_contains "$OUT" "(git config)" "glob already given on the CLI: not duplicated"
    OUT=$(PATH="$T/bin:$PATH" "$MIRROR" status -C "$W" 2>&1); RC=$?
    assert_contains "$OUT" "--exclude *third_party/* (git config)" "status uses the config"
    git -C "$W" config --unset-all mirror-all.exclude

    # 'exclude' command: help, add, list, remove, clear
    OUT=$("$MIRROR" exclude --help 2>&1); RC=$?
    assert_rc 0 "$RC" "exclude --help"
    assert_contains "$OUT" "exclude add '*third_party/*'" "exclude help with examples"
    OUT=$("$MIRROR" exclude -C "$W" 2>&1); RC=$?
    assert_rc 0 "$RC" "exclude without an action = list"
    assert_contains "$OUT" "none · add one with" "empty list"
    OUT=$("$MIRROR" exclude add '*third_party/*' -C "$W" -n 2>&1); RC=$?
    assert_contains "$OUT" "[DRY]" "exclude add in dry-run"
    assert_eq "" "$(git -C "$W" config --get-all mirror-all.exclude)" "dry-run: config unchanged"
    OUT=$("$MIRROR" exclude add '*third_party/*' 'tools/' -C "$W" 2>&1); RC=$?
    assert_rc 0 "$RC" "exclude add"
    assert_eq $'*third_party/*\ntools' "$(git -C "$W" config --get-all mirror-all.exclude)" "globs saved (without trailing /)"
    OUT=$("$MIRROR" exclude add '*third_party/*' -C "$W" 2>&1)
    assert_contains "$OUT" "Already present: *third_party/*" "duplicate ignored"
    OUT=$("$MIRROR" exclude list -C "$W" 2>&1); RC=$?
    assert_rc 0 "$RC" "exclude list"
    assert_contains "$OUT" "corelib/third_party/protobuf" "list shows the excluded submodules"
    OUT=$("$MIRROR" exclude remove '*third_party/*' -C "$W" 2>&1); RC=$?
    assert_rc 0 "$RC" "exclude remove (glob with special characters)"
    assert_eq "tools" "$(git -C "$W" config --get-all mirror-all.exclude)" "only that glob removed"
    OUT=$("$MIRROR" exclude clear -C "$W" 2>&1); RC=$?
    assert_rc 0 "$RC" "exclude clear"
    assert_eq "" "$(git -C "$W" config --get-all mirror-all.exclude)" "all removed"
    OUT=$("$MIRROR" exclude add -C "$W" 2>&1); RC=$?
    assert_rc 1 "$RC" "exclude add without a glob"
    OUT=$("$MIRROR" exclude bogus -C "$W" 2>&1); RC=$?
    assert_rc 2 "$RC" "unknown action"
}

test_all_in_one() {
    setup_fixture all
    change_origin
    run_all --prune
    assert_rc 0 "$RC" "sync + mirror in one go"
    assert_contains "$OUT" "sync      root OK" "sync summary"
    assert_contains "$OUT" "mirror    root OK" "mirror summary"
    local r
    for r in app lib-core protobuf; do
        assert_true "$r: target == origin" same_refs "$S/$r.git" "$(dest "$r")"
    done

    # explicit 'all' command: same behaviour
    OUT=$(PATH="$T/bin:$PATH" "$MIRROR" all -C "$W" --prune -n 2>&1); RC=$?
    assert_rc 0 "$RC" "all command"
    assert_contains "$OUT" "mirror    root OK" "all: sync + mirror"
}

test_prune_local_and_report() {
    setup_fixture prunelocal
    run_sync >/dev/null
    run_mirror >/dev/null
    # branch tracking origin, with one local-only commit; then deleted on origin
    git -C "$W" checkout -q -b ephemeral
    git -C "$W" commit -q --allow-empty -m "base"
    git -C "$W" push -q -u origin ephemeral
    git -C "$W" commit -q --allow-empty -m "local only"
    git -C "$W" checkout -q main
    git -C "$S/app.git" update-ref -d refs/heads/ephemeral
    # branch tracking origin and deleted, without local-only commits
    git -C "$W" branch -q --track clean origin/feature
    git -C "$S/w/app" push -q origin feature:clean-remote
    git -C "$W" fetch -q origin
    git -C "$W" branch -q -u origin/clean-remote clean
    git -C "$S/app.git" update-ref -d refs/heads/clean-remote
    local ephemeral_sha
    ephemeral_sha=$(git -C "$W" rev-parse ephemeral)

    # status: reads origin live, so it sees the upstream gone even with stale local refs
    OUT=$(PATH="$T/nogh:$PATH" "$MIRROR" status -C "$W" --no-submodules 2>&1); RC=$?
    assert_rc 0 "$RC" "status"
    assert_contains "$(head -n1 <<<"$OUT")" "▶ src/app · status" "status: header"
    assert_contains "$OUT" "ephemeral · origin/ephemeral no longer exists · 1 local-only commits" "status: upstream gone with local commits"
    assert_contains "$OUT" "local origin/* refs no longer exist on origin" "status: stale refs"
    assert_contains "$OUT" "to create 2" "status: comparison with the target"
    assert_contains "$OUT" "sync --prune-local" "status: suggests --prune-local"
    assert_eq "" "$(cat "$T/nogh/calls.log" 2>/dev/null)" "status does not use gh"

    # sync without --prune-local: warns and leaves everything
    run_sync --no-submodules
    assert_rc 0 "$RC" "sync without --prune-local"
    assert_true "branch ephemeral still there" git -C "$W" show-ref -q --verify refs/heads/ephemeral

    # --prune-local in dry-run: nothing changes
    run_sync --no-submodules --prune-local -n
    assert_contains "$OUT" "Delete local branch 'ephemeral'" "dry-run lists the deletion"
    assert_true "dry-run does not delete" git -C "$W" show-ref -q --verify refs/heads/ephemeral

    # real --prune-local: deletes, with a backup only for branches with local-only commits
    run_sync --no-submodules --prune-local
    assert_rc 0 "$RC" "sync --prune-local"
    assert_true "ephemeral deleted" bash -c "! git -C '$W' show-ref -q --verify refs/heads/ephemeral"
    assert_true "clean deleted" bash -c "! git -C '$W' show-ref -q --verify refs/heads/clean"
    local bundle
    bundle=$(find "$W/.git/mirror-all-backup" -name 'ephemeral-*.bundle' | head -n1)
    assert_true "backup created" test -f "$bundle"
    assert_contains "$(git -C "$W" bundle list-heads "$bundle" 2>/dev/null)" "$ephemeral_sha refs/heads/ephemeral" "backup restorable with the same commit"
    assert_eq "1" "$(find "$W/.git/mirror-all-backup" -name '*.bundle' | grep -c .)" "no backup for the branch without local commits"

    # the current branch is never deleted
    git -C "$W" checkout -q -b current
    git -C "$W" push -q -u origin current
    git -C "$W" commit -q --allow-empty -m "local"
    git -C "$S/app.git" update-ref -d refs/heads/current
    run_sync --no-submodules --prune-local
    assert_true "current branch not deleted" git -C "$W" show-ref -q --verify refs/heads/current
    git -C "$W" checkout -q main
}

# long_lines MAX TEXT: lines of TEXT longer than MAX characters (UTF-8)
long_lines() (
    LC_ALL=C.UTF-8
    while IFS= read -r line; do
        (( ${#line} <= $1 )) || printf '%s\n' "$line"
    done <<<"$2"
)

test_narrow_terminal() {
    setup_fixture narrow
    run_sync >/dev/null
    change_origin
    # Free width (output to a pipe, COLUMNS not set): table on one line
    run_sync -n
    assert_rc 0 "$RC" "sync dry-run"
    assert_contains "$OUT" "pull pending" "dry-run: pull pending, not done"
    assert_contains "$OUT" "branches to update:" "dry-run: branches to update"
    assert_not_contains "$OUT" "pulled" "dry-run: no 'pulled'"
    assert_contains "$OUT" "STATE KIND  REPOSITORY" "table header"
    assert_contains "$OUT" "  NOTE" "free width: NOTE column"

    # Narrow terminal: no line of the summary and of the status exceeds COLUMNS
    OUT=$(COLUMNS=70 PATH="$T/nogh:$PATH" "$MIRROR" sync -n -C "$W" 2>&1); RC=$?
    assert_rc 0 "$RC" "sync dry-run, 70 columns"
    assert_contains "$OUT" "REPOSITORY · path · note" "70 columns: compact layout"
    assert_eq "" "$(long_lines 70 "$(sed -n '/Summary/,$p' <<<"$OUT")")" "70 columns: summary within the width"
    assert_contains "$OUT" "  SKIP: external submodule" "70 columns: SKIP reason wrapped"

    run_sync >/dev/null
    run_mirror >/dev/null
    OUT=$(COLUMNS=70 PATH="$T/nogh:$PATH" "$MIRROR" status -C "$W" 2>&1); RC=$?
    assert_rc 0 "$RC" "status, 70 columns"
    assert_eq "" "$(long_lines 70 "$(sed -n '/Branch status/,$p' <<<"$OUT")")" "70 columns: status within the width"
    assert_contains "$OUT" "in sync" "70 columns: counts present"
}

# Submodules declared only on a branch other than the checked-out one:
#   app, branch with-extra: libs/extra -> ../extra.git (branches main, dev; tag e1)
#     extra, main: deep -> ../deep.git (nested, also only on that branch)
#   app, branch with-external: vendor/x -> absolute URL (not mirrored)
#   app, branch other-path: corelib also in alt/rg (same repo: already covered)
add_branch_submodules() {
    local r
    for r in deep extra ext; do
        git init -q --bare "$S/$r.git"
        git clone -q "$S/$r.git" "$S/w/$r" 2>/dev/null
        git -C "$S/w/$r" commit -q --allow-empty -m "init $r"
        git -C "$S/w/$r" push -q origin main
    done
    (
        set -e
        cd "$S/w/extra"
        git submodule -q add ../deep.git deep
        git commit -qm "add deep"
        git branch dev
        git tag e1
        git push -q origin main dev e1

        cd "$S/w/app"
        git checkout -q -b with-extra
        git submodule -q add ../extra.git libs/extra
        git commit -qm "add extra"
        git push -q origin with-extra
        git checkout -q main
        git checkout -q -b with-external
        git submodule -q add "$S/ext.git" vendor/x
        git commit -qm "add external"
        git push -q origin with-external
        git checkout -q main
        git checkout -q -b other-path
        git submodule -q add ../lib-core.git alt/rg
        git commit -qm "same repo, other path"
        git push -q origin other-path
        git checkout -q main
    ) >/dev/null 2>&1
}

test_branch_only_submodules() {
    setup_fixture branchsub
    add_branch_submodules
    local cache="$W/.git/mirror-all/submodules"

    # dry-run: lists the submodule, creates nothing
    run_sync >/dev/null    # brings the new app branches locally
    rm -rf "$cache"
    run_sync -n
    assert_rc 0 "$RC" "sync dry-run"
    assert_contains "$OUT" "Submodules only on other branches" "dry-run: section of the submodules of other branches"
    assert_contains "$OUT" "libs/extra @with-extra" "dry-run: submodule of the branch with-extra"
    assert_contains "$OUT" "would create the local copy · 2 branches, 1 tags" "dry-run: preview of the local copy"
    assert_true "dry-run: no local copy" test ! -e "$cache"

    # real sync: local bare copy, for the nested submodule too
    run_sync
    assert_rc 0 "$RC" "sync with submodules of other branches"
    assert_contains "$OUT" "deep @main" "nested submodule in the local copy"
    assert_not_contains "$OUT" "vendor/x" "external submodule of other branches ignored"
    assert_not_contains "$OUT" "alt/rg" "same repo on another path: already covered"
    local extra_dir deep_dir
    extra_dir=$(find "$cache" -maxdepth 1 -name 'extra-*.git' | head -n1)
    deep_dir=$(find "$cache" -maxdepth 1 -name 'deep-*.git' | head -n1)
    assert_true "local copy of extra" test -d "$extra_dir"
    assert_true "local copy of deep" test -d "$deep_dir"
    assert_eq "true" "$(git -C "$extra_dir" rev-parse --is-bare-repository)" "bare local copy"
    assert_true "dev branch of extra in the copy" git -C "$extra_dir" show-ref -q --verify refs/remotes/origin/dev
    assert_true "tag e1 of extra in the copy" git -C "$extra_dir" show-ref -q --verify refs/tags/e1
    assert_true "working tree unchanged: no libs/extra" test ! -e "$W/libs/extra"

    # origin changes: sync updates the local copy
    git -C "$S/w/extra" commit -q --allow-empty -m "extra 2"
    git -C "$S/w/extra" push -q origin main
    run_sync
    assert_eq "$(git -C "$S/extra.git" rev-parse main)" "$(git -C "$extra_dir" rev-parse refs/remotes/origin/main)" \
        "sync updates the local copy"

    # mirror: repos created and mirrored 1:1
    run_mirror --prune
    assert_rc 0 "$RC" "mirror with submodules of other branches"
    assert_true "extra mirrored 1:1" same_refs "$S/extra.git" "$(dest extra)"
    assert_true "deep mirrored 1:1" same_refs "$S/deep.git" "$(dest deep)"
    assert_true "external not mirrored" test ! -e "$(dest ext)"
    assert_true "alt/rg not duplicated" test ! -e "$(dest rg)"
    assert_eq "$(dest extra)" "$(git -C "$extra_dir" remote get-url target)" "target remote in the local copy"
    assert_contains "$(git -C "$(dest app)" ls-remote --heads . 2>/dev/null)" "refs/heads/with-extra" "branch with-extra mirrored"

    # status: includes the local copy
    OUT=$(PATH="$T/nogh:$PATH" "$MIRROR" status -C "$W" 2>&1); RC=$?
    assert_contains "$OUT" "libs/extra @with-extra" "status: submodule of other branches"
    assert_contains "$OUT" "Local copy" "status: shows the local copy"

    # unmirror: also deletes the repos of the submodules of other branches
    run_unmirror -y
    assert_rc 0 "$RC" "unmirror"
    assert_true "extra deleted" test ! -e "$(dest extra)"
    assert_true "deep deleted" test ! -e "$(dest deep)"
    assert_true "local copy kept" test -d "$extra_dir"
}

# Source remote with a name other than 'origin' (e.g. a clone with -o acme):
# if it is the only remote besides the target one, it is the source; with
# several candidates --origin is needed; never a remote of the target owner.
test_source_remote() {
    setup_fixture srcremote
    change_origin
    git -C "$W" remote rename origin acme

    run_sync
    assert_rc 0 "$RC" "sync with a single remote 'acme'"
    assert_contains "$OUT" "Source: remote 'acme' ($S/app.git)" "source announced"
    assert_true "fetch into refs/remotes/acme/*" git -C "$W" show-ref --verify --quiet refs/remotes/acme/feature
    assert_true "no refs/remotes/origin" test -z "$(git -C "$W" for-each-ref refs/remotes/origin/)"

    run_mirror --prune
    assert_rc 0 "$RC" "mirror with a single remote 'acme'"
    local r
    for r in app lib-core protobuf; do
        assert_true "$r: target == origin" same_refs "$S/$r.git" "$(dest "$r")"
    done

    run_all -n
    assert_rc 0 "$RC" "target present: 'acme' stays the only candidate"
    OUT=$(PATH="$T/bin:$PATH" "$MIRROR" status -C "$W" 2>&1); RC=$?
    assert_rc 0 "$RC" "status with 'acme'"
    assert_contains "$OUT" "Local ↔ acme" "status on the remote 'acme'"

    git -C "$W" remote add other "$S/tools.git"
    run_sync -n
    assert_rc 1 "$RC" "several remotes without origin"
    assert_contains "$OUT" "ambiguous source remote: no 'origin' and several remotes (acme, other): pick one with --origin NAME" "ambiguity message"
    run_sync -n --origin acme
    assert_rc 0 "$RC" "--origin solves the ambiguity"
    git -C "$W" remote remove other

    OUT=$(PATH="$T/bin:$PATH" "$MIRROR" mirror -C "$W" --origin x --remote x 2>&1); RC=$?
    assert_rc 1 "$RC" "--origin equal to --remote"
    assert_contains "$OUT" "--origin and --remote cannot name the same remote" "--origin/--remote message"

    # The target with another name is never taken as the source
    git -C "$W" remote remove target
    git -C "$W" remote set-url acme "$(dest app)"
    run_mirror -n
    assert_rc 1 "$RC" "source on the target owner"
    assert_contains "$OUT" "remote 'acme' points to the target owner 'me': it cannot be the source" "source = target message"
    git -C "$W" remote set-url acme "$S/app.git"
}

# The script copied into the working tree (./mirror-all in the root) does not
# block the local changes check: it is excluded in .git/info/exclude.
test_exclude_own_script() {
    setup_fixture selfexcl
    local ex="$W/.git/info/exclude"
    run_sync -n
    assert_not_contains "$(cat "$ex" 2>/dev/null)" "mirror-all" "script outside the repo: exclude unchanged"

    cp "$MIRROR" "$W/mirror-all"
    OUT=$(PATH="$T/nogh:$PATH" "$W/mirror-all" sync -C "$W" -n 2>&1); RC=$?
    assert_rc 0 "$RC" "dry-run with the script in the root"
    assert_contains "$OUT" "[DRY]    append_line $ex /mirror-all" "dry-run: command printed"
    assert_not_contains "$(cat "$ex" 2>/dev/null)" "/mirror-all" "dry-run: exclude not written"

    OUT=$(PATH="$T/nogh:$PATH" "$W/mirror-all" sync -C "$W" 2>&1); RC=$?
    assert_rc 0 "$RC" "sync with the script in the root"
    assert_contains "$OUT" "Hiding the script from git status: /mirror-all" "exclude announced"
    assert_eq 1 "$(grep -cxF '/mirror-all' "$ex")" "line added to .git/info/exclude"
    assert_eq "" "$(git -C "$W" status --porcelain --ignore-submodules=all)" "clean git status"

    OUT=$(PATH="$T/nogh:$PATH" "$W/mirror-all" sync -C "$W" 2>&1); RC=$?
    assert_rc 0 "$RC" "second sync"
    assert_not_contains "$OUT" "Hiding the script" "already excluded: no new line"
    assert_eq 1 "$(grep -cxF '/mirror-all' "$ex")" "line not duplicated"

    # Tracked: no exclude
    sed -i '/^\/mirror-all$/d' "$ex"
    git -C "$W" add mirror-all
    git -C "$W" commit -qm "tracked script"
    OUT=$(PATH="$T/nogh:$PATH" "$W/mirror-all" sync -C "$W" -n 2>&1); RC=$?
    assert_not_contains "$OUT" "Hiding the script" "tracked script: not excluded"
    assert_not_contains "$(cat "$ex")" "/mirror-all" "tracked script: exclude unchanged"
}

# Repository list (.mirror-all-repos) in the folder above the repos, which is
# not a repository: relative or absolute paths, or patterns. 'repos sync|mirror|
# all|status' run on the list; 'sync', 'mirror', ... only inside a repository.
test_project_repos() {
    setup_fixture project
    local P="$T/proj"
    mkdir -p "$P"
    mv "$W" "$P/app-work"
    W="$P/app-work"
    git clone -q "$S/tools.git" "$P/tools-work"
    git clone -q "$S/protobuf.git" "$T/outside-protobuf"
    mkdir -p "$P/non-repo"
    pj() { OUT=$(cd "$P" && PATH="$T/${PJ_BIN:-bin}:$PATH" "$MIRROR" "$@" 2>&1); RC=$?; }

    pj repos --help
    assert_rc 0 "$RC" "repos --help"
    assert_contains "$OUT" "repos add 'lib-*'" "help with examples"
    assert_contains "$OUT" "repos sync" "help with repos sync"
    pj repos
    assert_contains "$OUT" "none · add them with" "empty list"
    pj repos sync
    assert_rc 1 "$RC" "repos sync without a list"
    assert_contains "$OUT" "No repositories in $P/.mirror-all-repos" "empty list message"

    pj repos add app-work "$T/outside-protobuf" -n
    assert_contains "$OUT" "[DRY]" "repos add in dry-run"
    assert_true "dry-run: list not created" test ! -f "$P/.mirror-all-repos"
    pj repos add app-work/ "$T/outside-protobuf"
    assert_rc 0 "$RC" "repos add relative and absolute"
    pj repos add 'tools-*' app-work
    assert_contains "$OUT" "The pattern 'tools-*' matches 1 repositories." "pattern expanded right away"
    assert_contains "$OUT" "Added: tools-work" "the pattern adds the single repos"
    assert_contains "$OUT" "Already listed: app-work" "duplicate ignored"
    assert_eq "app-work|$T/outside-protobuf|tools-work" "$(grep -v '^#' "$P/.mirror-all-repos" | paste -sd'|' -)" "list saved (no patterns)"
    pj repos add '*'
    assert_contains "$OUT" "Already listed: tools-work" "pattern: the ones already listed are skipped"
    assert_not_contains "$OUT" "non-repo" "pattern: non-git folders are ignored"
    assert_eq 3 "$(grep -vc '^#' "$P/.mirror-all-repos")" "no duplicates"
    pj repos add non-repo
    assert_rc 1 "$RC" "add of a non-git folder"
    assert_contains "$OUT" "not a git repository: non-repo" "non-git message"
    pj repos add app-work/corelib
    assert_rc 1 "$RC" "add of a submodule"
    assert_contains "$OUT" "a submodule of $W" "submodule message"
    printf 'tools-*\n' >> "$P/.mirror-all-repos"   # list from an earlier version
    pj repos
    assert_contains "$OUT" "PATTERN tools-* → 1 repositories (dynamic, old format" "old-format pattern reported"
    pj repos remove 'tools-*'

    # Without 'repos' the list does not count: outside a repository it is an error
    PJ_BIN=nogh pj sync
    assert_rc 1 "$RC" "sync in the folder of the list (not a repository)"
    assert_contains "$OUT" "is not inside a git working tree (for the repositories of a list: mirror-all repos sync)" "sync suggests repos sync"
    assert_not_contains "$OUT" "▶ Project" "sync does not use the list"

    PJ_BIN=nogh pj repos sync
    assert_rc 0 "$RC" "repos sync"
    assert_contains "$OUT" "▶ Project $P · sync · 3 repositories" "project header"
    assert_contains "$OUT" "3 repositories: 3 OK, 0 FAIL" "project summary"
    pj repos mirror --prune
    assert_rc 0 "$RC" "repos mirror"
    local r
    for r in app lib-core tools protobuf; do
        assert_true "$r: target == origin" same_refs "$S/$r.git" "$(dest "$r")"
    done
    pj repos -n mirror --visibility private
    assert_rc 0 "$RC" "repos mirror with options before and after"
    assert_contains "$OUT" "▶ Project $P · mirror · dry-run · 3 repositories" "repos mirror in dry-run"
    pj repos status
    assert_rc 0 "$RC" "repos status"
    assert_contains "$OUT" "3 repositories: 3 OK, 0 DIFF, 0 FAIL" "repos status: all in sync"
    pj repos compare target origin
    assert_rc 0 "$RC" "repos compare"
    assert_contains "$OUT" "▶ Project $P · compare · 3 repositories" "repos compare runs on the list"
    assert_contains "$OUT" "3 repositories: 3 OK, 0 DIFF, 0 FAIL" "repos compare: summary with DIFF"
    git -C "$S/w/app" commit -q --allow-empty -m "new on origin"
    git -C "$S/w/app" push -q origin main
    pj repos status
    assert_rc 0 "$RC" "repos status with differences"
    assert_contains "$OUT" "3 repositories: 2 OK, 1 DIFF, 0 FAIL" "project summary with DIFF"
    assert_contains "$OUT" "status root DIFF · submodules" "note with the repository outcome"

    # --only / --skip: a subset of the list (entry as listed or folder name)
    pj repos status --only 'tools-*'
    assert_rc 0 "$RC" "repos --only"
    assert_contains "$OUT" "· 1 repositories" "--only: one repository"
    assert_contains "$OUT" "Repository tools-work" "--only: the matching one"
    assert_not_contains "$OUT" "Repository app-work" "--only: not the others"
    pj repos status --skip app-work --skip 'outside-*'
    assert_contains "$OUT" "· 1 repositories" "--skip twice, also on an absolute entry"
    assert_contains "$OUT" "Repository tools-work" "--skip: what is left"
    pj repos status --only 'app-*' --only 'tools-*' --skip tools-work
    assert_contains "$OUT" "· 1 repositories" "--skip wins over --only"
    assert_contains "$OUT" "Repository app-work" "--only twice minus --skip"
    pj repos status --only nothing-like-this
    assert_rc 1 "$RC" "--only that matches nothing"
    assert_contains "$OUT" "No listed repository matches 'nothing-like-this'." "--only: typo reported"
    assert_contains "$OUT" "No listed repository left after --only/--skip" "--only: nothing left"
    pj repos status --only 'tools-*' --skip typo
    assert_contains "$OUT" "No listed repository matches 'typo'." "--skip: typo reported"
    PJ_BIN=nogh pj repos sync -n --only app-work
    assert_rc 0 "$RC" "--only with sync"
    assert_contains "$OUT" "1 repositories: 1 OK, 0 FAIL" "--only: summary of the subset"
    pj repos add tools-work --only x
    assert_rc 1 "$RC" "--only with a list action"
    assert_contains "$OUT" "not to 'repos add'" "--only with a list action: message"
    OUT=$(cd "$W" && PATH="$T/nogh:$PATH" "$MIRROR" sync -n --skip x 2>&1); RC=$?
    assert_rc 1 "$RC" "--skip without repos"
    assert_contains "$OUT" "for submodules use --exclude" "--skip without repos: message"

    # --list FILE: a second list (project) next to the default one
    pj repos --list second.repos add tools-work
    assert_rc 0 "$RC" "repos --list add"
    assert_eq "tools-work" "$(grep -v '^#' "$P/second.repos" | paste -sd'|' -)" "--list: second list saved"
    assert_eq 3 "$(grep -vc '^#' "$P/.mirror-all-repos")" "--list: default list untouched"
    pj repos --list second.repos config target acme-backup backup-user
    assert_contains "$(cat "$P/second.repos")" "#@target acme-backup backup-user" "--list: config in the second list"
    pj repos --list second.repos config target --unset
    OUT=$(cd "$T" && PATH="$T/bin:$PATH" "$MIRROR" repos status --list "$P/second.repos" 2>&1); RC=$?
    assert_rc 0 "$RC" "repos --list with an absolute path, from another folder"
    assert_contains "$OUT" "▶ Project $P · status · 1 repositories" "--list: the second list runs"
    pj repos --list missing/x.repos status
    assert_rc 1 "$RC" "--list in a missing folder"
    assert_contains "$OUT" "Folder not found: missing" "--list: missing folder message"
    OUT=$(cd "$W" && PATH="$T/nogh:$PATH" "$MIRROR" sync -n --list x 2>&1); RC=$?
    assert_rc 1 "$RC" "--list without repos"
    OUT=$(PATH="$T/nogh:$PATH" "$MIRROR" repos sync -C "$P" -n 2>&1); RC=$?
    assert_rc 0 "$RC" "repos sync -C"
    pj repos unmirror
    assert_rc 1 "$RC" "repos unmirror refused"
    assert_contains "$OUT" "unmirror never runs on the repository list" "repos unmirror message"
    pj repos boh
    assert_rc 2 "$RC" "repos: unknown action"
    pj --all-repos sync
    assert_rc 2 "$RC" "--all-repos no longer exists"

    # A repo gone: FAIL, the others go on
    mv "$T/outside-protobuf" "$T/moved-away"
    PJ_BIN=nogh pj repos sync
    assert_rc 1 "$RC" "missing repo: exit code 1"
    assert_contains "$OUT" "3 repositories: 2 OK, 1 FAIL" "the others go on"
    mv "$T/moved-away" "$T/outside-protobuf"

    # Inside a repository: 'sync' works on that one only, even with a list;
    # 'repos add' and 'repos sync' are refused.
    cp "$P/.mirror-all-repos" "$W/.mirror-all-repos"
    printf '/.mirror-all-repos
' >> "$W/.git/info/exclude"
    OUT=$(cd "$W" && PATH="$T/nogh:$PATH" "$MIRROR" sync -n 2>&1); RC=$?
    assert_rc 0 "$RC" "sync inside a repository with a list"
    assert_not_contains "$OUT" "▶ Project" "inside a repository: just that one"
    OUT=$(cd "$W" && PATH="$T/nogh:$PATH" "$MIRROR" repos sync -n 2>&1); RC=$?
    assert_rc 1 "$RC" "repos sync inside a repository"
    assert_contains "$OUT" "is inside the git repository $W" "repos sync inside a repo message"
    OUT=$(cd "$W" && PATH="$T/nogh:$PATH" "$MIRROR" repos add ../tools-work 2>&1); RC=$?
    assert_rc 1 "$RC" "repos add inside a repository"
    rm "$W/.mirror-all-repos"

    pj repos remove "$T/outside-protobuf" tools-work app-work
    assert_rc 0 "$RC" "repos remove"
    assert_eq "" "$(grep -v '^#' "$P/.mirror-all-repos")" "empty list after remove"
    pj repos clear
    assert_true "repos clear deletes the file" test ! -f "$P/.mirror-all-repos"
    unset -f pj
}

# config: owner and gh account of the two sides (git config --global), independent;
# the accounts are activated with 'gh auth switch' for the right step and
# restored at exit.
test_config() {
    setup_fixture config
    export STUB_ACCOUNTS="me alice"
    echo me > "$GHSTUB/active"
    su_run() { OUT=$(PATH="$T/bin:$PATH" "$MIRROR" "$@" 2>&1); RC=$?; }

    su_run config --help
    assert_rc 0 "$RC" "config --help"
    assert_contains "$OUT" "config target acme-backup backup-user" "help with examples"
    su_run config
    assert_contains "$OUT" "origin  owner -" "no owner set"
    assert_contains "$OUT" "gh account (active account)" "no account set"
    assert_contains "$OUT" "active: me" "active account shown"
    OUT=$(PATH="$T/nogh:$PATH" "$MIRROR" config 2>&1); RC=$?
    assert_rc 0 "$RC" "config with gh not logged in"
    assert_contains "$OUT" "logged in: none" "config: no gh login"
    assert_not_contains "$OUT" "Unexpected error" "config: no error without gh login"

    # Without accounts set: no switch
    run_sync
    assert_rc 0 "$RC" "sync without config"
    assert_not_contains "$OUT" "gh account for" "no account change"

    # Only the account, without owner (owner and account are independent)
    su_run config origin --user alice
    assert_rc 0 "$RC" "config origin --user"
    assert_eq "alice" "$(git config --global --get mirror-all.user.origin)" "origin account saved"
    assert_eq "" "$(git config --global --get mirror-all.owner.origin)" "--user does not set the owner"
    su_run config target --user me -n
    assert_contains "$OUT" "[DRY]" "config in dry-run"
    assert_eq "" "$(git config --global --get mirror-all.user.target)" "dry-run: config unchanged"
    su_run config target --user me
    assert_eq "me" "$(git config --global --get mirror-all.user.target)" "target account saved"
    su_run config boh x
    assert_rc 2 "$RC" "unknown side"
    su_run config origin x --user y z
    assert_rc 1 "$RC" "too many arguments"
    su_run status --user x
    assert_rc 1 "$RC" "--user only for config"

    OUT=$(PATH="$T/bin:$PATH" "$MIRROR" sync -C "$W" 2>&1); RC=$?
    assert_rc 0 "$RC" "sync with config"
    assert_contains "$OUT" "gh account for origin: alice" "sync activates the origin account"
    assert_contains "$OUT" "gh account restored: me" "account restored"
    assert_eq "me" "$(cat "$GHSTUB/active")" "active account as before"

    run_all
    assert_rc 0 "$RC" "all with config"
    assert_contains "$OUT" "gh account for origin: alice" "all: origin"
    assert_contains "$OUT" "gh account for target: me" "all: target"
    assert_true "mirror on the target account" same_refs "$S/app.git" "$(dest app)"
    assert_eq "me" "$(cat "$GHSTUB/active")" "all: account restored"

    echo alice > "$GHSTUB/active"
    OUT=$(PATH="$T/bin:$PATH" "$MIRROR" status -C "$W" 2>&1); RC=$?
    assert_rc 0 "$RC" "status with config"
    assert_contains "$OUT" "gh account for target: me" "status: target part"
    assert_contains "$OUT" "gh account restored: alice" "status: restore"
    assert_eq "alice" "$(cat "$GHSTUB/active")" "status: starting account"
    echo me > "$GHSTUB/active"

    su_run config origin --user bob
    assert_contains "$OUT" "is not logged in to gh" "account not logged in warning"
    OUT=$(PATH="$T/bin:$PATH" "$MIRROR" sync -C "$W" 2>&1); RC=$?
    assert_rc 1 "$RC" "sync with an account not logged in"
    assert_contains "$OUT" "gh account 'bob' (origin) is not logged in" "account not logged in message"
    assert_eq "me" "$(cat "$GHSTUB/active")" "no change if the account is missing"

    # Owner and account together; --unset of one or both
    su_run config origin src alice
    assert_eq "src|alice" "$(git config --global --get mirror-all.owner.origin)|$(git config --global --get mirror-all.user.origin)" "owner + account"
    su_run config target src
    assert_rc 1 "$RC" "same owner on both sides"
    su_run config target me
    su_run config
    assert_contains "$OUT" "origin  owner src" "config shows the owner"
    assert_contains "$OUT" "gh account alice" "config shows the account"
    su_run config origin --unset user
    assert_eq "src|" "$(git config --global --get mirror-all.owner.origin)|$(git config --global --get mirror-all.user.origin)" "--unset user: the owner stays"
    su_run config origin --unset
    assert_eq "|" "$(git config --global --get mirror-all.owner.origin)|$(git config --global --get mirror-all.user.origin)" "--unset: both removed"
    su_run config target --unset owner
    assert_eq "|me" "$(git config --global --get mirror-all.owner.target)|$(git config --global --get mirror-all.user.target)" "--unset owner: the account stays"
    su_run config target --unset

    # Keys of an earlier version: warning with the command to migrate
    git config --global mirror-all.owner.personal me
    su_run config
    assert_contains "$OUT" "Ignoring settings of an earlier version" "old keys warning"
    assert_contains "$OUT" "config target me && git config --global --unset mirror-all.owner.personal" "migration command"
    git config --global --unset mirror-all.owner.personal
    unset STUB_ACCOUNTS
    unset -f su_run
}

# Invoked through the 'mall' symlink: help and version show the name of the
# symlink.
test_mall_alias() {
    setup_fixture alias
    mkdir -p "$T/links"
    ln -s "$MIRROR" "$T/links/mall"
    OUT=$("$T/links/mall" --version 2>&1); RC=$?
    assert_rc 0 "$RC" "mall --version"
    assert_eq "mall dev" "$OUT" "version with the name of the symlink"
    OUT=$("$T/links/mall" --help 2>&1)
    assert_contains "$OUT" "Usage: mall <command>" "help with the name of the symlink"
    OUT=$(PATH="$T/nogh:$PATH" "$T/links/mall" sync -C "$W" 2>&1); RC=$?
    assert_rc 0 "$RC" "sync through mall"
}

# Corrupted remote refs (interrupted fetch): status reports them without git
# warnings, sync deletes them and the fetch starts again.
test_broken_remote_refs() {
    setup_fixture brokenref
    run_sync
    : > "$W/.git/refs/remotes/origin/broken"
    OUT=$(PATH="$T/bin:$PATH" "$MIRROR" status -C "$W" 2>&1); RC=$?
    assert_rc 0 "$RC" "status with a corrupted ref"
    assert_contains "$OUT" "1 corrupted local refs (interrupted fetch?): refs/remotes/origin/broken" "status reports the ref"
    assert_not_contains "$OUT" "ignoring broken ref" "no git warning"
    assert_contains "$OUT" "corrupted refs 1" "note in the summary"
    run_sync -n
    assert_contains "$OUT" "[DRY]    rm -f $W/.git/refs/remotes/origin/broken" "dry-run: removal printed"
    assert_true "dry-run: ref still there" test -f "$W/.git/refs/remotes/origin/broken"
    run_sync
    assert_rc 0 "$RC" "sync with a corrupted ref"
    assert_contains "$OUT" "Corrupted local ref: refs/remotes/origin/broken" "sync reports it"
    assert_true "corrupted ref deleted" test ! -e "$W/.git/refs/remotes/origin/broken"
}

# History rewritten on origin (force push) and moved tags: status and the
# mirror preview list them as "rewrite", apart from the normal updates.
test_rewrite_detection() {
    setup_fixture rewrite
    run_sync
    run_mirror --prune
    assert_rc 0 "$RC" "first mirror"
    (
        set -e
        cd "$S/w/app"
        git fetch -q origin
        git checkout -q -B feature origin/feature
        git commit -q --amend --allow-empty -m "feature rewritten"
        git push -q -f origin feature
        git checkout -q -B main origin/main
        git commit -q --allow-empty -m "main moves on"
        git push -q origin main
        git tag -f v1 HEAD >/dev/null
        git push -q -f origin v1
    )
    run_sync
    assert_rc 0 "$RC" "sync after the force push"
    OUT=$(PATH="$T/bin:$PATH" "$MIRROR" status -C "$W" --no-submodules 2>&1); RC=$?
    assert_rc 0 "$RC" "status after the force push"
    assert_contains "$OUT" "to update 1 · to rewrite 2" "status: separate counts"
    assert_contains "$OUT" "~ update    branch main" "status: fast-forward"
    assert_contains "$OUT" "⚠ rewrite   branch feature · history rewritten on origin (force push)" "status: rewritten branch"
    assert_contains "$OUT" "⚠ rewrite   tag v1 · tag moved on origin" "status: moved tag"
    assert_contains "$OUT" "rewrite 2" "status: note in the summary"
    run_mirror --prune -n --no-submodules
    assert_contains "$OUT" "update 1, rewrite 2" "mirror preview: counts"
    assert_contains "$OUT" "⚠ rewrite   branch feature" "mirror preview: rewritten branch"
    assert_contains "$OUT" "⚠ rewrite   tag v1 · tag moved on origin" "mirror preview: moved tag"
    run_mirror --prune --no-submodules
    assert_rc 0 "$RC" "mirror after the force push"
    assert_true "target == origin after the rewrite" same_refs "$S/app.git" "$(dest app)"
}

# Submodule of the current branch not initialized yet: in dry-run and in
# status it must not be mistaken for a submodule "only on other branches".
test_uninitialized_not_branch_only() {
    setup_fixture uninit
    git -C "$W" submodule deinit -q -f corelib
    run_sync -n
    assert_rc 0 "$RC" "sync -n with an uninitialized submodule"
    assert_contains "$OUT" "not initialized (would be initialized)" "dry-run: would be initialized"
    assert_not_contains "$OUT" "Submodules only on other branches" "dry-run: no extra local copy"
    OUT=$(PATH="$T/bin:$PATH" "$MIRROR" status -C "$W" 2>&1); RC=$?
    assert_not_contains "$OUT" "local copy not created yet" "status: no extra local copy"
    run_sync
    assert_rc 0 "$RC" "real sync"
    assert_not_contains "$OUT" "Submodules only on other branches" "sync: no extra local copy"
    assert_true "submodule initialized" test -e "$W/corelib/.git"
}

# The root fetch does not go into the submodules: a corrupted ref in a
# submodule does not make the root fail, and the script cleans it up in turn.
# Empty objects (real corruption): FAIL with the instructions to re-clone.
test_fetch_no_recurse_and_corruption() {
    setup_fixture norecurse
    run_sync
    change_origin
    : > "$W/.git/modules/corelib/refs/remotes/origin/broken"
    run_sync
    assert_rc 0 "$RC" "corrupted ref in a submodule: the root does not fail"
    assert_contains "$OUT" "Corrupted local ref: refs/remotes/origin/broken" "cleaned up at the submodule's turn"
    assert_not_contains "$OUT" "Errors during submodule fetch" "no recursive fetch"

    # Empty object in the submodule, without local-only work: re-cloned from origin
    empty_obj() {   # empty_obj MESSAGE: new commit on origin, empty in the submodule
        git -C "$S/w/lib-core" commit -q --allow-empty -m "$1"
        git -C "$S/w/lib-core" push -q origin HEAD:trunk
        local sha objdir
        sha=$(git -C "$S/lib-core.git" rev-parse trunk)
        objdir="$W/.git/modules/corelib/objects/${sha:0:2}"
        mkdir -p "$objdir"
        : > "$objdir/${sha:2}"
    }
    empty_obj "lib-core 3"
    run_sync -n
    assert_rc 0 "$RC" "dry-run with an empty object"
    assert_contains "$OUT" "Corrupted submodule: 1 empty git object files" "dry-run: corruption reported"
    assert_contains "$OUT" "[DRY]    mv $W/.git/modules/corelib" "dry-run: move printed"
    assert_true "dry-run: the submodule .git is still there" test -d "$W/.git/modules/corelib"
    run_sync
    assert_rc 0 "$RC" "empty object: submodule re-cloned"
    assert_contains "$OUT" "Re-cloning from origin (no local-only work)" "re-clone announced"
    assert_true "backup of the old .git" compgen -G "$W/.git/mirror-all-backup/modules-corelib-*" >/dev/null
    assert_eq "" "$(find "$W/.git/modules/corelib/objects" -type f -empty)" "no empty object after the re-clone"
    assert_true "valid submodule" git -C "$W/corelib" fsck --connectivity-only --no-progress

    # With a local-only commit: not re-cloned, FAIL with the command to repair
    git -C "$W/corelib" checkout -q -b my-work
    git -C "$W/corelib" commit -q --allow-empty -m "local work"
    empty_obj "lib-core 4"
    run_sync
    assert_rc 1 "$RC" "local-only commits: not re-cloned"
    assert_contains "$OUT" "not re-cloned: branch 'my-work' has 1 local-only commits" "reason"
    assert_contains "$OUT" "submodule deinit -f -- corelib" "instructions to repair by hand"
    assert_contains "$OUT" "root OK" "the root stays OK"
    unset -f empty_obj
}

# compare FROM TO (what FROM has that TO lacks) and push FROM TO BRANCH...: work
# in both directions between origin and target, submodules included (first them, then the root).
test_compare_and_push() {
    setup_fixture cmppush
    git -C "$S/w/app" checkout -q -b div
    git -C "$S/w/app" push -q origin div
    git -C "$S/w/app" checkout -q main
    run_sync
    run_mirror --prune
    assert_rc 0 "$RC" "initial mirror"
    # Work on target: feature ahead, fix/x new (in the submodule too), div diverged
    git clone -q "$(dest app)" "$T/p-app"
    (
        set -e
        cd "$T/p-app"
        git checkout -q -B feature origin/feature
        git commit -q --allow-empty -m "feature on target"
        git checkout -q -b fix/x
        git commit -q --allow-empty -m "fix on target"
        git checkout -q -B div origin/div
        git commit -q --allow-empty -m "div on target"
        git push -q origin feature fix/x div
    )
    git clone -q "$(dest lib-core)" "$T/p-rg"
    git -C "$T/p-rg" checkout -q -b fix/x
    git -C "$T/p-rg" commit -q --allow-empty -m "fix in the submodule"
    git -C "$T/p-rg" push -q origin fix/x
    # Work on origin: main ahead, div diverged
    (
        set -e
        cd "$S/w/app"
        git commit -q --allow-empty -m "main on origin"
        git push -q origin main
        git checkout -q -B div origin/div
        git commit -q --allow-empty -m "div on origin"
        git push -q origin div
        git checkout -q main
    )
    run_sync
    cmp_run() { OUT=$(PATH="$T/bin:$PATH" "$MIRROR" "$@" -C "$W" 2>&1); RC=$?; }

    cmp_run compare
    assert_rc 0 "$RC" "compare both ways"
    assert_contains "$OUT" "fix/x · only on target" "target → origin: new branch"
    assert_contains "$OUT" "feature · target has 1 more commits" "target → origin: ahead"
    assert_contains "$OUT" "main · origin has 1 more commits" "origin → target: ahead"
    assert_contains "$OUT" "div · origin +1, target +1 · merge by hand" "diverged"
    assert_contains "$OUT" "push target origin feature fix/x" "suggested command target → origin"
    assert_contains "$OUT" "push origin target main" "suggested command origin → target"
    cmp_run compare target origin
    assert_contains "$OUT" "Compare: what target has that origin lacks" "compare target origin"
    assert_not_contains "$OUT" "main · origin has 1 more commits" "only the requested direction"
    assert_contains "$OUT" "div · origin +1, target +1" "diverged always shown"
    cmp_run compare origin target
    assert_contains "$OUT" "main · origin has 1 more commits" "compare origin target"
    assert_not_contains "$OUT" "fix/x · only on target" "reversed: no target → origin"
    cmp_run compare origin
    assert_rc 1 "$RC" "compare with one side only"

    cmp_run push target origin fix/x feature -n
    assert_contains "$OUT" "[DRY]    git -C $W push origin refs/remotes/target/fix/x:refs/heads/fix/x" "dry-run: push printed"
    assert_eq "" "$(git -C "$S/app.git" for-each-ref refs/heads/fix/x)" "dry-run: origin unchanged"

    cmp_run push target origin fix/x feature div
    assert_rc 1 "$RC" "push with a diverged branch: FAIL"
    assert_contains "$OUT" "div: diverged (target +1, origin +1): it needs a merge" "diverged not pushed"
    assert_eq "$(git -C "$(dest app)" rev-parse fix/x)" "$(git -C "$S/app.git" rev-parse fix/x)" "fix/x created on origin"
    assert_eq "$(git -C "$(dest app)" rev-parse feature)" "$(git -C "$S/app.git" rev-parse feature)" "feature updated on origin"
    assert_eq "$(git -C "$(dest lib-core)" rev-parse fix/x)" "$(git -C "$S/lib-core.git" rev-parse fix/x)" "fix/x pushed in the submodule too"
    local l_sub l_root
    l_sub=$(grep -n "corelib)" <<<"$OUT" | head -1 | cut -d: -f1)
    l_root=$(grep -n "(root)" <<<"$OUT" | head -1 | cut -d: -f1)
    assert_true "first the submodule, then the root" test "$l_sub" -lt "$l_root"

    cmp_run push origin target main
    assert_rc 0 "$RC" "push origin target"
    assert_eq "$(git -C "$S/app.git" rev-parse main)" "$(git -C "$(dest app)" rev-parse main)" "main pushed to target"

    cmp_run compare target origin
    assert_contains "$OUT" "target → origin 0 · diverged 1" "after the push only the diverged one is left"
    cmp_run push target origin
    assert_rc 1 "$RC" "push without branches"
    cmp_run push target target fix/x
    assert_rc 1 "$RC" "push with the same side"
    cmp_run push origin target --all -n --no-submodules
    assert_not_contains "$OUT" "Unexpected error" "push --all with an empty list: no error"
    run_mirror -n --prune --keep-actions
    assert_contains "$OUT" "Options:           --prune --keep-actions" "header: options on the same line"

    # Diverged submodule: the root skips the same branch (it would point to
    # submodule commits missing on origin)
    git -C "$S/w/lib-core" push -q origin HEAD:refs/heads/sub-div
    git -C "$S/w/app" push -q origin HEAD:refs/heads/sub-div
    run_sync
    run_mirror
    (
        set -e
        cd "$T/p-rg"; git fetch -q origin
        git checkout -q -B sub-div origin/sub-div
        git commit -q --allow-empty -m "sub-div target"; git push -q origin sub-div
        cd "$T/p-app"; git fetch -q origin
        git checkout -q -B sub-div origin/sub-div
        git commit -q --allow-empty -m "sub-div root target"; git push -q origin sub-div
        cd "$S/w/lib-core"; git fetch -q origin
        git checkout -q -B sub-div origin/sub-div
        git commit -q --allow-empty -m "sub-div origin"; git push -q origin sub-div
    )
    run_sync
    local before
    before=$(git -C "$S/app.git" rev-parse sub-div)
    cmp_run push target origin sub-div
    assert_rc 1 "$RC" "diverged submodule: FAIL"
    assert_contains "$OUT" "sub-div: diverged" "the submodule has diverged"
    assert_contains "$OUT" "sub-div: not pushed, the submodule corelib was not pushed" "the root skips the branch"
    assert_eq "$before" "$(git -C "$S/app.git" rev-parse sub-div)" "root unchanged on origin"
    unset -f cmp_run
}

# Owners of the two sides (repos config / config) and consistent remotes: a
# clone made from the target has origin → target; 'remotes' reports it, sync
# refuses, 'remotes fix' fixes it (origin → origin owner, target → target
# owner) and from there everything works. "src" is the origin owner in the test.
test_owners_and_fix_remotes() {
    setup_fixture owners
    run_sync
    run_mirror
    assert_rc 0 "$RC" "initial mirror"
    local P="$T/proj"
    mkdir -p "$P"
    mv "$W" "$P/app-work"
    W="$P/app-work"
    git clone -q --recurse-submodules "$(dest app)" "$P/pclone" 2>/dev/null
    export MIRROR_ORIGIN_URL_TEMPLATE="$T/{owner}/{name}.git"
    pj() { OUT=$(cd "$P" && PATH="$T/${PJ_BIN:-bin}:$PATH" "$MIRROR" "$@" 2>&1); RC=$?; }

    pj repos add app-work pclone
    pj repos config origin src
    pj repos config target me
    assert_rc 0 "$RC" "repos config"
    assert_eq $'#@origin src\n#@target me' "$(grep '^#@' "$P/.mirror-all-repos")" "owners saved in the list"
    pj repos config
    assert_contains "$OUT" "origin  owner src" "repos config shows the owners"
    pj repos config origin me
    assert_rc 1 "$RC" "same owner on both sides"
    pj repos config target --user alice
    assert_eq "#@target me alice" "$(grep '^#@target' "$P/.mirror-all-repos")" "repos config --user: account only"
    pj repos config target --unset user
    assert_eq "#@target me" "$(grep '^#@target' "$P/.mirror-all-repos")" "repos config --unset user"
    pj repos config origin --unset
    pj repos config origin --user alice
    assert_eq "#@origin - alice" "$(grep '^#@origin' "$P/.mirror-all-repos")" "account only, without owner"
    pj repos config origin src
    assert_eq "#@origin src alice" "$(grep '^#@origin' "$P/.mirror-all-repos")" "owner added, account kept"
    pj repos config origin --unset user
    printf '#@personal me\n' >> "$P/.mirror-all-repos"
    pj repos
    assert_contains "$OUT" "'#@personal' from an older version ignored" "old directive reported"
    sed -i '/^#@personal/d' "$P/.mirror-all-repos"

    pj repos remotes
    assert_rc 0 "$RC" "repos remotes"
    assert_contains "$OUT" "origin points to me (target)" "clone from the target reported"
    assert_contains "$OUT" "2 repositories: 1 OK, 1 DIFF, 0 FAIL" "one repo consistent, one not"
    pj repos remotes check
    assert_contains "$OUT" "2 repositories: 1 OK, 1 DIFF, 0 FAIL" "remotes check = remotes"
    pj repos remotes boh
    assert_rc 2 "$RC" "unknown remotes action"

    PJ_BIN=nogh pj repos sync
    assert_rc 1 "$RC" "sync refused on the clone from the target"
    assert_contains "$OUT" "no remote points to src: 'origin' points to me (target)" "message with remotes fix"
    assert_contains "$OUT" "remotes fix" "suggests remotes fix"

    pj repos remotes fix -n
    assert_contains "$OUT" "[DRY]    git -C $P/pclone remote rename origin target" "dry-run: rename"
    assert_contains "$OUT" "[DRY]    git -C $P/pclone remote add origin $S/app.git" "dry-run: adds origin"
    assert_eq "$(dest app)" "$(git -C "$P/pclone" remote get-url origin)" "dry-run: remotes unchanged"

    pj repos remotes fix
    assert_rc 0 "$RC" "repos remotes fix"
    assert_eq "$S/app.git" "$(git -C "$P/pclone" remote get-url origin)" "origin → origin owner"
    assert_eq "$(dest app)" "$(git -C "$P/pclone" remote get-url target)" "target → target owner"
    assert_eq "refs/remotes/origin/main" "$(git -C "$P/pclone" for-each-ref --format='%(upstream)' refs/heads/main)" "upstream of main on origin"
    assert_eq "$S/lib-core.git" "$(git -C "$P/pclone/corelib" remote get-url origin)" "the submodule is fixed too"
    pj repos remotes
    assert_contains "$OUT" "2 repositories: 2 OK, 0 DIFF, 0 FAIL" "after remotes fix everything is consistent"
    PJ_BIN=nogh pj repos sync
    assert_rc 0 "$RC" "sync on the whole list after remotes fix"

    # origin and target both point to the target (e.g. after a 'git submodule
    # sync' that resolved relative URLs against the target): remotes fix points
    # it back only with --force-origin, after checking that the repo exists.
    local sub="$P/pclone/corelib"
    git -C "$sub" remote set-url origin "$(dest lib-core)"
    pj remotes -C pclone --origin-owner src --owner me
    assert_contains "$OUT" "origin points to me (target), like target" "remotes: origin on the target"
    assert_contains "$OUT" "remotes fix --force-origin" "suggests --force-origin"
    pj remotes fix -C pclone --origin-owner src --owner me
    assert_rc 1 "$RC" "without --force-origin: FAIL"
    assert_eq "$(dest lib-core)" "$(git -C "$sub" remote get-url origin)" "without --force-origin: origin unchanged"
    pj remotes --force-origin -C pclone --origin-owner src --owner me
    assert_rc 1 "$RC" "--force-origin only with remotes fix"
    pj remotes fix --force-origin -C pclone --origin-owner src --owner me -n
    assert_contains "$OUT" "[DRY]    git -C $sub remote set-url origin $S/lib-core.git" "dry-run: set-url"
    pj remotes fix --force-origin -C pclone --origin-owner src --owner me
    assert_rc 0 "$RC" "remotes fix --force-origin"
    assert_eq "$S/lib-core.git" "$(git -C "$sub" remote get-url origin)" "origin pointed back to the origin owner"
    assert_eq "$(dest lib-core)" "$(git -C "$sub" remote get-url target)" "target unchanged"
    # Repo missing on the origin owner: no change
    git -C "$sub" remote set-url origin "$T/gh/me/missing-repo.git"
    git -C "$sub" remote set-url target "$T/gh/me/missing-repo.git"
    pj remotes fix --force-origin -C pclone --origin-owner src --owner me
    assert_rc 1 "$RC" "target origin unreachable"
    assert_contains "$OUT" "$T/src/missing-repo.git unreachable" "repo not found message"
    assert_eq "$T/gh/me/missing-repo.git" "$(git -C "$sub" remote get-url origin)" "origin untouched"
    git -C "$sub" remote set-url origin "$S/lib-core.git"
    git -C "$sub" remote set-url target "$(dest lib-core)"

    # Single repo: global owners (config), without a list
    git clone -q "$(dest app)" "$T/single"
    one() { OUT=$(PATH="$T/bin:$PATH" "$MIRROR" "$@" 2>&1); RC=$?; }
    one config origin src
    one config target me alice
    assert_eq "src" "$(git config --global --get mirror-all.owner.origin)" "global origin owner"
    assert_eq "alice" "$(git config --global --get mirror-all.user.target)" "config with gh account"
    git config --global --unset mirror-all.user.target
    one remotes -C "$T/single"
    assert_contains "$OUT" "origin points to me (target)" "remotes on the single repo"
    one remotes fix -C "$T/single"
    assert_rc 0 "$RC" "remotes fix on the single repo"
    assert_eq "$S/app.git" "$(git -C "$T/single" remote get-url origin)" "single repo fixed"
    OUT=$(PATH="$T/nogh:$PATH" "$MIRROR" sync -C "$T/single" 2>&1); RC=$?
    assert_rc 0 "$RC" "sync on the single repo after remotes fix"
    # Fresh clone of origin: remotes fix adds target (root and submodules) where
    # the repo exists on the target, so compare works before any mirror; if it
    # is not on the target, it leaves it to mirror.
    git clone -q --recurse-submodules "$S/app.git" "$T/fresh" 2>/dev/null
    one remotes -C "$T/fresh"
    assert_contains "$OUT" "no target remote to me" "remotes: target missing"
    one remotes fix -C "$T/fresh" -n
    assert_contains "$OUT" "[DRY]    git -C $T/fresh remote add target $(dest app)" "dry-run: adds target"
    one remotes fix -C "$T/fresh"
    assert_rc 0 "$RC" "remotes fix on a fresh clone of origin"
    assert_eq "$(dest app)" "$(git -C "$T/fresh" remote get-url target)" "target in the root"
    assert_eq "$(dest lib-core)" "$(git -C "$T/fresh/corelib" remote get-url target)" "target in the submodule"
    one compare -C "$T/fresh"
    assert_rc 0 "$RC" "compare right after, without mirror"
    git clone -q "$S/tools.git" "$T/fresh-tools" 2>/dev/null
    one remotes fix -C "$T/fresh-tools"
    assert_rc 0 "$RC" "repo not on the target yet: no error"
    assert_contains "$OUT" "mirror will add the target remote" "left to mirror"
    git config --global --unset mirror-all.owner.origin
    git config --global --unset mirror-all.owner.target
    unset MIRROR_ORIGIN_URL_TEMPLATE
    unset -f pj one
}

# Current branch tracking the target: 'git submodule sync' and 'submodule
# init' would resolve relative URLs (../lib-core.git) against the target,
# pointing origin of the submodules to the target. sync always resolves them
# against the source remote of the parent.
test_submodule_sync_tracks_target() {
    setup_fixture subsync
    run_sync
    run_mirror
    assert_rc 0 "$RC" "initial mirror"
    git -C "$W" fetch -q target
    git -C "$W" branch -q --set-upstream-to=target/main main
    local sub="$W/corelib"

    run_sync
    assert_rc 0 "$RC" "sync with the current branch tracking the target"
    assert_contains "$OUT" "The current branch 'main' tracks 'target'" "warning"
    assert_eq "$S/lib-core.git" "$(git -C "$sub" remote get-url origin)" "submodule origin unchanged"
    assert_eq "$S/lib-core.git" "$(git -C "$W" config --get submodule.corelib.url)" "URL in .git/config from the source"
    assert_eq "$S/protobuf.git" "$(git -C "$sub/third_party/protobuf" remote get-url origin)" "nested one unchanged"
    assert_eq "$(dest lib-core)" "$(git -C "$sub" remote get-url target)" "submodule target unchanged"

    # Submodule to initialize: cloned from origin, not from the target
    git -C "$W" submodule deinit -q -f corelib
    rm -rf "$W/.git/modules/corelib"
    git -C "$W" config --unset submodule.corelib.url || true
    run_sync
    assert_rc 0 "$RC" "sync with a submodule to initialize"
    assert_eq "$S/lib-core.git" "$(git -C "$sub" remote get-url origin)" "new clone from origin"

    # Submodule whose origin already points to the target (damage from an earlier
    # version): sync points it back to the origin URL.
    git -C "$sub" remote set-url origin "$(dest lib-core)"
    git -C "$W" config submodule.corelib.url "$(dest lib-core)"
    run_sync
    assert_rc 0 "$RC" "sync repairs the submodule origin"
    assert_contains "$OUT" "Submodule remote 'origin': $(dest lib-core) → $S/lib-core.git" "repair announced"
    assert_eq "$S/lib-core.git" "$(git -C "$sub" remote get-url origin)" "origin repaired"

    # The git behaviour the fix avoids, on the same state
    git -C "$W" submodule sync -q
    assert_eq "$(dest lib-core)" "$(git -C "$sub" remote get-url origin)" "git submodule sync points it to the target"
}

# Empty repository on origin: sync ok, mirror creates the empty repo on the
# target (before the sync it asks for it), compare and push give no errors.
test_empty_repository() {
    setup_fixture emptyrepo
    git init -q --bare "$S/empty.git"
    git clone -q "$S/empty.git" "$T/empty" 2>/dev/null
    er() { OUT=$(PATH="$T/bin:$PATH" "$MIRROR" "$@" -C "$T/empty" 2>&1); RC=$?; }
    er mirror
    assert_contains "$OUT" "no origin branches in the local refs (run 'sync')" "before the sync: asks for sync"
    er sync
    assert_rc 0 "$RC" "sync of an empty repo"
    er mirror -n
    assert_rc 0 "$RC" "mirror -n of an empty repo"
    assert_true "dry-run: target repo not created" test ! -d "$(dest empty)"
    er mirror
    assert_rc 0 "$RC" "mirror of an empty repo"
    assert_contains "$OUT" "empty origin · empty repo on the target" "empty repo mirrored"
    assert_true "empty repo created on target" test -d "$(dest empty)"
    assert_eq "$(dest empty)" "$(git -C "$T/empty" remote get-url target)" "target remote added"
    er compare
    assert_rc 0 "$RC" "compare of an empty repo"
    assert_contains "$OUT" "same 0 · target → origin 0 · origin → target 0 · diverged 0" "compare: nothing to push"
    er push target origin --all
    assert_rc 0 "$RC" "push --all of an empty repo"
    assert_not_contains "$OUT" "Unexpected error" "push --all without branches to push: no error"
    er status
    assert_not_contains "$OUT" "Unexpected error" "status of an empty repo: no error"
    unset -f er
}

test_unmirror() {
    setup_fixture unmirror
    run_sync >/dev/null
    run_mirror >/dev/null
    export STUB_SCOPES="'repo', 'delete_repo'"

    local before
    before=$(ls "$T/gh/me")
    run_unmirror -n
    assert_rc 0 "$RC" "unmirror dry-run"
    assert_contains "$(head -n1 <<<"$OUT")" "▶ src/app · unmirror · dry-run" "unmirror: first line with the repository name"
    assert_eq "$before" "$(ls "$T/gh/me")" "dry-run deletes nothing"
    assert_contains "$OUT" "DELETE  github.com/me/app" "deletion plan"

    run_unmirror
    assert_rc 1 "$RC" "without -y and without a terminal"
    assert_contains "$OUT" "use -y/--yes" "asks for -y"

    STUB_SCOPES="'repo'" run_unmirror -y
    assert_rc 1 "$RC" "missing delete_repo scope"
    assert_contains "$OUT" "delete_repo" "scope message"

    run_unmirror -y -o qualcun-other
    assert_rc 1 "$RC" "other owner refused"
    assert_eq "$before" "$(ls "$T/gh/me")" "no deletion with another owner"

    run_unmirror -y
    assert_rc 0 "$RC" "unmirror"
    assert_eq "" "$(ls "$T/gh/me")" "target repos deleted"
    assert_eq "origin" "$(git -C "$W" remote)" "target remote removed (root)"
    assert_eq "origin" "$(git -C "$W/corelib/third_party/protobuf" remote)" "remote removed (nested)"
    assert_eq "" "$(git -C "$W" status --porcelain)" "working tree intact"

    run_unmirror --yes
    assert_rc 0 "$RC" "unmirror idempotent"
    unset STUB_SCOPES
}

test_update() {
    setup_fixture update
    # Copy of the script in an "installed" folder, 'mall' symlink in another
    # folder and two fake releases
    local inst="$T/installed" links="$T/links"
    mkdir -p "$inst" "$links" "$T/gh/releases/v9.9.9"
    cp "$MIRROR" "$inst/"
    printf '#!/bin/sh\n' > "$inst/other.sh"
    ln -s ../installed/mirror-all "$links/mall"          # relative symlink
    ln -s "$inst/mirror-all" "$links/mirror-all-abs"       # absolute symlink
    "$ROOT/tools/package.sh" 9.9.9 "$T/gh/releases/v9.9.9" >/dev/null
    cp -r "$T/gh/releases/v9.9.9" "$T/gh/releases/latest"
    assert_eq "mirror-all-9.9.9/LICENSE|mirror-all-9.9.9/README.md|mirror-all-9.9.9/mirror-all" \
        "$(tar -tzf "$T/gh/releases/v9.9.9/mirror-all-9.9.9.tar.gz" | grep -v '/$' | sort | paste -sd'|' -)" "package contents"

    OUT=$(PATH="$T/bin:$PATH" "$inst/mirror-all" update -n 2>&1); RC=$?
    assert_rc 0 "$RC" "update dry-run"
    assert_contains "$OUT" "version 9.9.9 would be installed" "dry-run shows the version"
    assert_eq "mirror-all dev" "$("$inst/mirror-all" --version)" "dry-run does not replace"

    # From a relative symlink: the real file is updated, the symlink stays
    OUT=$(PATH="$T/bin:$PATH" "$links/mall" update 2>&1); RC=$?
    assert_rc 0 "$RC" "update through mall"
    assert_contains "$OUT" "SHA256 checksum verified" "checksum verified"
    assert_contains "$OUT" "Updated to version 9.9.9: $inst/mirror-all" "updates the real file"
    assert_eq "mirror-all 9.9.9" "$("$inst/mirror-all" --version)" "mirror-all updated"
    assert_eq "mall 9.9.9" "$("$links/mall" --version)" "mall points to the new version"
    assert_true "mall is still a symlink" test -L "$links/mall"
    assert_eq "../installed/mirror-all" "$(readlink "$links/mall")" "symlink unchanged"
    assert_true "no file in the symlink folder" test ! -e "$links/mirror-all"
    assert_true "other files intact" test -f "$inst/other.sh"
    assert_true "executable" test -x "$inst/mirror-all"

    OUT=$(PATH="$T/bin:$PATH" "$links/mirror-all-abs" update 2>&1); RC=$?
    assert_contains "$OUT" "Already at version 9.9.9" "absolute symlink: no update when already up to date"

    # Tampered archive: wrong checksum, no replacement
    mkdir -p "$T/gh/releases/v6.6.6"
    "$ROOT/tools/package.sh" 6.6.6 "$T/gh/releases/v6.6.6" >/dev/null
    echo "manomesso" >> "$T/gh/releases/v6.6.6/mirror-all-6.6.6.tar.gz"
    OUT=$(PATH="$T/bin:$PATH" "$links/mall" update --tag v6.6.6 2>&1); RC=$?
    assert_rc 1 "$RC" "wrong checksum refused"
    assert_contains "$OUT" "Invalid checksum" "checksum message"
    assert_eq "mirror-all 9.9.9" "$("$inst/mirror-all" --version)" "version unchanged after a wrong checksum"
    assert_true "symlink intact after an error" test -L "$links/mall"
}

# =============================================================================
# MAIN
# Bringing work from the target back to origin (push target origin): both
# sides are fetched fresh, a root branch is never pushed while it points to a
# submodule commit that origin lacks, a stale origin is noticed (diverged, not
# a rejected push), and the next steps are suggested.
test_reverse_flow() {
    setup_fixture reverse
    run_sync >/dev/null
    run_mirror >/dev/null
    rv() { OUT=$(PATH="$T/bin:$PATH" "$MIRROR" "$@" -C "$W" 2>&1); RC=$?; }

    # On the target: a lib-core commit on branch 'wip', and a root branch 'feat'
    # (another name) that records it
    git clone -q "$(dest lib-core)" "$T/t-core"
    git -C "$T/t-core" checkout -q -b wip
    git -C "$T/t-core" commit -q --allow-empty -m "core wip"
    git -C "$T/t-core" push -q origin wip
    local core_sha
    core_sha=$(git -C "$T/t-core" rev-parse HEAD)
    git clone -q "$(dest app)" "$T/t-app"
    (
        set -e
        cd "$T/t-app"
        git checkout -q -b feat
        git update-index --cacheinfo "160000,$core_sha,corelib"
        git commit -q -m "feat: bump corelib"
        git push -q origin feat
    )

    rv push target origin feat
    assert_rc 1 "$RC" "root points to a submodule commit origin lacks: FAIL"
    assert_contains "$OUT" "feat: not pushed, it points to the submodule commit ${core_sha:0:7} in corelib, which origin does not have" "missing submodule commit explained"
    assert_eq "" "$(git -C "$S/app.git" for-each-ref refs/heads/feat)" "feat not created on origin"

    rv push target origin wip feat -n
    assert_rc 0 "$RC" "dry-run: the submodule branch would be pushed first, so the root is fine"
    assert_contains "$OUT" "[DRY]    git -C $W/corelib push origin refs/remotes/target/wip:refs/heads/wip" "dry-run: submodule push printed"
    assert_eq "" "$(git -C "$S/lib-core.git" for-each-ref refs/heads/wip)" "dry-run: origin unchanged"

    rv push target origin wip feat
    assert_rc 0 "$RC" "submodule branch and root branch together"
    assert_eq "$core_sha" "$(git -C "$S/lib-core.git" rev-parse wip)" "wip on origin (submodule)"
    assert_eq "$(git -C "$T/t-app" rev-parse feat)" "$(git -C "$S/app.git" rev-parse feat)" "feat on origin (root)"
    assert_contains "$OUT" "Next: 'mirror-all sync'" "next steps suggested"

    # origin moved after the last sync, and the target moved too: compare and
    # push fetch origin now, so main is diverged (not 'target ahead')
    git -C "$S/w/app" commit -q --allow-empty -m "main on origin after the sync"
    git -C "$S/w/app" push -q origin main
    (
        set -e
        cd "$T/t-app"
        git checkout -q main
        git commit -q --allow-empty -m "main on target"
        git push -q origin main
    )
    rv compare target origin
    assert_rc 0 "$RC" "compare after origin moved"
    assert_contains "$OUT" "Both sides are fetched now" "compare fetches both sides"
    assert_contains "$OUT" "main · origin +1, target +1 · merge by hand" "compare sees origin as it is now"
    assert_contains "$OUT" "on BRANCH run git merge target/BRANCH" "merge instructions"
    rv push target origin main
    assert_rc 1 "$RC" "push of a diverged main: FAIL"
    assert_contains "$OUT" "main: diverged (target +1, origin +1): it needs a merge" "diverged, not pushed"
    assert_not_contains "$OUT" "rejected" "no rejected push"
    unset -f rv
}

# Output levels: concise by default (header, warnings and errors under their
# repository, one summary line per repository), -v adds progress and full
# lists, -vv the commands and the git output.
test_concise_output() {
    setup_fixture concise
    q() { OUT=$(MIRROR_ALL_VERBOSITY=0 PATH="$T/bin:$PATH" "$MIRROR" "$@" -C "$W" 2>&1); RC=$?; }

    q sync
    assert_rc 0 "$RC" "concise sync"
    assert_contains "$(head -n1 <<<"$OUT")" "▶ src/app · sync" "concise: header line"
    assert_not_contains "$OUT" "[INFO]" "concise: no progress messages"
    assert_not_contains "$OUT" "[ACTION]" "concise: no actions"
    assert_not_contains "$OUT" "Folder:" "concise: no header details"
    assert_not_contains "$OUT" "▸ lib-core" "concise: no repository blocks without problems"
    assert_contains "$OUT" "Summary · src/app" "concise: summary"
    assert_contains "$OUT" "sync      root OK" "concise: totals"
    assert_contains "$OUT" "✔ Finished without errors" "concise: verdict"

    q sync -n
    assert_not_contains "$OUT" "[DRY]" "concise dry-run: commands hidden"
    assert_contains "$OUT" "would sync" "concise dry-run: outcome in the summary"

    # A warning prints under the header of its repository
    git -C "$W" checkout -q -b gone-br
    git -C "$W" push -q -u origin gone-br
    git -C "$W" checkout -q main
    git -C "$S/app.git" update-ref -d refs/heads/gone-br
    q sync
    assert_contains "$OUT" $'▸ app (root)\n[WARN]   Local branch \'gone-br\'' "concise: warning under its repository"
    assert_not_contains "$OUT" "▸ lib-core" "concise: other repositories stay quiet"
    git -C "$W" branch -q -D gone-br

    OUT=$(MIRROR_ALL_VERBOSITY=0 PATH="$T/bin:$PATH" "$MIRROR" sync -v -C "$W" 2>&1)
    assert_contains "$OUT" "[INFO]" "-v: progress messages"
    assert_contains "$OUT" "▸ lib-core (corelib)" "-v: every repository"
    assert_not_contains "$OUT" "[DEBUG]" "-v: no debug output"
    OUT=$(MIRROR_ALL_VERBOSITY=0 PATH="$T/bin:$PATH" "$MIRROR" sync -vv -C "$W" 2>&1)
    assert_contains "$OUT" "[DEBUG]" "-vv: debug output"

    # status: nothing per repository when everything is in sync
    run_mirror >/dev/null
    q status
    assert_rc 0 "$RC" "concise status"
    assert_not_contains "$OUT" "Local ↔" "concise status: no sections when in sync"
    assert_contains "$OUT" "status    root OK" "concise status: totals"
    git -C "$S/w/app" commit -q --allow-empty -m "main on origin"
    git -C "$S/w/app" push -q origin main
    q status
    assert_contains "$OUT" "▸ app (root)" "concise status: header of the repository that differs"
    assert_contains "$OUT" "↓ behind" "concise status: what differs"

    # push: the raw git output (progress, "[new branch]", remote hints) only with -v
    git -C "$W" checkout -q -b fix/quiet
    git -C "$W" commit -q --allow-empty -m "fix on the target"
    git -C "$W" push -q target fix/quiet
    git -C "$W" checkout -q main
    q push target origin fix/quiet
    assert_rc 0 "$RC" "concise push"
    assert_not_contains "$OUT" "[new branch]" "concise push: no raw git output"
    assert_not_contains "$OUT" "To $S" "concise push: no git destination lines"
    assert_contains "$OUT" "pushed 1" "concise push: outcome in the summary"
    git -C "$W" checkout -q -b fix/loud
    git -C "$W" commit -q --allow-empty -m "another fix on the target"
    git -C "$W" push -q target fix/loud
    git -C "$W" checkout -q main
    OUT=$(MIRROR_ALL_VERBOSITY=0 PATH="$T/bin:$PATH" "$MIRROR" push target origin fix/loud -v -C "$W" 2>&1)
    assert_contains "$OUT" "[new branch]" "-v push: raw git output"
    # A failing command still shows its git output
    printf '#!/bin/sh\necho "hook says no" >&2\nexit 1\n' > "$S/app.git/hooks/pre-receive"
    chmod +x "$S/app.git/hooks/pre-receive"
    git -C "$W" checkout -q -b fix/refused
    git -C "$W" commit -q --allow-empty -m "refused fix"
    git -C "$W" push -q target fix/refused
    git -C "$W" checkout -q main
    q push target origin fix/refused
    assert_rc 1 "$RC" "concise push refused by origin"
    assert_contains "$OUT" "hook says no" "concise push: git output shown on failure"
    rm -f "$S/app.git/hooks/pre-receive"
    unset -f q
}

# install.sh: installs a release (here from a file:// URL) into a bin folder,
# with the 'mall' alias; checks the checksum; dry-run changes nothing.
test_install() {
    setup_fixture install
    local rel="$T/rel" bin="$T/userbin"
    "$ROOT/tools/package.sh" 1.2.3 "$rel/download/v1.2.3" >/dev/null
    inst() { OUT=$(MIRROR_ALL_BASE_URL="file://$rel" "$ROOT/install.sh" "$@" 2>&1); RC=$?; }

    inst --version 1.2.3 --bin-dir "$bin" --dry-run
    assert_rc 0 "$RC" "install.sh dry-run"
    assert_contains "$OUT" "SHA256 checksum verified." "dry-run: checksum verified"
    assert_contains "$OUT" "Dry-run: would install $bin/mirror-all" "dry-run: plan"
    assert_true "dry-run: nothing installed" test ! -e "$bin"

    inst --version v1.2.3 --bin-dir "$bin"
    assert_rc 0 "$RC" "install.sh"
    assert_eq "mirror-all 1.2.3" "$("$bin/mirror-all" --version)" "mirror-all installed"
    assert_eq "mall 1.2.3" "$("$bin/mall" --version)" "mall alias"
    assert_eq "mirror-all" "$(readlink "$bin/mall")" "mall is a relative symlink"
    assert_contains "$OUT" "is not in your PATH" "PATH hint"

    OUT=$(MIRROR_ALL_BASE_URL="file://$rel" MIRROR_ALL_VERSION=1.2.3 MIRROR_ALL_BIN_DIR="$bin" PATH="$bin:$PATH" "$ROOT/install.sh" 2>&1); RC=$?
    assert_rc 0 "$RC" "install.sh again (environment variables)"
    assert_not_contains "$OUT" "is not in your PATH" "no PATH hint when it is in PATH"

    printf 'tampered' >> "$rel/download/v1.2.3/mirror-all-1.2.3.tar.gz"
    inst --version 1.2.3 --bin-dir "$T/other-bin"
    assert_rc 1 "$RC" "wrong checksum refused"
    assert_contains "$OUT" "invalid checksum" "checksum message"
    assert_true "nothing installed after a wrong checksum" test ! -e "$T/other-bin"

    inst --version 9.9.9 --bin-dir "$T/other-bin"
    assert_rc 1 "$RC" "missing release"
    assert_contains "$OUT" "download failed" "download message"
    inst --bogus
    assert_rc 1 "$RC" "unknown option"
    unset -f inst
}

# =============================================================================
TESTS=(
    test_help_and_version
    test_clean_check_refuses
    test_sync
    test_sync_force
    test_sync_detects_incomplete_fetch
    test_mirror_without_and_with_prune
    test_mirror_verify_detects_mismatch
    test_mirror_preflight_and_failures
    test_external_and_exclude_options
    test_all_in_one
    test_prune_local_and_report
    test_exact_sync_and_mirror
    test_narrow_terminal
    test_branch_only_submodules
    test_source_remote
    test_exclude_own_script
    test_project_repos
    test_config
    test_mall_alias
    test_concise_output
    test_broken_remote_refs
    test_rewrite_detection
    test_uninitialized_not_branch_only
    test_fetch_no_recurse_and_corruption
    test_compare_and_push
    test_reverse_flow
    test_owners_and_fix_remotes
    test_submodule_sync_tracks_target
    test_empty_repository
    test_unmirror
    test_update
    test_install
)

printf '%sgit %s, bash %s%s\n' "$C_BOLD" "$(git version | awk '{print $3}')" "${BASH_VERSION%%(*}" "$C_NC"
for t in "${TESTS[@]}"; do
    [[ -z $FILTER || $t == *"$FILTER"* ]] || continue
    CURRENT_TEST=$t
    before_fail=$FAILED
    printf '%s▶ %s%s\n' "$C_BOLD" "$t" "$C_NC"
    "$t"
    if (( FAILED == before_fail )); then
        printf '  %s✓ ok%s\n' "$C_GREEN" "$C_NC"
    fi
done

printf '\n%s%d assertions passed, %d failed%s\n' "$C_BOLD" "$PASSED" "$FAILED" "$C_NC"
if (( FAILED > 0 )); then
    printf '%sFailures:%s\n' "$C_RED" "$C_NC"
    printf '  - %s\n' "${FAILURES[@]}"
    exit 1
fi
