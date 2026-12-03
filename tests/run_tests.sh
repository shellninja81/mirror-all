#!/usr/bin/env bash
#
# run_tests.sh — test end-to-end di mirror-all (sync, mirror, unmirror, update).
#
# Tutto in locale, senza rete né GitHub:
#   - origin e destinazioni sono repo bare in una cartella temporanea;
#   - `gh` è sostituito da tests/stubs/gh (destinazioni in $GHSTUB/<owner>/<repo>.git);
#   - MIRROR_URL_TEMPLATE fa pushare mirror-all su quelle destinazioni;
#   - git usa una config globale isolata (identità, protocol.file.allow, ...).
#
# Uso: tests/run_tests.sh [FILTRO]   (FILTRO = sottostringa del nome del test)
# Exit code 0 solo se tutti i test passano.

set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
MIRROR="$ROOT/mirror-all"
FILTER=${1:-}

if [[ -t 1 && -z ${NO_COLOR:-} ]]; then
    C_RED=$'\033[0;31m' C_GREEN=$'\033[0;32m' C_BOLD=$'\033[1m' C_NC=$'\033[0m'
else
    C_RED='' C_GREEN='' C_BOLD='' C_NC=''
fi
export NO_COLOR=1   # output degli script senza colori: più facile da confrontare
unset COLUMNS       # layout a larghezza libera; test_narrow_terminal lo imposta

TMP_ROOT=$(mktemp -d)
trap 'rm -rf "$TMP_ROOT"' EXIT

PASSED=0
FAILED=0
declare -a FAILURES=()
CURRENT_TEST=""

# =============================================================================
# ASSERZIONI
# =============================================================================
pass() { PASSED=$((PASSED + 1)); }
fail() {
    FAILED=$((FAILED + 1))
    FAILURES+=("$CURRENT_TEST: $*")
    printf '  %s✗ %s%s\n' "$C_RED" "$*" "$C_NC"
}
assert_eq() {      # assert_eq ATTESO OTTENUTO DESCRIZIONE
    if [[ $1 == "$2" ]]; then pass; else fail "$3 (atteso: '$1', ottenuto: '$2')"; fi
}
assert_rc() {      # assert_rc ATTESO OTTENUTO DESCRIZIONE
    assert_eq "$1" "$2" "$3: exit code"
}
assert_contains() {  # assert_contains TESTO SOTTOSTRINGA DESCRIZIONE
    if [[ $1 == *"$2"* ]]; then pass; else fail "$3 (manca: '$2')"; printf '%s\n' "$1" | tail -n 15 | sed 's/^/      | /'; fi
}
assert_not_contains() {
    if [[ $1 != *"$2"* ]]; then pass; else fail "$3 (presente: '$2')"; fi
}
assert_true() {    # assert_true DESCRIZIONE CMD...
    local desc=$1; shift
    if "$@"; then pass; else fail "$desc"; fi
}

# =============================================================================
# FIXTURE
# =============================================================================
# Struttura (URL relativi come nei progetti reali):
#   app (root, default main)
#   ├── remoteguilibrary -> ../remotegui.git
#   │   └── third_party/protobuf -> ../protobuf.git
#   │       └── third_party/benchmark -> URL ASSOLUTO (da escludere)
#   └── tools -> ../tools.git (update = none)
# In app: branch feature, old; tag v1, v-old; .gitignore con build/.
setup_fixture() {
    T="$TMP_ROOT/$1"
    mkdir -p "$T/src" "$T/gh" "$T/bin" "$T/nogh" "$T/home"

    # git isolato dalla config dell'utente/macchina
    export HOME="$T/home"
    export GIT_CONFIG_NOSYSTEM=1
    export GIT_CONFIG_GLOBAL="$T/home/.gitconfig"
    git config --global user.name test
    git config --global user.email test@example.com
    git config --global init.defaultBranch main
    git config --global protocol.file.allow always
    git config --global advice.detachedHead false

    # gh: stub funzionante in bin/, stub che fallisce sempre in nogh/
    cp "$ROOT/tests/stubs/gh" "$T/bin/gh"
    chmod +x "$T/bin/gh"
    printf '#!/bin/sh\necho "gh $*" >> "%s/nogh/calls.log"\nexit 1\n' "$T" > "$T/nogh/gh"
    chmod +x "$T/nogh/gh"
    export GHSTUB="$T/gh"
    export MIRROR_URL_TEMPLATE="$T/gh/{owner}/{name}.git"
    unset STUB_SCOPES STUB_ACTIONS_FAIL STUB_USER STUB_ACCOUNTS

    S="$T/src"   # origin bare + working copy di chi "lavora su origin" (w/)
    W="$S/work"  # il workspace su cui girano gli script
    local r
    for r in benchmark protobuf remotegui tools app; do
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
        cd "$S/w/remotegui" || exit 1
        git submodule -q add ../protobuf.git third_party/protobuf
        git commit -qm "add protobuf"
        git push -q origin main
    )
    (
        cd "$S/w/app" || exit 1
        git submodule -q add ../remotegui.git remoteguilibrary
        git submodule -q add ../tools.git tools
        git config -f .gitmodules submodule.tools.update none
        echo "build/" > .gitignore
        git add -A
        git commit -qm "add submodules"
        git branch feature
        git branch old
        git tag v1
        git tag -a v-old -m "tag annotato"
        git push -q origin main feature old v1 v-old
    )
    git clone -q --recurse-submodules "$S/app.git" "$W" 2>/dev/null
    git -C "$W" branch -q --track feature origin/feature
}

# Esecuzione degli script: OUT = output (stdout+stderr), RC = exit code.
# Nessun --exclude: benchmark (URL assoluto) dev'essere saltato in automatico.
run_sync()   { OUT=$(PATH="$T/nogh:$PATH" "$MIRROR" sync -C "$W" "$@" 2>&1); RC=$?; }
run_mirror() { OUT=$(PATH="$T/bin:$PATH" "$MIRROR" mirror -C "$W" "$@" 2>&1); RC=$?; }
run_all()    { OUT=$(PATH="$T/bin:$PATH" "$MIRROR" -C "$W" "$@" 2>&1); RC=$?; }
run_unmirror() { OUT=$(PATH="$T/bin:$PATH" "$MIRROR" unmirror -C "$W" "$@" 2>&1 </dev/null); RC=$?; }

# Ref di un repo (branch e tag, senza HEAD e senza peeled ^{})
refs_of() { git ls-remote "$1" | grep -v -e 'HEAD$' -e '\^{}$' | sort; }
same_refs() { [[ "$(refs_of "$1")" == "$(refs_of "$2")" ]]; }
dest() { printf '%s/gh/me/%s.git\n' "$T" "$1"; }

# Stato locale complessivo del workspace (per verificare che un dry-run non cambi nulla)
snapshot() {
    local p
    for p in . remoteguilibrary remoteguilibrary/third_party/protobuf; do
        git -C "$W/$p" for-each-ref
        git -C "$W/$p" rev-parse HEAD
        git -C "$W/$p" remote -v
    done | cksum
}

# Rende origin irraggiungibile mantenendo i nomi dei repo (come quando si hanno
# solo le credenziali di destinazione); origin_online ripristina.
declare -A SAVED_ORIGIN=()
origin_offline() {
    local p url
    for p in . remoteguilibrary remoteguilibrary/third_party/protobuf; do
        url=$(git -C "$W/$p" remote get-url origin)
        SAVED_ORIGIN[$p]=$url
        git -C "$W/$p" remote set-url origin "$T/irraggiungibile/$(basename "$url")"
    done
}
origin_online() {
    local p
    for p in "${!SAVED_ORIGIN[@]}"; do
        git -C "$W/$p" remote set-url origin "${SAVED_ORIGIN[$p]}"
    done
}

# Cambiamenti su origin usati da più test:
#   app: commit nuovo su main e feature, branch "mai-scaricato", branch old e tag
#        v-old cancellati, tag v2; nuovo commit di remotegui registrato.
#   remotegui: default rinominato main -> trunk.
#   protobuf: commit nuovo, registrato in remotegui.
change_origin() {
    (
        set -e
        cd "$S/w/protobuf"
        git commit -q --allow-empty -m "pb 2"
        git push -q origin main

        cd "$S/w/remotegui"
        git submodule -q update --init
        git -C third_party/protobuf pull -q origin main
        git add third_party/protobuf
        git commit -qm "bump protobuf"
        git push -q origin main
        git push -q origin main:trunk
        git -C "$S/remotegui.git" symbolic-ref HEAD refs/heads/trunk
        git push -q origin :main

        cd "$S/w/app"
        git pull -q origin main
        git submodule -q update --init remoteguilibrary
        git -C remoteguilibrary fetch -q origin
        git -C remoteguilibrary checkout -q origin/trunk
        git add remoteguilibrary
        echo "nuovo" > nuovo.txt
        git add nuovo.txt
        git commit -qm "bump remotegui + file"
        git push -q origin main
        git checkout -q -B feature origin/feature
        git commit -q --allow-empty -m "feature 2"
        git push -q origin feature
        git branch mai-scaricato
        git push -q origin mai-scaricato :old
        git tag v2
        git push -q origin v2 :refs/tags/v-old
        git checkout -q main
    )
}

# =============================================================================
# TEST
# =============================================================================

test_help_and_version() {
    OUT=$("$MIRROR" --version 2>&1); RC=$?
    assert_rc 0 "$RC" "mirror-all --version"
    assert_eq "mirror-all dev" "$OUT" "versione di sviluppo"
    OUT=$("$MIRROR" --help 2>&1); RC=$?
    assert_rc 0 "$RC" "--help"
    assert_contains "$OUT" "Usage: mirror-all <command> [options]" "--help: uso"
    local c
    for c in sync mirror all unmirror status compare push remotes config exclude repos update; do
        assert_contains "$OUT" "  $c " "--help mostra il comando $c"
    done
    OUT=$(cd "$TMP_ROOT" && "$MIRROR" 2>&1); RC=$?
    assert_rc 0 "$RC" "senza parametri: exit 0"
    assert_contains "$OUT" "Examples:" "senza parametri: help con gli esempi"
    assert_contains "$OUT" "mirror --prune --dry-run" "senza parametri: esempi dei comandi"
    assert_not_contains "$OUT" "Pre-volo" "senza parametri: nessuna operazione"
    OUT=$("$MIRROR" nome-posizionale 2>&1); RC=$?
    assert_rc 1 "$RC" "argomento posizionale rifiutato"
    assert_contains "$OUT" "--name" "suggerisce --name"
}

test_clean_check_refuses() {
    setup_fixture clean

    touch "$W/nuovo-non-tracciato.txt"
    run_sync -n
    assert_rc 1 "$RC" "file non tracciato nella root"
    assert_contains "$OUT" "file modificati, in stage o non tracciati" "messaggio file non tracciato"
    rm "$W/nuovo-non-tracciato.txt"

    echo x > "$W/remoteguilibrary/third_party/protobuf/f.txt"
    git -C "$W/remoteguilibrary/third_party/protobuf" add f.txt
    run_sync -n
    assert_rc 1 "$RC" "file in stage in un sottomodulo annidato"
    assert_contains "$OUT" "remoteguilibrary/third_party/protobuf:" "indica il sottomodulo"
    git -C "$W/remoteguilibrary/third_party/protobuf" rm -q --cached f.txt
    rm "$W/remoteguilibrary/third_party/protobuf/f.txt"

    # Script copiati nella root del workspace e ignorati: ammessi
    cp "$MIRROR" "$W/"
    printf 'mirror-all\n' >> "$W/.git/info/exclude"
    run_sync -n
    assert_rc 0 "$RC" "script nella root ma ignorato"
    rm "$W/mirror-all"

    mkdir -p "$W/build" && touch "$W/build/a.o"
    run_sync -n
    assert_rc 0 "$RC" "file ignorato da .gitignore ammesso"
    assert_contains "$OUT" "Nessuna modifica locale" "nessuna modifica rilevata"
    rm -rf "$W/build"

    # Commit non pushati su un branch che segue origin: non blocca, sync non lo tocca
    git -C "$W" checkout -q feature
    git -C "$W" commit -q --allow-empty -m "solo locale"
    git -C "$W" checkout -q main
    local feature_local
    feature_local=$(git -C "$W" rev-parse feature)
    git -C "$S/w/app" fetch -q origin
    git -C "$S/w/app" checkout -q -B feature origin/feature
    git -C "$S/w/app" commit -q --allow-empty -m "feature avanti su origin"
    git -C "$S/w/app" push -q origin feature
    git -C "$S/w/app" checkout -q main
    run_sync
    assert_rc 0 "$RC" "commit non pushato non blocca"
    assert_contains "$OUT" "branch 'feature' ha 1 commit solo locali (upstream origin/feature): sync non lo modifica" "avviso commit non pushato"
    assert_eq "$feature_local" "$(git -C "$W" rev-parse feature)" "branch con commit non pushati non modificato"
    git -C "$W" branch -q -f feature origin/feature

    # Commit locali su un branch SENZA upstream: sync non lo tocca, solo avviso
    git -C "$W" checkout -q -b locale-senza-upstream
    git -C "$W" commit -q --allow-empty -m "lavoro locale"
    git -C "$W" checkout -q main
    run_sync
    assert_rc 0 "$RC" "branch senza upstream con commit locali non blocca"
    assert_contains "$OUT" "branch 'locale-senza-upstream' ha 1 commit solo locali (senza upstream)" "avviso branch senza upstream"
    git -C "$W" branch -q -D locale-senza-upstream

    # Upstream cancellato su origin ([gone]) e poi ricreato con lo stesso nome:
    # il check non blocca (upstream assente prima del fetch) e sync non deve
    # sovrascrivere il branch locale dopo il fetch.
    git -C "$W" checkout -q -b effimero
    git -C "$W" commit -q --allow-empty -m "base effimero"
    git -C "$W" push -q -u origin effimero
    git -C "$W" commit -q --allow-empty -m "solo locale effimero"
    git -C "$W" checkout -q main
    git -C "$S/app.git" update-ref -d refs/heads/effimero
    git -C "$W" fetch -q --prune origin
    local before_eff
    before_eff=$(git -C "$W" rev-parse effimero)
    run_sync -n
    assert_rc 0 "$RC" "upstream [gone] con commit locali non blocca"
    assert_contains "$OUT" "Branch locale 'effimero': origin/effimero non esiste più su origin, lasciato invariato (--prune-local per eliminarlo)" "avviso upstream rimosso"
    git -C "$S/w/app" fetch -q origin
    git -C "$S/w/app" checkout -q -B effimero origin/main
    git -C "$S/w/app" commit -q --allow-empty -m "effimero ricreato su origin"
    git -C "$S/w/app" push -q origin effimero
    git -C "$S/w/app" checkout -q main
    run_sync
    assert_rc 0 "$RC" "sync con upstream ricreato"
    assert_contains "$OUT" "Branch locale 'effimero': 2 commit solo locali, lasciato invariato" "branch con commit locali protetto"
    assert_eq "$before_eff" "$(git -C "$W" rev-parse effimero)" "branch locale non sovrascritto"
    git -C "$W" branch -q -D effimero
    git -C "$S/w/app" push -q origin :effimero
    git -C "$S/w/app" branch -q -D effimero
    git -C "$W" fetch -q --prune origin

    git -C "$W" rev-parse HEAD > "$W/.git/MERGE_HEAD"
    run_sync -n
    assert_rc 1 "$RC" "merge in corso"
    assert_contains "$OUT" "operazione git in corso (MERGE_HEAD)" "messaggio merge in corso"
    rm "$W/.git/MERGE_HEAD"

    touch "$W/n.txt"
    run_mirror -n
    assert_rc 1 "$RC" "anche mirror (e in dry-run) rifiuta"
    rm "$W/n.txt"
}

test_sync() {
    setup_fixture sync
    change_origin

    local before
    before=$(snapshot)
    run_sync -n
    assert_rc 0 "$RC" "sync dry-run"
    assert_contains "$OUT" "Anteprima fetch" "anteprima del fetch"
    assert_contains "$OUT" "Pull (branch corrente) 'main'" "dry-run calcolato sullo stato reale di origin"
    assert_eq "$before" "$(snapshot)" "dry-run non modifica nulla"

    run_sync
    assert_rc 0 "$RC" "sync"
    assert_contains "$(head -n1 <<<"$OUT")" "▶ src/app · sync" "prima riga: nome del repository"
    assert_contains "$OUT" "Cartella:          $W" "cartella nell'intestazione"
    assert_contains "$OUT" "Riepilogo · src/app" "nome del repository nel riepilogo"
    assert_contains "$OUT" "✔ Completato senza errori" "verdetto finale"
    assert_eq "" "$(cat "$T/nogh/calls.log" 2>/dev/null)" "sync non usa gh"
    assert_contains "$OUT" "Pull (branch corrente) 'main' ← origin/main" "pull del branch corrente"
    assert_contains "$OUT" "Verifica fetch:" "verifica del fetch"
    assert_eq "$(git -C "$S/app.git" rev-parse main)" "$(git -C "$W" rev-parse main)" "main locale == origin"
    assert_eq "nuovo" "$(cat "$W/nuovo.txt" 2>/dev/null)" "working tree aggiornata"
    assert_eq "$(git -C "$S/app.git" rev-parse feature)" "$(git -C "$W" rev-parse feature)" "branch locale non corrente aggiornato"
    assert_true "branch mai scaricato presente come origin/*" git -C "$W" show-ref -q --verify refs/remotes/origin/mai-scaricato
    assert_true "branch cancellato su origin rimosso da origin/*" bash -c "! git -C '$W' show-ref -q --verify refs/remotes/origin/old"
    assert_eq "$(git -C "$S/app.git" tag | sort)" "$(git -C "$W" tag | sort)" "tag locali == origin (v-old rimosso, v2 aggiunto)"
    assert_eq "origin/trunk" "$(git -C "$W/remoteguilibrary" symbolic-ref --short refs/remotes/origin/HEAD)" "default rinominato nel sottomodulo"
    assert_eq "$(git -C "$W" rev-parse HEAD:remoteguilibrary)" "$(git -C "$W/remoteguilibrary" rev-parse HEAD)" "sottomodulo sul commit registrato"
    assert_eq "$(git -C "$W/remoteguilibrary" rev-parse HEAD:third_party/protobuf)" \
              "$(git -C "$W/remoteguilibrary/third_party/protobuf" rev-parse HEAD)" "sottomodulo annidato sul commit registrato"
    assert_eq "" "$(git -C "$W" status --porcelain)" "working tree pulita"
    assert_contains "$OUT" "▸ tools — SKIP: update = none" "update = none saltato"
    assert_contains "$OUT" "▸ remoteguilibrary/third_party/protobuf/third_party/benchmark — SKIP: sottomodulo esterno" "sottomodulo esterno saltato in automatico"

    run_sync
    assert_contains "$OUT" "Branch corrente 'main': già allineato" "rilancio: già allineato"
}

test_sync_force() {
    setup_fixture force
    change_origin
    local pb="$W/remoteguilibrary/third_party/protobuf"
    touch "$W/non-tracciato.txt"
    git -C "$W" checkout -q feature
    git -C "$W" commit -q --allow-empty -m "solo locale su feature"
    git -C "$W" checkout -q main
    echo locale > "$pb/modificato.txt"
    local main_before feature_before pb_head_before
    main_before=$(git -C "$W" rev-parse main)
    feature_before=$(git -C "$W" rev-parse feature)
    pb_head_before=$(git -C "$pb" rev-parse HEAD)

    run_sync
    assert_rc 1 "$RC" "senza --force si ferma"
    assert_contains "$OUT" "--force" "suggerisce --force"

    run_sync --force
    assert_rc 0 "$RC" "sync --force"
    assert_contains "$OUT" "--force: proseguo" "avviso --force"
    assert_true "branch nuovo di origin scaricato" git -C "$W" show-ref -q --verify refs/remotes/origin/mai-scaricato
    assert_eq "$(git -C "$S/app.git" tag | sort)" "$(git -C "$W" tag | sort)" "tag allineati"
    assert_eq "$main_before" "$(git -C "$W" rev-parse main)" "branch corrente non tirato (working tree modificata)"
    assert_contains "$OUT" "nessun pull (--force)" "pull saltato"
    assert_eq "$feature_before" "$(git -C "$W" rev-parse feature)" "branch con commit solo locali intatto"
    assert_true "file non tracciato intatto" test -f "$W/non-tracciato.txt"
    assert_eq "locale" "$(cat "$pb/modificato.txt")" "file nel sottomodulo intatto"
    assert_eq "$pb_head_before" "$(git -C "$pb" rev-parse HEAD)" "checkout del sottomodulo modificato intatto"
    assert_contains "$OUT" "Submodule update saltato: modifiche locali (--force)" "submodule update saltato"
    assert_true "fetch fatto anche nel sottomodulo modificato" \
        git -C "$pb" merge-base --is-ancestor "$(git -C "$S/protobuf.git" rev-parse main)" refs/remotes/origin/main

    run_mirror --force -n
    assert_rc 0 "$RC" "mirror --force con modifiche locali"
}

test_sync_detects_incomplete_fetch() {
    setup_fixture fakefetch
    # git finto che non scarica nulla: la verifica deve accorgersene
    mkdir -p "$T/fakegit"
    # shellcheck disable=SC2016  # "$@" deve restare letterale nello script generato
    printf '#!/bin/sh\nfor a in "$@"; do [ "$a" = fetch ] && exit 0; done\nexec %s "$@"\n' "$(command -v git)" > "$T/fakegit/git"
    chmod +x "$T/fakegit/git"
    git -C "$S/w/app" branch nuovo-su-origin
    git -C "$S/w/app" push -q origin nuovo-su-origin
    OUT=$(PATH="$T/fakegit:$T/nogh:$PATH" "$MIRROR" sync -C "$W" --no-submodules 2>&1); RC=$?
    assert_rc 1 "$RC" "fetch incompleto"
    assert_contains "$OUT" "non allineato in locale: branch nuovo-su-origin" "branch mancante segnalato"
    assert_contains "$OUT" "verifica fetch fallita" "FAIL della verifica"
}

test_mirror_without_and_with_prune() {
    setup_fixture mirror
    run_sync >/dev/null
    origin_offline   # mirror non deve mai contattare origin

    run_mirror
    assert_rc 0 "$RC" "primo mirror"
    assert_contains "$(head -n1 <<<"$OUT")" "/app · mirror" "mirror: prima riga con il nome del repository"
    local r
    for r in app remotegui protobuf; do
        assert_true "$r: destinazione == origin" same_refs "$S/$r.git" "$(dest "$r")"
    done
    assert_true "nessun branch HEAD sulla destinazione" bash -c "! git ls-remote '$(dest app)' | grep -q 'refs/heads/HEAD'"
    assert_true "sottomodulo esterno non creato" test ! -d "$(dest benchmark)"
    assert_true "sottomodulo update=none non creato" test ! -d "$(dest tools)"
    assert_contains "$OUT" "verificato" "verifica dopo il push"
    assert_eq "3" "$(sort -u "$T/gh/actions.log" | grep -c .)" "Actions disabilitate per default su 3 repo"
    : > "$T/gh/actions.log"
    run_mirror --keep-actions
    assert_rc 0 "$RC" "mirror con --keep-actions"
    assert_eq "" "$(cat "$T/gh/actions.log")" "--keep-actions non tocca Actions"

    # Cambi su origin: sync con le credenziali di origine, poi mirror offline
    origin_online
    change_origin
    run_sync >/dev/null
    assert_rc 0 "$RC" "sync dopo i cambi"
    origin_offline

    local d
    d=$(dest app)
    git -C "$d" update-ref refs/heads/stale "$(git -C "$d" rev-parse main)"

    run_mirror
    assert_rc 0 "$RC" "mirror senza prune"
    assert_true "senza prune: old resta" git -C "$d" show-ref -q --verify refs/heads/old
    assert_true "senza prune: v-old resta" git -C "$d" show-ref -q --verify refs/tags/v-old
    assert_true "senza prune: mai-scaricato creato" git -C "$d" show-ref -q --verify refs/heads/mai-scaricato
    assert_contains "$OUT" "Senza --prune restano sulla destinazione" "segnala i ref in più"

    local before
    before=$(refs_of "$d")
    run_mirror -n --prune
    assert_rc 0 "$RC" "anteprima con prune"
    assert_contains "$OUT" "✘ cancella  branch stale" "anteprima: cancella stale"
    assert_contains "$OUT" "✘ cancella  branch old" "anteprima: cancella old"
    assert_contains "$OUT" "✘ cancella  tag v-old" "anteprima: cancella v-old"
    assert_not_contains "$OUT" "verificato" "dry-run non si dichiara verificato"
    assert_eq "$before" "$(refs_of "$d")" "dry-run non modifica la destinazione"

    run_mirror --prune
    assert_rc 0 "$RC" "mirror con prune"
    for r in app remotegui protobuf; do
        assert_true "$r: con prune destinazione == origin 1:1" same_refs "$S/$r.git" "$(dest "$r")"
    done
    assert_eq "trunk" "$(git -C "$(dest remotegui)" symbolic-ref --short HEAD)" "default rinominato sulla destinazione"
    assert_contains "$OUT" "verificato 1:1" "verifica 1:1"
    origin_online
}

test_mirror_verify_detects_mismatch() {
    setup_fixture verify
    run_sync >/dev/null
    run_mirror --no-submodules >/dev/null
    local d sha
    d=$(dest app)
    sha=$(git -C "$d" rev-parse main)
    # destinazione "disobbediente": il prune cancella "zombie", l'hook lo ricrea
    git -C "$d" update-ref refs/heads/zombie "$sha"
    printf '#!/bin/sh\ngit update-ref refs/heads/zombie %s\n' "$sha" > "$d/hooks/post-receive"
    chmod +x "$d/hooks/post-receive"
    run_mirror --no-submodules --prune
    assert_rc 1 "$RC" "verifica fallita"
    assert_contains "$OUT" "in più o diverso sulla destinazione: branch zombie" "differenza elencata"
}

test_mirror_preflight_and_failures() {
    setup_fixture preflight
    run_sync >/dev/null

    run_mirror -n
    assert_rc 0 "$RC" "URL assoluto: nessun errore"
    assert_contains "$OUT" "Esterno, non copiato: remoteguilibrary/third_party/protobuf/third_party/benchmark" "esterno segnalato nel pre-volo"
    assert_contains "$OUT" "▸ remoteguilibrary/third_party/protobuf/third_party/benchmark — SKIP: sottomodulo esterno (URL assoluto)" "esterno saltato"

    run_mirror --include-external -n
    assert_contains "$OUT" "Sottomodulo esterno copiato (--include-external)" "--include-external avvisa"

    git -C "$W/remoteguilibrary" submodule deinit -q -f third_party/protobuf
    run_mirror
    assert_rc 1 "$RC" "sottomodulo non inizializzato"
    assert_contains "$OUT" "non inizializzato (esegui prima 'sync')" "suggerisce sync"
    run_sync >/dev/null

    # Destinazione nuova (owner "altro"): se Actions non si spegne, nessun push
    export STUB_ACTIONS_FAIL=1
    run_mirror --no-submodules -o altro
    unset STUB_ACTIONS_FAIL
    assert_rc 1 "$RC" "Actions non disattivabili"
    assert_contains "$OUT" "impossibile disabilitare GitHub Actions" "messaggio Actions"
    assert_eq "" "$(git ls-remote "$T/gh/altro/app.git" 2>/dev/null | grep refs/heads/ || true)" "nessun push senza Actions spente"
}

test_external_and_exclude_options() {
    setup_fixture options
    # --include-external: anche benchmark (URL assoluto) viene sincronizzato e copiato
    run_sync --include-external
    assert_rc 0 "$RC" "sync --include-external"
    assert_contains "$OUT" "▸ benchmark (remoteguilibrary/third_party/protobuf/third_party/benchmark)" "sync include l'esterno"
    run_mirror --include-external
    assert_rc 0 "$RC" "mirror --include-external"
    assert_true "esterno copiato" same_refs "$S/benchmark.git" "$(dest benchmark)"

    # --exclude: esclude un sottomodulo "nostro" e tutto ciò che contiene
    rm -rf "$T/gh/me"
    run_sync --exclude remoteguilibrary/third_party/protobuf
    assert_rc 0 "$RC" "sync --exclude"
    assert_contains "$OUT" "▸ remoteguilibrary/third_party/protobuf — SKIP: escluso (--exclude)" "sync salta l'escluso"
    run_mirror --exclude remoteguilibrary/third_party/protobuf
    assert_rc 0 "$RC" "mirror --exclude"
    assert_true "escluso non creato" test ! -d "$(dest protobuf)"
    assert_true "contenuto dell'escluso non creato" test ! -d "$(dest benchmark)"
    assert_true "il resto è copiato" same_refs "$S/remotegui.git" "$(dest remotegui)"

    # git config mirror-all.exclude: esclusione permanente, senza --exclude
    rm -rf "$T/gh/me"
    git -C "$W" config --add mirror-all.exclude '*third_party/*'
    run_sync
    assert_rc 0 "$RC" "sync con mirror-all.exclude"
    assert_contains "$OUT" "--exclude *third_party/* (git config)" "banner: esclusione da git config"
    assert_contains "$OUT" "▸ remoteguilibrary/third_party/protobuf — SKIP: escluso (--exclude)" "sync salta third_party"
    run_mirror
    assert_rc 0 "$RC" "mirror con mirror-all.exclude"
    assert_true "third_party non creato" test ! -d "$(dest protobuf)"
    assert_true "il resto è copiato (config)" same_refs "$S/remotegui.git" "$(dest remotegui)"
    run_mirror -n --exclude '*third_party/*'
    assert_rc 0 "$RC" "stesso glob da CLI e config"
    assert_not_contains "$OUT" "(git config)" "glob già passato da CLI: non duplicato"
    OUT=$(PATH="$T/bin:$PATH" "$MIRROR" status -C "$W" 2>&1); RC=$?
    assert_contains "$OUT" "--exclude *third_party/* (git config)" "report usa la config"
    git -C "$W" config --unset-all mirror-all.exclude

    # Comando 'exclude': help, add, list, remove, clear
    OUT=$("$MIRROR" exclude --help 2>&1); RC=$?
    assert_rc 0 "$RC" "exclude --help"
    assert_contains "$OUT" "exclude add '*third_party/*'" "help di exclude con esempi"
    OUT=$("$MIRROR" exclude -C "$W" 2>&1); RC=$?
    assert_rc 0 "$RC" "exclude senza azione = list"
    assert_contains "$OUT" "nessuna · aggiungine con" "list vuota"
    OUT=$("$MIRROR" exclude add '*third_party/*' -C "$W" -n 2>&1); RC=$?
    assert_contains "$OUT" "[DRY]" "exclude add in dry-run"
    assert_eq "" "$(git -C "$W" config --get-all mirror-all.exclude)" "dry-run: config invariata"
    OUT=$("$MIRROR" exclude add '*third_party/*' 'tools/' -C "$W" 2>&1); RC=$?
    assert_rc 0 "$RC" "exclude add"
    assert_eq $'*third_party/*\ntools' "$(git -C "$W" config --get-all mirror-all.exclude)" "glob salvati (senza / finale)"
    OUT=$("$MIRROR" exclude add '*third_party/*' -C "$W" 2>&1)
    assert_contains "$OUT" "Già presente: *third_party/*" "duplicato ignorato"
    OUT=$("$MIRROR" exclude list -C "$W" 2>&1); RC=$?
    assert_rc 0 "$RC" "exclude list"
    assert_contains "$OUT" "remoteguilibrary/third_party/protobuf" "list mostra i sottomoduli esclusi"
    OUT=$("$MIRROR" exclude remove '*third_party/*' -C "$W" 2>&1); RC=$?
    assert_rc 0 "$RC" "exclude remove (glob con caratteri speciali)"
    assert_eq "tools" "$(git -C "$W" config --get-all mirror-all.exclude)" "rimosso solo quel glob"
    OUT=$("$MIRROR" exclude clear -C "$W" 2>&1); RC=$?
    assert_rc 0 "$RC" "exclude clear"
    assert_eq "" "$(git -C "$W" config --get-all mirror-all.exclude)" "tutte rimosse"
    OUT=$("$MIRROR" exclude add -C "$W" 2>&1); RC=$?
    assert_rc 1 "$RC" "exclude add senza glob"
    OUT=$("$MIRROR" exclude boh -C "$W" 2>&1); RC=$?
    assert_rc 2 "$RC" "azione sconosciuta"
}

test_all_in_one() {
    setup_fixture all
    change_origin
    run_all --prune
    assert_rc 0 "$RC" "sync + mirror in un colpo"
    assert_contains "$OUT" "sync      root OK" "riepilogo sync"
    assert_contains "$OUT" "mirror    root OK" "riepilogo mirror"
    local r
    for r in app remotegui protobuf; do
        assert_true "$r: destinazione == origin" same_refs "$S/$r.git" "$(dest "$r")"
    done

    # comando esplicito 'all': stesso comportamento
    OUT=$(PATH="$T/bin:$PATH" "$MIRROR" all -C "$W" --prune -n 2>&1); RC=$?
    assert_rc 0 "$RC" "comando all"
    assert_contains "$OUT" "mirror    root OK" "all: sync + mirror"
}

test_prune_local_and_report() {
    setup_fixture prunelocal
    run_sync >/dev/null
    run_mirror >/dev/null
    # branch che segue origin, con un commit solo locale; poi cancellato su origin
    git -C "$W" checkout -q -b effimero
    git -C "$W" commit -q --allow-empty -m "base"
    git -C "$W" push -q -u origin effimero
    git -C "$W" commit -q --allow-empty -m "solo locale"
    git -C "$W" checkout -q main
    git -C "$S/app.git" update-ref -d refs/heads/effimero
    # branch che segue origin e viene cancellato, senza commit solo locali
    git -C "$W" branch -q --track pulito origin/feature
    git -C "$S/w/app" push -q origin feature:pulito-remoto
    git -C "$W" fetch -q origin
    git -C "$W" branch -q -u origin/pulito-remoto pulito
    git -C "$S/app.git" update-ref -d refs/heads/pulito-remoto
    local effimero_sha
    effimero_sha=$(git -C "$W" rev-parse effimero)

    # report: legge origin dal vivo, quindi vede l'upstream rimosso anche con ref locali scaduti
    OUT=$(PATH="$T/nogh:$PATH" "$MIRROR" status -C "$W" --no-submodules 2>&1); RC=$?
    assert_rc 0 "$RC" "report"
    assert_contains "$(head -n1 <<<"$OUT")" "▶ src/app · status" "report: intestazione"
    assert_contains "$OUT" "effimero · origin/effimero non esiste più · 1 commit solo locali" "report: upstream rimosso con commit locali"
    assert_contains "$OUT" "ref origin/* locali non esistono più su origin" "report: ref scaduti"
    assert_contains "$OUT" "da creare 2" "report: confronto con la destinazione"
    assert_contains "$OUT" "sync --prune-local" "report: suggerisce --prune-local"
    assert_eq "" "$(cat "$T/nogh/calls.log" 2>/dev/null)" "report non usa gh"

    # sync senza --prune-local: avvisa e lascia tutto
    run_sync --no-submodules
    assert_rc 0 "$RC" "sync senza --prune-local"
    assert_true "branch effimero ancora presente" git -C "$W" show-ref -q --verify refs/heads/effimero

    # --prune-local in dry-run: nulla cambia
    run_sync --no-submodules --prune-local -n
    assert_contains "$OUT" "Elimino il branch locale 'effimero'" "dry-run elenca l'eliminazione"
    assert_true "dry-run non elimina" git -C "$W" show-ref -q --verify refs/heads/effimero

    # --prune-local reale: elimina, con backup solo per chi ha commit solo locali
    run_sync --no-submodules --prune-local
    assert_rc 0 "$RC" "sync --prune-local"
    assert_true "effimero eliminato" bash -c "! git -C '$W' show-ref -q --verify refs/heads/effimero"
    assert_true "pulito eliminato" bash -c "! git -C '$W' show-ref -q --verify refs/heads/pulito"
    local bundle
    bundle=$(find "$W/.git/mirror-all-backup" -name 'effimero-*.bundle' | head -n1)
    assert_true "backup creato" test -f "$bundle"
    assert_contains "$(git -C "$W" bundle list-heads "$bundle" 2>/dev/null)" "$effimero_sha refs/heads/effimero" "backup recuperabile con lo stesso commit"
    assert_eq "1" "$(find "$W/.git/mirror-all-backup" -name '*.bundle' | grep -c .)" "nessun backup per il branch senza commit locali"

    # il branch corrente non viene mai eliminato
    git -C "$W" checkout -q -b corrente
    git -C "$W" push -q -u origin corrente
    git -C "$W" commit -q --allow-empty -m "locale"
    git -C "$S/app.git" update-ref -d refs/heads/corrente
    run_sync --no-submodules --prune-local
    assert_true "branch corrente non eliminato" git -C "$W" show-ref -q --verify refs/heads/corrente
    git -C "$W" checkout -q main
}

# long_lines MAX TESTO — righe di TESTO più lunghe di MAX caratteri (UTF-8)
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
    # Larghezza libera (output su pipe, COLUMNS non impostata): tabella su una riga
    run_sync -n
    assert_rc 0 "$RC" "sync dry-run"
    assert_contains "$OUT" "pull da eseguire" "dry-run: pull da eseguire, non eseguito"
    assert_contains "$OUT" "branch da aggiornare:" "dry-run: branch da aggiornare"
    assert_not_contains "$OUT" "pull eseguito" "dry-run: niente 'pull eseguito'"
    assert_contains "$OUT" "STATO TIPO  REPOSITORY" "intestazione tabella"
    assert_contains "$OUT" "  NOTE" "larghezza libera: colonna NOTE"

    # Terminale stretto: nessuna riga del riepilogo e del report supera COLUMNS
    OUT=$(COLUMNS=70 PATH="$T/nogh:$PATH" "$MIRROR" sync -n -C "$W" 2>&1); RC=$?
    assert_rc 0 "$RC" "sync dry-run, 70 colonne"
    assert_contains "$OUT" "REPOSITORY · path · note" "70 colonne: layout compatto"
    assert_eq "" "$(long_lines 70 "$(sed -n '/Riepilogo/,$p' <<<"$OUT")")" "70 colonne: riepilogo entro la larghezza"
    assert_contains "$OUT" "  SKIP: sottomodulo esterno" "70 colonne: motivo dello SKIP a capo"

    run_sync >/dev/null
    run_mirror >/dev/null
    OUT=$(COLUMNS=70 PATH="$T/nogh:$PATH" "$MIRROR" status -C "$W" 2>&1); RC=$?
    assert_rc 0 "$RC" "report, 70 colonne"
    assert_eq "" "$(long_lines 70 "$(sed -n '/Report branch/,$p' <<<"$OUT")")" "70 colonne: report entro la larghezza"
    assert_contains "$OUT" "allineati" "70 colonne: conteggi presenti"
}

# Sottomoduli dichiarati solo su un branch diverso da quello in checkout:
#   app, branch con-extra: libs/extra -> ../extra.git (branch main, dev; tag e1)
#     extra, main: deep -> ../deep.git (annidato, anch'esso solo su quel branch)
#   app, branch con-esterno: vendor/x -> URL assoluto (non copiato)
#   app, branch altro-path: remoteguilibrary anche in alt/rg (stesso repo: già coperto)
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
        git checkout -q -b con-extra
        git submodule -q add ../extra.git libs/extra
        git commit -qm "add extra"
        git push -q origin con-extra
        git checkout -q main
        git checkout -q -b con-esterno
        git submodule -q add "$S/ext.git" vendor/x
        git commit -qm "add esterno"
        git push -q origin con-esterno
        git checkout -q main
        git checkout -q -b altro-path
        git submodule -q add ../remotegui.git alt/rg
        git commit -qm "stesso repo, altro path"
        git push -q origin altro-path
        git checkout -q main
    ) >/dev/null 2>&1
}

test_branch_only_submodules() {
    setup_fixture branchsub
    add_branch_submodules
    local cache="$W/.git/mirror-all/submodules"

    # dry-run: elenca il sottomodulo, non crea nulla
    run_sync >/dev/null    # porta in locale i branch nuovi di app
    rm -rf "$cache"
    run_sync -n
    assert_rc 0 "$RC" "sync dry-run"
    assert_contains "$OUT" "Sottomoduli presenti solo su altri branch" "dry-run: sezione dei sottomoduli di altri branch"
    assert_contains "$OUT" "libs/extra @con-extra" "dry-run: sottomodulo del branch con-extra"
    assert_contains "$OUT" "copia locale da creare · 2 branch, 1 tag" "dry-run: anteprima della copia locale"
    assert_true "dry-run: nessuna copia locale" test ! -e "$cache"

    # sync reale: copia locale bare, anche per il sottomodulo annidato
    run_sync
    assert_rc 0 "$RC" "sync con sottomoduli di altri branch"
    assert_contains "$OUT" "deep @main" "sottomodulo annidato nella copia locale"
    assert_not_contains "$OUT" "vendor/x" "sottomodulo esterno di altri branch ignorato"
    assert_not_contains "$OUT" "alt/rg" "stesso repo su un altro path: già coperto"
    local extra_dir deep_dir
    extra_dir=$(find "$cache" -maxdepth 1 -name 'extra-*.git' | head -n1)
    deep_dir=$(find "$cache" -maxdepth 1 -name 'deep-*.git' | head -n1)
    assert_true "copia locale di extra" test -d "$extra_dir"
    assert_true "copia locale di deep" test -d "$deep_dir"
    assert_eq "true" "$(git -C "$extra_dir" rev-parse --is-bare-repository)" "copia locale bare"
    assert_true "branch dev di extra nella copia" git -C "$extra_dir" show-ref -q --verify refs/remotes/origin/dev
    assert_true "tag e1 di extra nella copia" git -C "$extra_dir" show-ref -q --verify refs/tags/e1
    assert_true "working tree invariata: libs/extra assente" test ! -e "$W/libs/extra"

    # origin cambia: sync aggiorna la copia locale
    git -C "$S/w/extra" commit -q --allow-empty -m "extra 2"
    git -C "$S/w/extra" push -q origin main
    run_sync
    assert_eq "$(git -C "$S/extra.git" rev-parse main)" "$(git -C "$extra_dir" rev-parse refs/remotes/origin/main)" \
        "sync aggiorna la copia locale"

    # mirror: repo creati e copiati 1:1
    run_mirror --prune
    assert_rc 0 "$RC" "mirror con sottomoduli di altri branch"
    assert_true "extra copiato 1:1" same_refs "$S/extra.git" "$(dest extra)"
    assert_true "deep copiato 1:1" same_refs "$S/deep.git" "$(dest deep)"
    assert_true "esterno non copiato" test ! -e "$(dest ext)"
    assert_true "alt/rg non duplicato" test ! -e "$(dest rg)"
    assert_eq "$(dest extra)" "$(git -C "$extra_dir" remote get-url target)" "remote di destinazione nella copia locale"
    assert_contains "$(git -C "$(dest app)" ls-remote --heads . 2>/dev/null)" "refs/heads/con-extra" "branch con-extra copiato"

    # report: include la copia locale
    OUT=$(PATH="$T/nogh:$PATH" "$MIRROR" status -C "$W" 2>&1); RC=$?
    assert_contains "$OUT" "libs/extra @con-extra" "report: sottomodulo di altri branch"
    assert_contains "$OUT" "Copia locale" "report: indica la copia locale"

    # unmirror: elimina anche i repo dei sottomoduli di altri branch
    run_unmirror -y
    assert_rc 0 "$RC" "unmirror"
    assert_true "extra eliminato" test ! -e "$(dest extra)"
    assert_true "deep eliminato" test ! -e "$(dest deep)"
    assert_true "copia locale conservata" test -d "$extra_dir"
}

# Remote sorgente con un nome diverso da 'origin' (es. il clone con -o acme):
# se è l'unico remote diverso da quello di destinazione è lui la sorgente;
# con più candidati serve --origin; mai un remote dell'owner di destinazione.
test_source_remote() {
    setup_fixture srcremote
    change_origin
    git -C "$W" remote rename origin acme

    run_sync
    assert_rc 0 "$RC" "sync con unico remote 'acme'"
    assert_contains "$OUT" "Sorgente: remote 'acme' ($S/app.git)" "sorgente dichiarata"
    assert_true "fetch su refs/remotes/acme/*" git -C "$W" show-ref --verify --quiet refs/remotes/acme/feature
    assert_true "nessun refs/remotes/origin" test -z "$(git -C "$W" for-each-ref refs/remotes/origin/)"

    run_mirror --prune
    assert_rc 0 "$RC" "mirror con unico remote 'acme'"
    local r
    for r in app remotegui protobuf; do
        assert_true "$r: destinazione == origin" same_refs "$S/$r.git" "$(dest "$r")"
    done

    run_all -n
    assert_rc 0 "$RC" "target presente: 'acme' resta l'unico candidato"
    OUT=$(PATH="$T/bin:$PATH" "$MIRROR" status -C "$W" 2>&1); RC=$?
    assert_rc 0 "$RC" "report con 'acme'"
    assert_contains "$OUT" "Locale ↔ acme" "report sul remote 'acme'"

    git -C "$W" remote add altro "$S/tools.git"
    run_sync -n
    assert_rc 1 "$RC" "più remote senza origin"
    assert_contains "$OUT" "remote sorgente ambiguo: nessun 'origin' e più remote (acme, altro): scegli con --origin NOME" "messaggio ambiguità"
    run_sync -n --origin acme
    assert_rc 0 "$RC" "--origin risolve l'ambiguità"
    git -C "$W" remote remove altro

    OUT=$(PATH="$T/bin:$PATH" "$MIRROR" mirror -C "$W" --origin x --remote x 2>&1); RC=$?
    assert_rc 1 "$RC" "--origin uguale a --remote"
    assert_contains "$OUT" "--origin e --remote non possono indicare lo stesso remote" "messaggio --origin/--remote"

    # La destinazione con un altro nome non viene mai presa come sorgente
    git -C "$W" remote remove target
    git -C "$W" remote set-url acme "$(dest app)"
    run_mirror -n
    assert_rc 1 "$RC" "sorgente sull'owner di destinazione"
    assert_contains "$OUT" "il remote 'acme' punta all'account di destinazione 'me': non può essere la sorgente" "messaggio sorgente = destinazione"
    git -C "$W" remote set-url acme "$S/app.git"
}

# Lo script copiato nel working tree (./mirror-all nella root) non blocca il
# controllo delle modifiche locali: viene escluso in .git/info/exclude.
test_exclude_own_script() {
    setup_fixture selfexcl
    local ex="$W/.git/info/exclude"
    run_sync -n
    assert_not_contains "$(cat "$ex" 2>/dev/null)" "mirror-all" "script fuori dal repo: exclude invariato"

    cp "$MIRROR" "$W/mirror-all"
    OUT=$(PATH="$T/nogh:$PATH" "$W/mirror-all" sync -C "$W" -n 2>&1); RC=$?
    assert_rc 0 "$RC" "dry-run con lo script nella root"
    assert_contains "$OUT" "[DRY]    append_line $ex /mirror-all" "dry-run: comando stampato"
    assert_not_contains "$(cat "$ex" 2>/dev/null)" "/mirror-all" "dry-run: exclude non scritto"

    OUT=$(PATH="$T/nogh:$PATH" "$W/mirror-all" sync -C "$W" 2>&1); RC=$?
    assert_rc 0 "$RC" "sync con lo script nella root"
    assert_contains "$OUT" "Escludo lo script da git status: /mirror-all" "esclusione annunciata"
    assert_eq 1 "$(grep -cxF '/mirror-all' "$ex")" "riga aggiunta a .git/info/exclude"
    assert_eq "" "$(git -C "$W" status --porcelain --ignore-submodules=all)" "git status pulito"

    OUT=$(PATH="$T/nogh:$PATH" "$W/mirror-all" sync -C "$W" 2>&1); RC=$?
    assert_rc 0 "$RC" "secondo sync"
    assert_not_contains "$OUT" "Escludo lo script" "già escluso: nessuna nuova riga"
    assert_eq 1 "$(grep -cxF '/mirror-all' "$ex")" "riga non duplicata"

    # Versionato: nessuna esclusione
    sed -i '/^\/mirror-all$/d' "$ex"
    git -C "$W" add mirror-all
    git -C "$W" commit -qm "script versionato"
    OUT=$(PATH="$T/nogh:$PATH" "$W/mirror-all" sync -C "$W" -n 2>&1); RC=$?
    assert_not_contains "$OUT" "Escludo lo script" "script versionato: non escluso"
    assert_not_contains "$(cat "$ex")" "/mirror-all" "script versionato: exclude invariato"
}

# Lista dei repository (.mirror-all-repos) nella cartella sopra i repo, che non
# è un repository: path relativi, assoluti o pattern. 'repos sync|mirror|all|
# report' girano sulla lista; 'sync', 'mirror', ... solo dentro un repository.
test_project_repos() {
    setup_fixture project
    local P="$T/proj"
    mkdir -p "$P"
    mv "$W" "$P/app-work"
    W="$P/app-work"
    git clone -q "$S/tools.git" "$P/tools-work"
    git clone -q "$S/protobuf.git" "$T/fuori-protobuf"
    mkdir -p "$P/non-repo"
    pj() { OUT=$(cd "$P" && PATH="$T/${PJ_BIN:-bin}:$PATH" "$MIRROR" "$@" 2>&1); RC=$?; }

    pj repos --help
    assert_rc 0 "$RC" "repos --help"
    assert_contains "$OUT" "repos add 'lib-*'" "help con esempi"
    assert_contains "$OUT" "repos sync" "help con repos sync"
    pj repos
    assert_contains "$OUT" "nessuno · aggiungili con" "lista vuota"
    pj repos sync
    assert_rc 1 "$RC" "repos sync senza lista"
    assert_contains "$OUT" "Nessun repository in $P/.mirror-all-repos" "messaggio lista vuota"

    pj repos add app-work "$T/fuori-protobuf" -n
    assert_contains "$OUT" "[DRY]" "repos add in dry-run"
    assert_true "dry-run: lista non creata" test ! -f "$P/.mirror-all-repos"
    pj repos add app-work/ "$T/fuori-protobuf"
    assert_rc 0 "$RC" "repos add relativo e assoluto"
    pj repos add 'tools-*' app-work
    assert_contains "$OUT" "Il pattern 'tools-*' trova 1 repository." "pattern espanso subito"
    assert_contains "$OUT" "Aggiunto: tools-work" "il pattern aggiunge i singoli repo"
    assert_contains "$OUT" "Già presente: app-work" "duplicato ignorato"
    assert_eq "app-work|$T/fuori-protobuf|tools-work" "$(grep -v '^#' "$P/.mirror-all-repos" | paste -sd'|' -)" "lista salvata (niente pattern)"
    pj repos add '*'
    assert_contains "$OUT" "Già presente: tools-work" "pattern: i già presenti sono saltati"
    assert_not_contains "$OUT" "non-repo" "pattern: le cartelle non git sono ignorate"
    assert_eq 3 "$(grep -vc '^#' "$P/.mirror-all-repos")" "nessun doppione"
    pj repos add non-repo
    assert_rc 1 "$RC" "add di una cartella non git"
    assert_contains "$OUT" "non è un repository git: non-repo" "messaggio non git"
    pj repos add app-work/remoteguilibrary
    assert_rc 1 "$RC" "add di un sottomodulo"
    assert_contains "$OUT" "è un sottomodulo di $W" "messaggio sottomodulo"
    printf 'tools-*\n' >> "$P/.mirror-all-repos"   # lista di una versione precedente
    pj repos
    assert_contains "$OUT" "PATTERN tools-* → 1 repository (dinamico, vecchio formato" "pattern vecchio formato segnalato"
    pj repos remove 'tools-*'

    # Senza 'repos' la lista non conta: fuori da un repository è un errore
    PJ_BIN=nogh pj sync
    assert_rc 1 "$RC" "sync nella cartella della lista (non è un repository)"
    assert_contains "$OUT" "non è dentro un working tree git (per i repository di una lista: mirror-all repos sync)" "sync suggerisce repos sync"
    assert_not_contains "$OUT" "▶ Progetto" "sync non usa la lista"

    PJ_BIN=nogh pj repos sync
    assert_rc 0 "$RC" "repos sync"
    assert_contains "$OUT" "▶ Progetto $P · sync · 3 repository" "intestazione progetto"
    assert_contains "$OUT" "3 repository: 3 OK, 0 FAIL" "riepilogo progetto"
    pj repos mirror --prune
    assert_rc 0 "$RC" "repos mirror"
    local r
    for r in app remotegui tools protobuf; do
        assert_true "$r: destinazione == origin" same_refs "$S/$r.git" "$(dest "$r")"
    done
    pj repos -n mirror --visibility private
    assert_rc 0 "$RC" "repos mirror con opzioni prima e dopo"
    assert_contains "$OUT" "▶ Progetto $P · mirror · dry-run · 3 repository" "repos mirror in dry-run"
    pj repos status
    assert_rc 0 "$RC" "repos report"
    assert_contains "$OUT" "3 repository: 3 OK, 0 DIFF, 0 FAIL" "repos report: tutto allineato"
    pj repos compare target origin
    assert_rc 0 "$RC" "repos compare"
    assert_contains "$OUT" "▶ Progetto $P · compare · 3 repository" "repos compare gira sulla lista"
    assert_contains "$OUT" "3 repository: 3 OK, 0 DIFF, 0 FAIL" "repos compare: riepilogo con DIFF"
    git -C "$S/w/app" commit -q --allow-empty -m "nuovo su origin"
    git -C "$S/w/app" push -q origin main
    pj repos status
    assert_rc 0 "$RC" "repos report con differenze"
    assert_contains "$OUT" "3 repository: 2 OK, 1 DIFF, 0 FAIL" "riepilogo progetto con DIFF"
    assert_contains "$OUT" "status root DIFF · sottomoduli" "nota con l'esito del repository"
    OUT=$(PATH="$T/nogh:$PATH" "$MIRROR" repos sync -C "$P" -n 2>&1); RC=$?
    assert_rc 0 "$RC" "repos sync -C"
    pj repos unmirror
    assert_rc 1 "$RC" "repos unmirror rifiutato"
    assert_contains "$OUT" "unmirror non gira sulla lista" "messaggio repos unmirror"
    pj repos boh
    assert_rc 2 "$RC" "repos: azione sconosciuta"
    pj --all-repos sync
    assert_rc 2 "$RC" "--all-repos non esiste più"

    # Un repo sparito: FAIL, gli altri proseguono
    mv "$T/fuori-protobuf" "$T/spostato"
    PJ_BIN=nogh pj repos sync
    assert_rc 1 "$RC" "repo mancante: exit code 1"
    assert_contains "$OUT" "3 repository: 2 OK, 1 FAIL" "gli altri proseguono"
    mv "$T/spostato" "$T/fuori-protobuf"

    # Dentro un repository: 'sync' lavora solo su quello, anche se c'è una
    # lista; 'repos add' e 'repos sync' sono rifiutati.
    cp "$P/.mirror-all-repos" "$W/.mirror-all-repos"
    printf '/.mirror-all-repos
' >> "$W/.git/info/exclude"
    OUT=$(cd "$W" && PATH="$T/nogh:$PATH" "$MIRROR" sync -n 2>&1); RC=$?
    assert_rc 0 "$RC" "sync dentro un repository con una lista"
    assert_not_contains "$OUT" "▶ Progetto" "dentro un repository: uno solo"
    OUT=$(cd "$W" && PATH="$T/nogh:$PATH" "$MIRROR" repos sync -n 2>&1); RC=$?
    assert_rc 1 "$RC" "repos sync dentro un repository"
    assert_contains "$OUT" "è dentro il repository git $W" "messaggio repos sync dentro un repo"
    OUT=$(cd "$W" && PATH="$T/nogh:$PATH" "$MIRROR" repos add ../tools-work 2>&1); RC=$?
    assert_rc 1 "$RC" "repos add dentro un repository"
    rm "$W/.mirror-all-repos"

    pj repos remove "$T/fuori-protobuf" tools-work app-work
    assert_rc 0 "$RC" "repos remove"
    assert_eq "" "$(grep -v '^#' "$P/.mirror-all-repos")" "lista vuota dopo remove"
    pj repos clear
    assert_true "repos clear elimina il file" test ! -f "$P/.mirror-all-repos"
    unset -f pj
}

# config: owner e account gh dei due lati (git config --global), indipendenti;
# gli account sono attivati con 'gh auth switch' per la fase giusta e
# ripristinati all'uscita.
test_config() {
    setup_fixture config
    export STUB_ACCOUNTS="me alice"
    echo me > "$GHSTUB/active"
    su_run() { OUT=$(PATH="$T/bin:$PATH" "$MIRROR" "$@" 2>&1); RC=$?; }

    su_run config --help
    assert_rc 0 "$RC" "config --help"
    assert_contains "$OUT" "config target acme-backup backup-user" "help con esempi"
    su_run config
    assert_contains "$OUT" "owner: (non dichiarato)" "nessun owner impostato"
    assert_contains "$OUT" "account gh: (account attivo)" "nessun account impostato"
    assert_contains "$OUT" "Attivo ora: me" "account attivo mostrato"

    # Senza account impostati: nessun switch
    run_sync
    assert_rc 0 "$RC" "sync senza config"
    assert_not_contains "$OUT" "Account gh" "nessun cambio di account"

    # Solo l'account, senza owner (owner e account sono indipendenti)
    su_run config origin --user alice
    assert_rc 0 "$RC" "config origin --user"
    assert_eq "alice" "$(git config --global --get mirror-all.user.origin)" "account origin salvato"
    assert_eq "" "$(git config --global --get mirror-all.owner.origin)" "--user non imposta l'owner"
    su_run config target --user me -n
    assert_contains "$OUT" "[DRY]" "config in dry-run"
    assert_eq "" "$(git config --global --get mirror-all.user.target)" "dry-run: config invariata"
    su_run config target --user me
    assert_eq "me" "$(git config --global --get mirror-all.user.target)" "account target salvato"
    su_run config boh x
    assert_rc 2 "$RC" "lato sconosciuto"
    su_run config origin x --user y z
    assert_rc 1 "$RC" "troppi argomenti"
    su_run status --user x
    assert_rc 1 "$RC" "--user solo per config"

    OUT=$(PATH="$T/bin:$PATH" "$MIRROR" sync -C "$W" 2>&1); RC=$?
    assert_rc 0 "$RC" "sync con config"
    assert_contains "$OUT" "Account gh per origin: alice" "sync attiva l'account di origin"
    assert_contains "$OUT" "Account gh ripristinato: me" "account ripristinato"
    assert_eq "me" "$(cat "$GHSTUB/active")" "account attivo come prima"

    run_all
    assert_rc 0 "$RC" "all con config"
    assert_contains "$OUT" "Account gh per origin: alice" "all: origin"
    assert_contains "$OUT" "Account gh per target: me" "all: target"
    assert_true "mirror sull'account di destinazione" same_refs "$S/app.git" "$(dest app)"
    assert_eq "me" "$(cat "$GHSTUB/active")" "all: account ripristinato"

    echo alice > "$GHSTUB/active"
    OUT=$(PATH="$T/bin:$PATH" "$MIRROR" status -C "$W" 2>&1); RC=$?
    assert_rc 0 "$RC" "status con config"
    assert_contains "$OUT" "Account gh per target: me" "status: parte target"
    assert_contains "$OUT" "Account gh ripristinato: alice" "status: ripristino"
    assert_eq "alice" "$(cat "$GHSTUB/active")" "status: account di partenza"
    echo me > "$GHSTUB/active"

    su_run config origin --user bob
    assert_contains "$OUT" "non risulta loggato in gh" "avviso account non loggato"
    OUT=$(PATH="$T/bin:$PATH" "$MIRROR" sync -C "$W" 2>&1); RC=$?
    assert_rc 1 "$RC" "sync con account non loggato"
    assert_contains "$OUT" "Account gh 'bob' (origin) non loggato" "messaggio account non loggato"
    assert_eq "me" "$(cat "$GHSTUB/active")" "nessun cambio se l'account manca"

    # Owner e account insieme; --unset di uno solo o di entrambi
    su_run config origin src alice
    assert_eq "src|alice" "$(git config --global --get mirror-all.owner.origin)|$(git config --global --get mirror-all.user.origin)" "owner + account"
    su_run config target src
    assert_rc 1 "$RC" "stesso owner sui due lati"
    su_run config target me
    su_run config
    assert_contains "$OUT" "origin  owner: src" "config mostra l'owner"
    assert_contains "$OUT" "account gh: alice" "config mostra l'account"
    su_run config origin --unset user
    assert_eq "src|" "$(git config --global --get mirror-all.owner.origin)|$(git config --global --get mirror-all.user.origin)" "--unset user: l'owner resta"
    su_run config origin --unset
    assert_eq "|" "$(git config --global --get mirror-all.owner.origin)|$(git config --global --get mirror-all.user.origin)" "--unset: entrambi rimossi"
    su_run config target --unset owner
    assert_eq "|me" "$(git config --global --get mirror-all.owner.target)|$(git config --global --get mirror-all.user.target)" "--unset owner: l'account resta"
    su_run config target --unset

    # Chiavi di una versione precedente: avviso con il comando per migrare
    git config --global mirror-all.owner.personal me
    su_run config
    assert_contains "$OUT" "Config di una versione precedente ignorata" "avviso chiavi vecchie"
    assert_contains "$OUT" "config target me && git config --global --unset mirror-all.owner.personal" "comando di migrazione"
    git config --global --unset mirror-all.owner.personal
    unset STUB_ACCOUNTS
    unset -f su_run
}

# Invocazione tramite il symlink 'mall': help e versione mostrano il nome del
# symlink.
test_mall_alias() {
    setup_fixture alias
    mkdir -p "$T/links"
    ln -s "$MIRROR" "$T/links/mall"
    OUT=$("$T/links/mall" --version 2>&1); RC=$?
    assert_rc 0 "$RC" "mall --version"
    assert_eq "mall dev" "$OUT" "versione con il nome del symlink"
    OUT=$("$T/links/mall" --help 2>&1)
    assert_contains "$OUT" "Usage: mall <command>" "help con il nome del symlink"
    OUT=$(PATH="$T/nogh:$PATH" "$T/links/mall" sync -C "$W" 2>&1); RC=$?
    assert_rc 0 "$RC" "sync tramite mall"
}

# Ref remoti corrotti (fetch interrotto): report li segnala senza i warning di
# git, sync li elimina e il fetch riparte.
test_broken_remote_refs() {
    setup_fixture brokenref
    run_sync
    : > "$W/.git/refs/remotes/origin/rotto"
    OUT=$(PATH="$T/bin:$PATH" "$MIRROR" status -C "$W" 2>&1); RC=$?
    assert_rc 0 "$RC" "report con ref corrotto"
    assert_contains "$OUT" "1 ref locali corrotti (fetch interrotto?): refs/remotes/origin/rotto" "report segnala il ref"
    assert_not_contains "$OUT" "ignoring broken ref" "nessun warning di git"
    assert_contains "$OUT" "ref corrotti 1" "nota nel riepilogo"
    run_sync -n
    assert_contains "$OUT" "[DRY]    rm -f $W/.git/refs/remotes/origin/rotto" "dry-run: rimozione stampata"
    assert_true "dry-run: ref ancora presente" test -f "$W/.git/refs/remotes/origin/rotto"
    run_sync
    assert_rc 0 "$RC" "sync con ref corrotto"
    assert_contains "$OUT" "Ref locale corrotto: refs/remotes/origin/rotto" "sync lo segnala"
    assert_true "ref corrotto eliminato" test ! -e "$W/.git/refs/remotes/origin/rotto"
}

# Storia riscritta su origin (force push) e tag spostati: report e anteprima
# del mirror li elencano come "riscrive", separati dagli aggiornamenti normali.
test_rewrite_detection() {
    setup_fixture rewrite
    run_sync
    run_mirror --prune
    assert_rc 0 "$RC" "primo mirror"
    (
        set -e
        cd "$S/w/app"
        git fetch -q origin
        git checkout -q -B feature origin/feature
        git commit -q --amend --allow-empty -m "feature riscritto"
        git push -q -f origin feature
        git checkout -q -B main origin/main
        git commit -q --allow-empty -m "main avanza"
        git push -q origin main
        git tag -f v1 HEAD >/dev/null
        git push -q -f origin v1
    )
    run_sync
    assert_rc 0 "$RC" "sync dopo il force push"
    OUT=$(PATH="$T/bin:$PATH" "$MIRROR" status -C "$W" --no-submodules 2>&1); RC=$?
    assert_rc 0 "$RC" "report dopo il force push"
    assert_contains "$OUT" "da aggiornare 1 · da riscrivere 2" "report: conteggi separati"
    assert_contains "$OUT" "~ aggiorna  branch main" "report: fast-forward"
    assert_contains "$OUT" "⚠ riscrive  branch feature · storia riscritta su origin (force push)" "report: branch riscritto"
    assert_contains "$OUT" "⚠ riscrive  tag v1 · tag spostato su origin" "report: tag spostato"
    assert_contains "$OUT" "riscrive 2" "report: nota nel riepilogo"
    run_mirror --prune -n --no-submodules
    assert_contains "$OUT" "da aggiornare 1, da riscrivere 2" "anteprima mirror: conteggi"
    assert_contains "$OUT" "⚠ riscrive  branch feature" "anteprima mirror: branch riscritto"
    assert_contains "$OUT" "⚠ riscrive  tag v1 · tag spostato su origin" "anteprima mirror: tag spostato"
    run_mirror --prune --no-submodules
    assert_rc 0 "$RC" "mirror dopo il force push"
    assert_true "destinazione == origin dopo la riscrittura" same_refs "$S/app.git" "$(dest app)"
}

# Sottomodulo del branch corrente non ancora inizializzato: in dry-run e nel
# report non va confuso con un sottomodulo "solo su altri branch".
test_uninitialized_not_branch_only() {
    setup_fixture uninit
    git -C "$W" submodule deinit -q -f remoteguilibrary
    run_sync -n
    assert_rc 0 "$RC" "sync -n con sottomodulo non inizializzato"
    assert_contains "$OUT" "non inizializzato (verrebbe inizializzato)" "dry-run: verrebbe inizializzato"
    assert_not_contains "$OUT" "Sottomoduli presenti solo su altri branch" "dry-run: nessuna copia locale in più"
    OUT=$(PATH="$T/bin:$PATH" "$MIRROR" status -C "$W" 2>&1); RC=$?
    assert_not_contains "$OUT" "copia locale non ancora creata" "report: nessuna copia locale in più"
    run_sync
    assert_rc 0 "$RC" "sync reale"
    assert_not_contains "$OUT" "Sottomoduli presenti solo su altri branch" "sync: nessuna copia locale in più"
    assert_true "sottomodulo inizializzato" test -e "$W/remoteguilibrary/.git"
}

# Il fetch della root non scende nei sottomoduli: un ref corrotto in un
# sottomodulo non fa fallire la root, e lo script lo ripulisce al suo turno.
# Oggetti vuoti (corruzione reale): FAIL con l'indicazione per riclonare.
test_fetch_no_recurse_and_corruption() {
    setup_fixture norecurse
    run_sync
    change_origin
    : > "$W/.git/modules/remoteguilibrary/refs/remotes/origin/rotto"
    run_sync
    assert_rc 0 "$RC" "ref corrotto in un sottomodulo: la root non fallisce"
    assert_contains "$OUT" "Ref locale corrotto: refs/remotes/origin/rotto" "ripulito al turno del sottomodulo"
    assert_not_contains "$OUT" "Errors during submodule fetch" "nessun fetch ricorsivo"

    # Oggetto vuoto nel sottomodulo, senza lavoro solo locale: riclonato da origin
    empty_obj() {   # empty_obj MESSAGGIO — nuovo commit su origin, vuoto nel sottomodulo
        git -C "$S/w/remotegui" commit -q --allow-empty -m "$1"
        git -C "$S/w/remotegui" push -q origin HEAD:trunk
        local sha objdir
        sha=$(git -C "$S/remotegui.git" rev-parse trunk)
        objdir="$W/.git/modules/remoteguilibrary/objects/${sha:0:2}"
        mkdir -p "$objdir"
        : > "$objdir/${sha:2}"
    }
    empty_obj "remotegui 3"
    run_sync -n
    assert_rc 0 "$RC" "dry-run con oggetto vuoto"
    assert_contains "$OUT" "Sottomodulo corrotto: 1 file di oggetti git vuoti" "dry-run: corruzione segnalata"
    assert_contains "$OUT" "[DRY]    mv $W/.git/modules/remoteguilibrary" "dry-run: spostamento stampato"
    assert_true "dry-run: .git del sottomodulo ancora lì" test -d "$W/.git/modules/remoteguilibrary"
    run_sync
    assert_rc 0 "$RC" "oggetto vuoto: sottomodulo riclonato"
    assert_contains "$OUT" "Riclono da origin (nessun lavoro solo locale)" "riclone annunciato"
    assert_true "backup del vecchio .git" compgen -G "$W/.git/mirror-all-backup/modules-remoteguilibrary-*" >/dev/null
    assert_eq "" "$(find "$W/.git/modules/remoteguilibrary/objects" -type f -empty)" "nessun oggetto vuoto dopo il riclone"
    assert_true "sottomodulo valido" git -C "$W/remoteguilibrary" fsck --connectivity-only --no-progress

    # Con un commit solo locale: non riclonato, FAIL con il comando per riparare
    git -C "$W/remoteguilibrary" checkout -q -b mio-lavoro
    git -C "$W/remoteguilibrary" commit -q --allow-empty -m "lavoro locale"
    empty_obj "remotegui 4"
    run_sync
    assert_rc 1 "$RC" "commit solo locali: non riclonato"
    assert_contains "$OUT" "non riclonato: il branch 'mio-lavoro' ha 1 commit solo locali" "motivo"
    assert_contains "$OUT" "submodule deinit -f -- remoteguilibrary" "indicazione per riparare a mano"
    assert_contains "$OUT" "root OK" "la root resta OK"
    unset -f empty_obj
}

# compare DA A (cosa ha DA in più di A) e push DA A BRANCH...: lavoro nei due
# sensi tra origin e personal, sottomoduli compresi (prima loro, poi la root).
test_compare_and_push() {
    setup_fixture cmppush
    git -C "$S/w/app" checkout -q -b div
    git -C "$S/w/app" push -q origin div
    git -C "$S/w/app" checkout -q main
    run_sync
    run_mirror --prune
    assert_rc 0 "$RC" "mirror iniziale"
    # Lavoro su personal: feature avanti, fix/x nuovo (anche nel sottomodulo), div divergente
    git clone -q "$(dest app)" "$T/p-app"
    (
        set -e
        cd "$T/p-app"
        git checkout -q -B feature origin/feature
        git commit -q --allow-empty -m "feature su personal"
        git checkout -q -b fix/x
        git commit -q --allow-empty -m "fix su personal"
        git checkout -q -B div origin/div
        git commit -q --allow-empty -m "div su personal"
        git push -q origin feature fix/x div
    )
    git clone -q "$(dest remotegui)" "$T/p-rg"
    git -C "$T/p-rg" checkout -q -b fix/x
    git -C "$T/p-rg" commit -q --allow-empty -m "fix nel sottomodulo"
    git -C "$T/p-rg" push -q origin fix/x
    # Lavoro su origin: main avanti, div divergente
    (
        set -e
        cd "$S/w/app"
        git commit -q --allow-empty -m "main su origin"
        git push -q origin main
        git checkout -q -B div origin/div
        git commit -q --allow-empty -m "div su origin"
        git push -q origin div
        git checkout -q main
    )
    run_sync
    cmp_run() { OUT=$(PATH="$T/bin:$PATH" "$MIRROR" "$@" -C "$W" 2>&1); RC=$?; }

    cmp_run compare
    assert_rc 0 "$RC" "compare nei due sensi"
    assert_contains "$OUT" "fix/x · esiste solo su target" "target → origin: branch nuovo"
    assert_contains "$OUT" "feature · target ha 1 commit in più" "target → origin: avanti"
    assert_contains "$OUT" "main · origin ha 1 commit in più" "origin → target: avanti"
    assert_contains "$OUT" "div · origin +1, target +1 · merge a mano" "divergente"
    assert_contains "$OUT" "push target origin feature fix/x" "comando suggerito target → origin"
    assert_contains "$OUT" "push origin target main" "comando suggerito origin → target"
    cmp_run compare target origin
    assert_contains "$OUT" "Confronto: cosa ha target in più di origin" "compare target origin"
    assert_not_contains "$OUT" "main · origin ha 1 commit in più" "solo la direzione richiesta"
    assert_contains "$OUT" "div · origin +1, target +1" "i divergenti sempre"
    cmp_run compare origin target
    assert_contains "$OUT" "main · origin ha 1 commit in più" "compare origin target"
    assert_not_contains "$OUT" "fix/x · esiste solo su target" "invertito: niente target → origin"
    cmp_run compare origin
    assert_rc 1 "$RC" "compare con un solo lato"

    cmp_run push target origin fix/x feature -n
    assert_contains "$OUT" "[DRY]    git -C $W push origin refs/remotes/target/fix/x:refs/heads/fix/x" "dry-run: push stampato"
    assert_eq "" "$(git -C "$S/app.git" for-each-ref refs/heads/fix/x)" "dry-run: origin invariato"

    cmp_run push target origin fix/x feature div
    assert_rc 1 "$RC" "push con un branch divergente: FAIL"
    assert_contains "$OUT" "div: divergenti (target +1, origin +1): serve un merge" "divergente non portato"
    assert_eq "$(git -C "$(dest app)" rev-parse fix/x)" "$(git -C "$S/app.git" rev-parse fix/x)" "fix/x creato su origin"
    assert_eq "$(git -C "$(dest app)" rev-parse feature)" "$(git -C "$S/app.git" rev-parse feature)" "feature aggiornato su origin"
    assert_eq "$(git -C "$(dest remotegui)" rev-parse fix/x)" "$(git -C "$S/remotegui.git" rev-parse fix/x)" "fix/x portato anche nel sottomodulo"
    local l_sub l_root
    l_sub=$(grep -n "remoteguilibrary)" <<<"$OUT" | head -1 | cut -d: -f1)
    l_root=$(grep -n "(root)" <<<"$OUT" | head -1 | cut -d: -f1)
    assert_true "prima il sottomodulo, poi la root" test "$l_sub" -lt "$l_root"

    cmp_run push origin target main
    assert_rc 0 "$RC" "push origin target"
    assert_eq "$(git -C "$S/app.git" rev-parse main)" "$(git -C "$(dest app)" rev-parse main)" "main portato su target"

    cmp_run compare target origin
    assert_contains "$OUT" "target → origin 0 · divergenti 1" "dopo il push resta solo il divergente"
    cmp_run push target origin
    assert_rc 1 "$RC" "push senza branch"
    cmp_run push target target fix/x
    assert_rc 1 "$RC" "push con lo stesso lato"
    cmp_run push origin target --all -n --no-submodules
    assert_not_contains "$OUT" "Errore inatteso" "push --all con elenco vuoto: nessun errore"
    run_mirror -n --prune --keep-actions
    assert_contains "$OUT" "Opzioni:           --prune --keep-actions" "intestazione: opzioni sulla stessa riga"

    # Sottomodulo divergente: la root salta lo stesso branch (non punterebbe a
    # commit del sottomodulo assenti su origin)
    git -C "$S/w/remotegui" push -q origin HEAD:refs/heads/sub-div
    git -C "$S/w/app" push -q origin HEAD:refs/heads/sub-div
    run_sync
    run_mirror
    (
        set -e
        cd "$T/p-rg"; git fetch -q origin
        git checkout -q -B sub-div origin/sub-div
        git commit -q --allow-empty -m "sub-div personal"; git push -q origin sub-div
        cd "$T/p-app"; git fetch -q origin
        git checkout -q -B sub-div origin/sub-div
        git commit -q --allow-empty -m "sub-div root personal"; git push -q origin sub-div
        cd "$S/w/remotegui"; git fetch -q origin
        git checkout -q -B sub-div origin/sub-div
        git commit -q --allow-empty -m "sub-div origin"; git push -q origin sub-div
    )
    run_sync
    local before
    before=$(git -C "$S/app.git" rev-parse sub-div)
    cmp_run push target origin sub-div
    assert_rc 1 "$RC" "sottomodulo divergente: FAIL"
    assert_contains "$OUT" "sub-div: divergenti" "il sottomodulo è divergente"
    assert_contains "$OUT" "sub-div: non lo porto, il sottomodulo remoteguilibrary non è stato portato" "la root salta il branch"
    assert_eq "$before" "$(git -C "$S/app.git" rev-parse sub-div)" "root invariata su origin"
    unset -f cmp_run
}

# Owner dei due lati (repos config / config) e remote coerenti: un clone
# fatto dal target ha origin → target; 'remotes' lo segnala, sync si rifiuta,
# 'remotes fix' lo sistema (origin → owner di origin, target → owner del
# target) e da lì tutto funziona. "src" è l'owner di origin nel test.
test_owners_and_fix_remotes() {
    setup_fixture owners
    run_sync
    run_mirror
    assert_rc 0 "$RC" "mirror iniziale"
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
    assert_eq $'#@origin src\n#@target me' "$(grep '^#@' "$P/.mirror-all-repos")" "owner salvati nella lista"
    pj repos config
    assert_contains "$OUT" "origin  owner: src" "repos config mostra gli owner"
    pj repos config origin me
    assert_rc 1 "$RC" "stesso owner sui due lati"
    pj repos config target --user alice
    assert_eq "#@target me alice" "$(grep '^#@target' "$P/.mirror-all-repos")" "repos config --user: solo l'account"
    pj repos config target --unset user
    assert_eq "#@target me" "$(grep '^#@target' "$P/.mirror-all-repos")" "repos config --unset user"
    pj repos config origin --unset
    pj repos config origin --user alice
    assert_eq "#@origin - alice" "$(grep '^#@origin' "$P/.mirror-all-repos")" "solo l'account, senza owner"
    pj repos config origin src
    assert_eq "#@origin src alice" "$(grep '^#@origin' "$P/.mirror-all-repos")" "owner aggiunto, account conservato"
    pj repos config origin --unset user
    printf '#@personal me\n' >> "$P/.mirror-all-repos"
    pj repos
    assert_contains "$OUT" "'#@personal' di una versione precedente ignorata" "direttiva vecchia segnalata"
    sed -i '/^#@personal/d' "$P/.mirror-all-repos"

    pj repos remotes
    assert_rc 0 "$RC" "repos remotes"
    assert_contains "$OUT" "origin punta a me (target)" "clone dal target segnalato"
    assert_contains "$OUT" "2 repository: 1 OK, 1 DIFF, 0 FAIL" "un repo coerente, uno no"
    pj repos remotes check
    assert_contains "$OUT" "2 repository: 1 OK, 1 DIFF, 0 FAIL" "remotes check = remotes"
    pj repos remotes boh
    assert_rc 2 "$RC" "azione di remotes sconosciuta"

    PJ_BIN=nogh pj repos sync
    assert_rc 1 "$RC" "sync rifiutato sul clone dal target"
    assert_contains "$OUT" "nessun remote verso src: 'origin' punta a me (target)" "messaggio con remotes fix"
    assert_contains "$OUT" "remotes fix" "suggerisce remotes fix"

    pj repos remotes fix -n
    assert_contains "$OUT" "[DRY]    git -C $P/pclone remote rename origin target" "dry-run: rinomina"
    assert_contains "$OUT" "[DRY]    git -C $P/pclone remote add origin $S/app.git" "dry-run: aggiunge origin"
    assert_eq "$(dest app)" "$(git -C "$P/pclone" remote get-url origin)" "dry-run: remote invariati"

    pj repos remotes fix
    assert_rc 0 "$RC" "repos remotes fix"
    assert_eq "$S/app.git" "$(git -C "$P/pclone" remote get-url origin)" "origin → owner di origin"
    assert_eq "$(dest app)" "$(git -C "$P/pclone" remote get-url target)" "target → owner del target"
    assert_eq "refs/remotes/origin/main" "$(git -C "$P/pclone" for-each-ref --format='%(upstream)' refs/heads/main)" "upstream di main su origin"
    assert_eq "$S/remotegui.git" "$(git -C "$P/pclone/remoteguilibrary" remote get-url origin)" "sistemato anche il sottomodulo"
    pj repos remotes
    assert_contains "$OUT" "2 repository: 2 OK, 0 DIFF, 0 FAIL" "dopo remotes fix tutto coerente"
    PJ_BIN=nogh pj repos sync
    assert_rc 0 "$RC" "sync su tutta la lista dopo remotes fix"

    # origin e target puntano entrambi al target (es. dopo un 'git submodule
    # sync' che ha risolto gli URL relativi rispetto al target): remotes fix lo
    # ripunta solo con --force-origin, dopo aver verificato che il repo esista.
    local sub="$P/pclone/remoteguilibrary"
    git -C "$sub" remote set-url origin "$(dest remotegui)"
    pj remotes -C pclone --origin-owner src --owner me
    assert_contains "$OUT" "origin punta a me (target), come target" "remotes: origin sul target"
    assert_contains "$OUT" "remotes fix --force-origin" "suggerisce --force-origin"
    pj remotes fix -C pclone --origin-owner src --owner me
    assert_rc 1 "$RC" "senza --force-origin: FAIL"
    assert_eq "$(dest remotegui)" "$(git -C "$sub" remote get-url origin)" "senza --force-origin: origin invariato"
    pj remotes --force-origin -C pclone --origin-owner src --owner me
    assert_rc 1 "$RC" "--force-origin solo con remotes fix"
    pj remotes fix --force-origin -C pclone --origin-owner src --owner me -n
    assert_contains "$OUT" "[DRY]    git -C $sub remote set-url origin $S/remotegui.git" "dry-run: set-url"
    pj remotes fix --force-origin -C pclone --origin-owner src --owner me
    assert_rc 0 "$RC" "remotes fix --force-origin"
    assert_eq "$S/remotegui.git" "$(git -C "$sub" remote get-url origin)" "origin ripuntato all'owner di origin"
    assert_eq "$(dest remotegui)" "$(git -C "$sub" remote get-url target)" "target invariato"
    # Repo assente sull'owner di origin: nessuna modifica
    git -C "$sub" remote set-url origin "$T/gh/me/nonesiste.git"
    git -C "$sub" remote set-url target "$T/gh/me/nonesiste.git"
    pj remotes fix --force-origin -C pclone --origin-owner src --owner me
    assert_rc 1 "$RC" "origin di destinazione non raggiungibile"
    assert_contains "$OUT" "$T/src/nonesiste.git non raggiungibile" "messaggio repo non trovato"
    assert_eq "$T/gh/me/nonesiste.git" "$(git -C "$sub" remote get-url origin)" "origin non toccato"
    git -C "$sub" remote set-url origin "$S/remotegui.git"
    git -C "$sub" remote set-url target "$(dest remotegui)"

    # Singolo repo: owner globali (config), senza lista
    git clone -q "$(dest app)" "$T/single"
    one() { OUT=$(PATH="$T/bin:$PATH" "$MIRROR" "$@" 2>&1); RC=$?; }
    one config origin src
    one config target me alice
    assert_eq "src" "$(git config --global --get mirror-all.owner.origin)" "owner origin globale"
    assert_eq "alice" "$(git config --global --get mirror-all.user.target)" "config con account gh"
    git config --global --unset mirror-all.user.target
    one remotes -C "$T/single"
    assert_contains "$OUT" "origin punta a me (target)" "remotes sul singolo repo"
    one remotes fix -C "$T/single"
    assert_rc 0 "$RC" "remotes fix sul singolo repo"
    assert_eq "$S/app.git" "$(git -C "$T/single" remote get-url origin)" "singolo repo sistemato"
    OUT=$(PATH="$T/nogh:$PATH" "$MIRROR" sync -C "$T/single" 2>&1); RC=$?
    assert_rc 0 "$RC" "sync sul singolo repo dopo remotes fix"
    # Clone nuovo da origin: remotes fix aggiunge target (root e sottomoduli)
    # dove il repo esiste sul target, così compare funziona prima di qualsiasi
    # mirror; se sul target non c'è, lo lascia a mirror.
    git clone -q --recurse-submodules "$S/app.git" "$T/fresh" 2>/dev/null
    one remotes -C "$T/fresh"
    assert_contains "$OUT" "nessun target verso me" "remotes: target mancante"
    one remotes fix -C "$T/fresh" -n
    assert_contains "$OUT" "[DRY]    git -C $T/fresh remote add target $(dest app)" "dry-run: aggiunge target"
    one remotes fix -C "$T/fresh"
    assert_rc 0 "$RC" "remotes fix su un clone nuovo da origin"
    assert_eq "$(dest app)" "$(git -C "$T/fresh" remote get-url target)" "target nella root"
    assert_eq "$(dest remotegui)" "$(git -C "$T/fresh/remoteguilibrary" remote get-url target)" "target nel sottomodulo"
    one compare -C "$T/fresh"
    assert_rc 0 "$RC" "compare subito dopo, senza mirror"
    git clone -q "$S/tools.git" "$T/fresh-tools" 2>/dev/null
    one remotes fix -C "$T/fresh-tools"
    assert_rc 0 "$RC" "repo non ancora sul target: nessun errore"
    assert_contains "$OUT" "il remote target lo aggiungerà mirror" "lasciato a mirror"
    git config --global --unset mirror-all.owner.origin
    git config --global --unset mirror-all.owner.target
    unset MIRROR_ORIGIN_URL_TEMPLATE
    unset -f pj one
}

# Branch corrente che segue il target: 'git submodule sync' e 'submodule
# init' risolverebbero gli URL relativi (../remotegui.git) rispetto al target,
# ripuntando origin dei sottomoduli al target. sync li risolve sempre rispetto
# al remote sorgente del padre.
test_submodule_sync_tracks_target() {
    setup_fixture subsync
    run_sync
    run_mirror
    assert_rc 0 "$RC" "mirror iniziale"
    git -C "$W" fetch -q target
    git -C "$W" branch -q --set-upstream-to=target/main main
    local sub="$W/remoteguilibrary"

    run_sync
    assert_rc 0 "$RC" "sync con il branch corrente che segue il target"
    assert_contains "$OUT" "Il branch corrente 'main' segue 'target'" "avviso"
    assert_eq "$S/remotegui.git" "$(git -C "$sub" remote get-url origin)" "origin del sottomodulo invariato"
    assert_eq "$S/remotegui.git" "$(git -C "$W" config --get submodule.remoteguilibrary.url)" "URL in .git/config dalla sorgente"
    assert_eq "$S/protobuf.git" "$(git -C "$sub/third_party/protobuf" remote get-url origin)" "annidato invariato"
    assert_eq "$(dest remotegui)" "$(git -C "$sub" remote get-url target)" "target del sottomodulo invariato"

    # Sottomodulo da inizializzare: clonato da origin, non dal target
    git -C "$W" submodule deinit -q -f remoteguilibrary
    rm -rf "$W/.git/modules/remoteguilibrary"
    git -C "$W" config --unset submodule.remoteguilibrary.url || true
    run_sync
    assert_rc 0 "$RC" "sync con sottomodulo da inizializzare"
    assert_eq "$S/remotegui.git" "$(git -C "$sub" remote get-url origin)" "nuovo clone da origin"

    # Sottomodulo con origin già ripuntato al target (danno di una versione
    # precedente): sync lo riporta all'URL di origin.
    git -C "$sub" remote set-url origin "$(dest remotegui)"
    git -C "$W" config submodule.remoteguilibrary.url "$(dest remotegui)"
    run_sync
    assert_rc 0 "$RC" "sync ripara origin del sottomodulo"
    assert_contains "$OUT" "Remote 'origin' del sottomodulo: $(dest remotegui) → $S/remotegui.git" "riparazione annunciata"
    assert_eq "$S/remotegui.git" "$(git -C "$sub" remote get-url origin)" "origin riparato"

    # Il comportamento di git che la correzione evita, sullo stesso stato
    git -C "$W" submodule sync -q
    assert_eq "$(dest remotegui)" "$(git -C "$sub" remote get-url origin)" "git submodule sync ripunta al target"
}

# Repository vuoto su origin: sync ok, mirror crea il repo vuoto su personal
# (prima del sync chiede di farlo), compare e push non danno errori.
test_empty_repository() {
    setup_fixture emptyrepo
    git init -q --bare "$S/vuoto.git"
    git clone -q "$S/vuoto.git" "$T/vuoto" 2>/dev/null
    er() { OUT=$(PATH="$T/bin:$PATH" "$MIRROR" "$@" -C "$T/vuoto" 2>&1); RC=$?; }
    er mirror
    assert_contains "$OUT" "nessun branch di origin nei ref locali (esegui 'sync')" "prima del sync: chiede sync"
    er sync
    assert_rc 0 "$RC" "sync di un repo vuoto"
    er mirror -n
    assert_rc 0 "$RC" "mirror -n di un repo vuoto"
    assert_true "dry-run: repo di destinazione non creato" test ! -d "$(dest vuoto)"
    er mirror
    assert_rc 0 "$RC" "mirror di un repo vuoto"
    assert_contains "$OUT" "origin vuoto · repo vuoto sul target" "repo vuoto copiato"
    assert_true "repo vuoto creato su target" test -d "$(dest vuoto)"
    assert_eq "$(dest vuoto)" "$(git -C "$T/vuoto" remote get-url target)" "remote di destinazione aggiunto"
    er compare
    assert_rc 0 "$RC" "compare di un repo vuoto"
    assert_contains "$OUT" "uguali 0 · target → origin 0 · origin → target 0 · divergenti 0" "compare: nulla da portare"
    er push target origin --all
    assert_rc 0 "$RC" "push --all di un repo vuoto"
    assert_not_contains "$OUT" "Errore inatteso" "push --all senza branch da portare: nessun errore"
    er status
    assert_not_contains "$OUT" "Errore inatteso" "report di un repo vuoto: nessun errore"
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
    assert_contains "$(head -n1 <<<"$OUT")" "▶ src/app · unmirror · dry-run" "unmirror: prima riga con il nome del repository"
    assert_eq "$before" "$(ls "$T/gh/me")" "dry-run non elimina nulla"
    assert_contains "$OUT" "ELIMINA  github.com/me/app" "piano di eliminazione"

    run_unmirror
    assert_rc 1 "$RC" "senza -y e senza terminale"
    assert_contains "$OUT" "usa -y/--yes" "chiede -y"

    STUB_SCOPES="'repo'" run_unmirror -y
    assert_rc 1 "$RC" "scope delete_repo mancante"
    assert_contains "$OUT" "delete_repo" "messaggio scope"

    run_unmirror -y -o qualcun-altro
    assert_rc 1 "$RC" "owner diverso rifiutato"
    assert_eq "$before" "$(ls "$T/gh/me")" "nessuna eliminazione con owner diverso"

    run_unmirror -y
    assert_rc 0 "$RC" "unmirror"
    assert_eq "" "$(ls "$T/gh/me")" "repo di destinazione eliminati"
    assert_eq "origin" "$(git -C "$W" remote)" "remote di destinazione rimosso (root)"
    assert_eq "origin" "$(git -C "$W/remoteguilibrary/third_party/protobuf" remote)" "remote rimosso (annidato)"
    assert_eq "" "$(git -C "$W" status --porcelain)" "working tree intatta"

    run_unmirror --yes
    assert_rc 0 "$RC" "unmirror idempotente"
    unset STUB_SCOPES
}

test_update() {
    setup_fixture update
    # Copia dello script in una cartella "installata", symlink 'mall' in
    # un'altra cartella e due release finte
    local inst="$T/installato" links="$T/links"
    mkdir -p "$inst" "$links" "$T/gh/releases/v9.9.9"
    cp "$MIRROR" "$inst/"
    printf '#!/bin/sh\n' > "$inst/altro.sh"
    ln -s ../installato/mirror-all "$links/mall"          # symlink relativo
    ln -s "$inst/mirror-all" "$links/mirror-all-abs"       # symlink assoluto
    "$ROOT/tools/package.sh" 9.9.9 "$T/gh/releases/v9.9.9" >/dev/null
    cp -r "$T/gh/releases/v9.9.9" "$T/gh/releases/latest"
    assert_eq "mirror-all-9.9.9/LICENSE|mirror-all-9.9.9/README.md|mirror-all-9.9.9/mirror-all" \
        "$(tar -tzf "$T/gh/releases/v9.9.9/mirror-all-9.9.9.tar.gz" | grep -v '/$' | sort | paste -sd'|' -)" "contenuto del pacchetto"

    OUT=$(PATH="$T/bin:$PATH" "$inst/mirror-all" update -n 2>&1); RC=$?
    assert_rc 0 "$RC" "update dry-run"
    assert_contains "$OUT" "verrebbe installata la versione 9.9.9" "dry-run indica la versione"
    assert_eq "mirror-all dev" "$("$inst/mirror-all" --version)" "dry-run non sostituisce"

    # Da un symlink relativo: si aggiorna il file reale, il symlink resta
    OUT=$(PATH="$T/bin:$PATH" "$links/mall" update 2>&1); RC=$?
    assert_rc 0 "$RC" "update tramite mall"
    assert_contains "$OUT" "Checksum SHA256 verificato" "checksum verificato"
    assert_contains "$OUT" "Aggiornato alla versione 9.9.9: $inst/mirror-all" "aggiorna il file reale"
    assert_eq "mirror-all 9.9.9" "$("$inst/mirror-all" --version)" "mirror-all aggiornato"
    assert_eq "mall 9.9.9" "$("$links/mall" --version)" "mall punta alla nuova versione"
    assert_true "mall è ancora un symlink" test -L "$links/mall"
    assert_eq "../installato/mirror-all" "$(readlink "$links/mall")" "symlink invariato"
    assert_true "nessun file nella cartella del symlink" test ! -e "$links/mirror-all"
    assert_true "altri file intatti" test -f "$inst/altro.sh"
    assert_true "eseguibile" test -x "$inst/mirror-all"

    OUT=$(PATH="$T/bin:$PATH" "$links/mirror-all-abs" update 2>&1); RC=$?
    assert_contains "$OUT" "Già alla versione 9.9.9" "symlink assoluto: nessun aggiornamento se già aggiornato"

    # Archivio manomesso: checksum errato, niente sostituzione
    mkdir -p "$T/gh/releases/v6.6.6"
    "$ROOT/tools/package.sh" 6.6.6 "$T/gh/releases/v6.6.6" >/dev/null
    echo "manomesso" >> "$T/gh/releases/v6.6.6/mirror-all-6.6.6.tar.gz"
    OUT=$(PATH="$T/bin:$PATH" "$links/mall" update --tag v6.6.6 2>&1); RC=$?
    assert_rc 1 "$RC" "checksum errato rifiutato"
    assert_contains "$OUT" "Checksum non valido" "messaggio checksum"
    assert_eq "mirror-all 9.9.9" "$("$inst/mirror-all" --version)" "versione invariata dopo checksum errato"
    assert_true "symlink intatto dopo un errore" test -L "$links/mall"
}

# =============================================================================
# MAIN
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
    test_narrow_terminal
    test_branch_only_submodules
    test_source_remote
    test_exclude_own_script
    test_project_repos
    test_config
    test_mall_alias
    test_broken_remote_refs
    test_rewrite_detection
    test_uninitialized_not_branch_only
    test_fetch_no_recurse_and_corruption
    test_compare_and_push
    test_owners_and_fix_remotes
    test_submodule_sync_tracks_target
    test_empty_repository
    test_unmirror
    test_update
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

printf '\n%s%d asserzioni passate, %d fallite%s\n' "$C_BOLD" "$PASSED" "$FAILED" "$C_NC"
if (( FAILED > 0 )); then
    printf '%sFallimenti:%s\n' "$C_RED" "$C_NC"
    printf '  - %s\n' "${FAILURES[@]}"
    exit 1
fi
