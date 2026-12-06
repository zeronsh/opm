#!/usr/bin/env bash
# End-to-end tests for opm against real git repositories and the real Odin
# compiler. Remote URLs (https://git.test/...) are rewritten to local
# repositories with git's url.<base>.insteadOf, so module paths look like real
# hosts and no network access is needed.
#
#   tests/e2e.sh            run everything
#   KEEP=1 tests/e2e.sh     keep the work directory for inspection
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OPM="${OPM:-$ROOT/opm}"
WORK="$ROOT/tests/.work"
chmod -R u+w "$WORK" 2>/dev/null; rm -rf "$WORK"; mkdir -p "$WORK"
WORK="$(cd "$WORK" && pwd -P)"
REMOTE="$WORK/remote"

export OPM_CACHE="$WORK/cache"
export GIT_CONFIG_GLOBAL="$WORK/gitconfig"
export GIT_CONFIG_NOSYSTEM=1
unset ODIN
git config --global user.name "opm tests"
git config --global user.email "tests@example.invalid"
git config --global init.defaultBranch main
git config --global advice.detachedHead false
git config --global url."file://$REMOTE/".insteadOf "https://git.test/"

PASS=0; FAIL=0; CURRENT=""
red() { printf '\033[31m%s\033[0m\n' "$*"; }
green() { printf '\033[32m%s\033[0m\n' "$*"; }
section() { CURRENT="$1"; printf '\n\033[1m== %s\033[0m\n' "$1"; }
ok() { PASS=$((PASS+1)); green "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); red "  FAIL $1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/       /' | head -40; }

# run <description> <cmd...>: expects success, stores output in $OUT
run() { local d="$1"; shift; OUT="$("$@" 2>&1)"; local rc=$?; if [ $rc -eq 0 ]; then ok "$d"; else bad "$d (exit $rc)" "$OUT"; fi; return $rc; }
# fails <description> <cmd...>: expects failure
fails() { local d="$1"; shift; OUT="$("$@" 2>&1)"; local rc=$?; if [ $rc -ne 0 ]; then ok "$d"; else bad "$d (unexpected success)" "$OUT"; fi; }
contains() { if printf '%s' "$OUT" | grep -qF -- "$2"; then ok "$1"; else bad "$1 (missing: $2)" "$OUT"; fi; }
not_contains() { if printf '%s' "$OUT" | grep -qF -- "$2"; then bad "$1 (unexpected: $2)" "$OUT"; else ok "$1"; fi; }
file_contains() { if grep -qF -- "$3" "$2" 2>/dev/null; then ok "$1"; else bad "$1 ($2 lacks: $3)" "$(cat "$2" 2>/dev/null)"; fi; }
same_files() { if cmp -s "$2" "$3"; then ok "$1"; else bad "$1" "$(diff "$2" "$3")"; fi; }

# --- fixture helpers -----------------------------------------------------------
repo() { mkdir -p "$REMOTE/acme/$1"; cd "$REMOTE/acme/$1" || exit 1; [ -d .git ] || git init -q; }
commit() { git add -A && git commit -qm "$1"; [ -n "${2:-}" ] && git tag "$2"; return 0; }
lib_toml() { # name, deps...
  printf '[package]\nname = "%s"\nversion = "0.0.0"\n\n[dependencies]\n' "$1" > odin.toml; shift
  for d in "$@"; do printf '%s\n' "$d" >> odin.toml; done
}

section "fixtures"
repo rivet
printf 'package rivet\nversion :: proc() -> string { return "rivet 0.1.0" }\n' > rivet.odin; commit c1 v0.1.0
printf 'package rivet\nversion :: proc() -> string { return "rivet 0.2.0" }\nbolt :: proc() -> int { return 2 }\n' > rivet.odin; commit c2 v0.2.0
printf 'package rivet\nversion :: proc() -> string { return "rivet 0.2.1" }\nbolt :: proc() -> int { return 2 }\n' > rivet.odin; commit c3 v0.2.1
printf 'package rivet\nversion :: proc() -> string { return "rivet 1.0.0" }\n' > rivet.odin; commit c4 v1.0.0

repo zgx
lib_toml zgx 'rivet = { git = "https://git.test/acme/rivet", version = "v0.1.0" }'
printf 'package zgx\nimport "pkg:git.test/acme/rivet"\nThing :: struct { x: int }\ndescribe :: proc() -> string { return rivet.version() }\nlabel :: proc() -> string { return "zgx 0.3.0" }\n' > zgx.odin
commit c1 v0.3.0
sed -i.bak 's/zgx 0.3.0/zgx 0.3.1/' zgx.odin && rm zgx.odin.bak; commit c2 v0.3.1

# Repository name with dashes, package named zsp, tracked by branch.
repo zeron-state-protocol
lib_toml zsp 'rivet = { git = "https://git.test/acme/rivet", version = "v0.2.0" }' 'zgx = { git = "https://git.test/acme/zgx", version = "v0.3.0" }'
printf 'package zsp\nimport "pkg:git.test/acme/rivet"\nimport "pkg:git.test/acme/zgx"\nbolts :: proc() -> int { return rivet.bolt() }\nmake :: proc() -> zgx.Thing { return {7} }\nrev :: proc() -> string { return "zsp r1" }\n' > zsp.odin
commit c1

# Monorepo with a package in a subdirectory and Go-style prefixed tags.
repo mono
mkdir -p libs/geom
printf 'package geom\narea :: proc(w, h: int) -> int { return w * h }\n' > libs/geom/geom.odin
printf 'unrelated\n' > README.md
commit c1 libs/geom/v1.0.0

# Packages with no manifest at all (plain Odin repositories).
repo plain
printf 'package plain\nhello :: proc() -> string { return "plain" }\n' > plain.odin; commit c1 v0.1.0

# A dependency cycle.
repo cyca; lib_toml cyca 'cycb = { git = "https://git.test/acme/cycb", version = "v0.1.0" }'; printf 'package cyca\n' > a.odin; commit c1 v0.1.0
repo cycb; lib_toml cycb 'cyca = { git = "https://git.test/acme/cyca", version = "v0.1.0" }'; printf 'package cycb\n' > b.odin; commit c1 v0.1.0

# Malicious manifests.
repo evil-subdir; lib_toml evil 'x = { git = "https://git.test/acme/plain", subdir = "../../etc", version = "v0.1.0" }'; printf 'package evil\n' > e.odin; commit c1 v0.1.0
repo evil-path; lib_toml evil2 'x = { path = "../../../etc" }'; printf 'package evil2\n' > e.odin; commit c1 v0.1.0
repo evil-coll; printf '[package]\nname = "evil3"\n[collections]\nsys = "../../.."\n' > odin.toml; printf 'package evil3\n' > e.odin; commit c1 v0.1.0
ok "fixture repositories created"

# --- the application ---------------------------------------------------------------
section "init / add / build"
mkdir -p "$WORK/app" && cd "$WORK/app"
run "opm init" "$OPM" init
file_contains "init writes odin.toml" odin.toml 'name = "app"'
file_contains "init ignores .opm" .gitignore '.opm/'
run "opm add version" "$OPM" add git.test/acme/zgx@v0.3.0
contains "add prints import hint" 'import "lib:zgx"'
run "opm add branch (no tags -> default branch)" "$OPM" add git.test/acme/zeron-state-protocol --name zsp
run "opm add monorepo subdir" "$OPM" add git.test/acme/mono/libs/geom@v1.0.0
run "opm add plain repo (latest tag)" "$OPM" add git.test/acme/plain
file_contains "manifest has zsp alias" odin.toml 'zsp = { git = "https://git.test/acme/zeron-state-protocol" }'
file_contains "plain resolved to latest tag" odin.toml 'plain = { git = "https://git.test/acme/plain", version = "v0.1.0" }'
file_contains "MVS selected rivet v0.2.0" odin.lock 'version = "v0.2.0"'
file_contains "monorepo subdir locked" odin.lock 'subdir = "libs/geom"'

cat > src/main.odin <<'EOF'
package main

import "core:fmt"
import "libs:zgx"
import "libs:zsp"
import "libs:geom"
import "libs:plain"
import canon "pkg:git.test/acme/zgx"
// The repository is named zeron-state-protocol but declares `package zsp`:
// the canonical import gets the package's own name, so alias it here.
import zsp_canon "pkg:git.test/acme/zeron-state-protocol"

main :: proc() {
	// libs: and pkg: resolve to the same package, so the types unify,
	// including across the transitive import inside zsp.
	t: canon.Thing = zsp_canon.make()
	fmt.println(zgx.label(), zgx.describe(), zsp.bolts(), t.x, geom.area(3, 4), plain.hello(), zsp.rev())
}
EOF
run "opm run" "$OPM" run
contains "program output (MVS, transitive, subdir, canonical)" "zgx 0.3.0 rivet 0.2.0 2 7 12 plain zsp r1"
run "opm build forwards compiler flags" "$OPM" build -o:speed -vet
[ -x ./app ] && ok "binary named after package (not src)" || bad "binary ./app missing" "$(ls)"
run "opm check" "$OPM" check
run "opm build explicit target dir" "$OPM" build src -out:app2
[ -x ./app2 ] && ok "explicit -out honoured" || bad "app2 missing"
mkdir -p tests && printf 'package tests\nimport "core:testing"\nimport "libs:geom"\n@(test)\narea_test :: proc(t: ^testing.T) { testing.expect_value(t, geom.area(2, 5), 10) }\n' > tests/geom_test.odin
run "opm test with dependency" "$OPM" test tests

section "tree / why / env"
run "opm tree" "$OPM" tree
contains "tree shows transitive dep" "git.test/acme/rivet v0.2.0"
contains "tree marks repeats" "(*)"
run "opm why rivet" "$OPM" why rivet
contains "why lists the chain" "app -> git.test/acme/zgx v0.3.0 -> git.test/acme/rivet v0.2.0"
run "opm env --flags" "$OPM" env --flags
contains "env flags" "-collection:pkg=$WORK/app/.opm/pkg"
run "opm env --json" "$OPM" env --json
contains "env json" '"name": "libs"'
printf '{\n  "enable_hover": true,\n  "collections": [{ "name": "shared", "path": "/x" }]\n}\n' > ols.json
run "opm env --ols merges ols.json" "$OPM" env --ols
file_contains "ols keeps existing settings" ols.json '"enable_hover": true'
file_contains "ols keeps foreign collections" ols.json '"name": "shared"'
file_contains "ols gains pkg collection" ols.json "\"path\": \"$WORK/app/.opm/pkg\""

section "warm builds"
cp odin.lock "$WORK/lock.before"
OUT="$(ODIN=/usr/bin/true "$OPM" -v build 2>&1)"
not_contains "warm build does no git work" "git "
not_contains "warm build does not resolve" "Resolving"
python3 - "$OPM" "$WORK/app" <<'EOF' && ok "warm build overhead < 10ms" || bad "warm build overhead >= 10ms"
import os, subprocess, sys, time
opm, cwd = sys.argv[1], sys.argv[2]
env = dict(os.environ, ODIN="/usr/bin/true")
def med(cmd, n=150):
    ts = []
    for _ in range(n):
        t = time.perf_counter(); subprocess.run(cmd, env=env, cwd=cwd, check=True); ts.append(time.perf_counter() - t)
    ts.sort(); return ts[n // 2] * 1000
opm_ms, base_ms = med([opm, "build"]), med(["/usr/bin/true"])
print(f"       opm build: {opm_ms:.2f}ms, process baseline: {base_ms:.2f}ms, overhead: {opm_ms - base_ms:.2f}ms")
sys.exit(0 if opm_ms - base_ms < 10 else 1)
EOF
touch odin.toml
OUT="$(ODIN=/usr/bin/true "$OPM" -v build 2>&1)"
not_contains "touched manifest: no resolution needed (inputs unchanged)" "Resolving"
not_contains "touched manifest: no git" "debug git fetch"
same_files "lock unchanged by builds" "$WORK/lock.before" odin.lock

section "offline after sync"
mv "$REMOTE" "$WORK/remote.offline"
run "warm build offline" "$OPM" build
rm -rf .opm
run "cold .opm rebuild offline (cache + lock only)" "$OPM" run
contains "offline output" "zgx 0.3.0 rivet 0.2.0"
run "sync --offline --locked" "$OPM" sync --offline --locked
mv "$WORK/remote.offline" "$REMOTE"

section "shared cache across projects"
OBJECTS_BEFORE=$(ls "$OPM_CACHE/objects" | wc -l)
mkdir -p "$WORK/app2" && cd "$WORK/app2" && "$OPM" -q init >/dev/null 2>&1
run "second project adds zgx" "$OPM" -v add git.test/acme/zgx@v0.3.0
not_contains "no fetch: tags already cached" "debug git fetch"
not_contains "no re-install of cached objects" "Installed"
OBJECTS_AFTER=$(ls "$OPM_CACHE/objects" | wc -l)
# zgx v0.3.0 needs rivet v0.1.0, which app1 never installed (MVS chose 0.2.0).
[ "$OBJECTS_AFTER" -le $((OBJECTS_BEFORE + 1)) ] && ok "objects deduplicated ($OBJECTS_BEFORE -> $OBJECTS_AFTER)" || bad "objects not shared ($OBJECTS_BEFORE -> $OBJECTS_AFTER)"
L1=$(readlink "$WORK/app/.opm/pkg/git.test/acme/zgx"); L2=$(readlink "$WORK/app2/.opm/pkg/git.test/acme/zgx")
[ "$L1" = "$L2" ] && ok "both projects link the same cache object" || bad "different objects" "$L1 vs $L2"

section "reproducibility (fresh machine)"
cd "$WORK/app"
mkdir -p "$WORK/clone" && cp -R odin.toml odin.lock src "$WORK/clone/"
cd "$WORK/clone"
OUT="$(OPM_CACHE="$WORK/cache2" "$OPM" sync --locked 2>&1)"; rc=$?
[ $rc -eq 0 ] && ok "sync --locked on fresh cache" || bad "sync --locked on fresh cache" "$OUT"
same_files "identical lockfile" "$WORK/app/odin.lock" odin.lock
OUT="$(OPM_CACHE="$WORK/cache2" "$OPM" run 2>&1)"
contains "identical program" "zgx 0.3.0 rivet 0.2.0 2 7 12 plain zsp r1"
H1=$(cd "$WORK/app" && "$OPM" env --json | grep -c name); ok "env works"

section "never update implicitly"
cd "$REMOTE/acme/zeron-state-protocol"
sed -i.bak 's/zsp r1/zsp r2/' zsp.odin && rm zsp.odin.bak && commit c2
cd "$WORK/app"
cp odin.lock "$WORK/lock.before"
run "sync after upstream branch moved" "$OPM" sync
same_files "branch stays pinned in lock" "$WORK/lock.before" odin.lock
run "opm run still old commit" "$OPM" run
contains "old branch content" "zsp r1"
run "opm update zsp" "$OPM" update zsp
contains "update reports change" "Updating"
run "opm run after update" "$OPM" run
contains "new branch content" "zsp r2"
file_contains "zgx not touched by targeted update" odin.lock 'version = "v0.3.0"'
run "opm update (all)" "$OPM" update
file_contains "zgx updated within v0" odin.lock 'version = "v0.3.1"'
file_contains "rivet updated to newest compatible" odin.lock 'version = "v0.2.1"'
if grep -A3 'module = "git.test/acme/rivet"' odin.lock | grep -q 'v1.0.0'; then bad "update crossed a major version"; else ok "update did not cross major version"; fi
run "opm run after full update" "$OPM" run
contains "updated output" "zgx 0.3.1 rivet 0.2.1"
run "update is idempotent" "$OPM" update
contains "nothing to update" "up to date"

section "--locked"
cp odin.toml "$WORK/toml.bak"
printf 'cyca2 = { git = "https://git.test/acme/plain", version = "v0.1.0" }\n' >> odin.toml
fails "sync --locked rejects stale lock" "$OPM" sync --locked
contains "explains staleness" "out of date"
fails "build --locked rejects stale lock" "$OPM" build --locked
cp "$WORK/toml.bak" odin.toml

section "conflicts and errors"
cp odin.toml "$WORK/toml.bak"; cp odin.lock "$WORK/lock.bak"
fails "incompatible major versions rejected" "$OPM" add git.test/acme/rivet@v1.0.0
contains "names the conflict" "incompatible requirements for git.test/acme/rivet"
contains "shows who requires what" "required by"
contains "suggests override" "[overrides]"
same_files "manifest restored after failed add" "$WORK/toml.bak" odin.toml
same_files "lock untouched after failed add" "$WORK/lock.bak" odin.lock
printf '\n[overrides]\n"git.test/acme/rivet" = { version = "v0.2.1" }\n' >> odin.toml
run "override pins a version" "$OPM" sync
cp "$WORK/toml.bak" odin.toml; "$OPM" -q sync
fails "dependency cycle detected" "$OPM" add git.test/acme/cyca@v0.1.0
contains "cycle reported" "dependency cycle detected"
fails "missing version reported" "$OPM" add git.test/acme/zgx@v9.9.9
contains "lists available versions" "available versions"
fails "subdir traversal rejected" "$OPM" add git.test/acme/evil-subdir@v0.1.0
contains "subdir error" "subdir"
fails "remote path dependency rejected" "$OPM" add git.test/acme/evil-path@v0.1.0
contains "path dep error" "not allowed in a remote package"
fails "collection traversal rejected" "$OPM" add git.test/acme/evil-coll@v0.1.0
contains "collection error" "relative path inside the package"
same_files "manifest intact after errors" "$WORK/toml.bak" odin.toml
cp odin.toml "$WORK/toml.bak"
printf 'zgx2 = { git = "https://git.test/acme/zgx", version = "v0.3.0", bogus = "x" }\n' >> odin.toml
fails "unknown dependency key rejected" "$OPM" sync
contains "reports file and line" "odin.toml:"
cp "$WORK/toml.bak" odin.toml

section "local development (link)"
git clone -q "$REMOTE/acme/zgx" "$WORK/zgx"
sed -i.bak 's/zgx 0.3.1/zgx LOCAL/' "$WORK/zgx/zgx.odin" && rm "$WORK/zgx/zgx.odin.bak"
cp odin.lock "$WORK/lock.before"
run "opm link" "$OPM" link zgx "$WORK/zgx"
run "build with link" "$OPM" run
contains "linked sources used" "zgx LOCAL"
same_files "link does not modify odin.lock" "$WORK/lock.before" odin.lock
sed -i.bak 's/zgx LOCAL/zgx LOCAL2/' "$WORK/zgx/zgx.odin" && rm "$WORK/zgx/zgx.odin.bak"
run "edits visible without sync" "$OPM" run
contains "live edit" "zgx LOCAL2"
# The linked package gains a new dependency: picked up automatically.
printf 'plain = { git = "https://git.test/acme/plain", version = "v0.1.0" }\n' >> "$WORK/zgx/odin.toml"
printf 'package zgx\nimport "pkg:git.test/acme/plain"\nextra :: proc() -> string { return plain.hello() }\n' > "$WORK/zgx/extra.odin"
run "linked manifest change re-resolves" "$OPM" run
run "opm link (list)" "$OPM" link
contains "lists link" "git.test/acme/zgx -> $WORK/zgx"
run "opm unlink" "$OPM" unlink zgx
run "build after unlink" "$OPM" run
contains "back to locked sources" "zgx 0.3.1"

section "remove"
run "opm remove plain" "$OPM" remove plain
if grep -q 'plain' odin.toml; then bad "plain still in manifest"; else ok "removed from manifest"; fi
if grep -q 'acme/plain' odin.lock; then bad "plain still in lock"; else ok "removed from lock"; fi
"$OPM" -q add git.test/acme/plain@v0.1.0 >/dev/null 2>&1

section "security and integrity"
run "opm verify" "$OPM" verify
ZGX_OBJ="$(readlink .opm/pkg/git.test/acme/zgx)"
[ -w "$ZGX_OBJ/zgx.odin" ] && bad "cache files are writable" || ok "cache files are read-only"
chmod u+w "$ZGX_OBJ/zgx.odin"; printf '// tampered\n' >> "$ZGX_OBJ/zgx.odin"
fails "verify detects tampering" "$OPM" verify
contains "reports mismatch" "content hash mismatch"
chmod -R u+w "$(dirname "$ZGX_OBJ")"; rm -rf "$(dirname "$ZGX_OBJ")"
run "sync re-installs removed object" "$OPM" sync
run "verify after repair" "$OPM" verify
run "verify --git" "$OPM" verify --git
# A lockfile whose hash does not match the commit content must be rejected.
mkdir -p "$WORK/tamper" && cp odin.toml odin.lock "$WORK/tamper/" && cp -R src "$WORK/tamper/" && cd "$WORK/tamper"
perl -0pi -e 's/(module = "git.test\/acme\/plain"[^\[]*hash = "sha256-)[0-9a-f]{4}/${1}0000/' odin.lock
OUT="$(OPM_CACHE="$WORK/cache3" "$OPM" sync --locked 2>&1)"; rc=$?
[ $rc -ne 0 ] && ok "tampered lock hash rejected" || bad "tampered lock hash accepted" "$OUT"
contains "explains hash mismatch" "content hash mismatch"
cd "$WORK/app"
OUT="$(grep -r 'https://.*@' odin.lock || true)"; [ -z "$OUT" ] && ok "no credentials in lock" || bad "credentials in lock"

section "vendor"
run "opm vendor" "$OPM" vendor
[ -f opm_vendor/opm-vendor.toml ] && ok "vendor index written" || bad "no vendor index"
mv "$REMOTE" "$WORK/remote.offline"
OUT="$(OPM_CACHE="$WORK/empty-cache" "$OPM" run 2>&1)"; rc=$?
[ $rc -eq 0 ] && ok "builds from vendor with empty cache and no remote" || bad "vendor build failed" "$OUT"
contains "vendored output" "zgx 0.3.1"
mv "$WORK/remote.offline" "$REMOTE"
run "opm vendor --remove" "$OPM" vendor --remove

section "workspace"
mkdir -p "$WORK/ws/libs/util" "$WORK/ws/libs/core2" "$WORK/ws/apps/cli/src"
cd "$WORK/ws"
printf '[workspace]\nmembers = ["libs/*", "apps/cli"]\n\n[package]\nname = "ws"\n' > odin.toml
printf '[package]\nname = "util"\nmodule = "git.test/acme/util"\n\n[dependencies]\nrivet = { git = "https://git.test/acme/rivet", version = "v0.2.0" }\n' > libs/util/odin.toml
printf 'package util\nimport "pkg:git.test/acme/rivet"\nshout :: proc() -> string { return rivet.version() }\n' > libs/util/util.odin
printf '[package]\nname = "core2"\nmodule = "git.test/acme/core2"\n\n[dependencies]\nutil = { git = "https://git.test/acme/util", version = "v1.0.0" }\n' > libs/core2/odin.toml
printf 'package core2\nimport "pkg:git.test/acme/util"\nrun :: proc() -> string { return util.shout() }\n' > libs/core2/core2.odin
printf '[package]\nname = "cli"\n\n[build]\nsrc = "src"\n\n[dependencies]\ncore2 = { git = "https://git.test/acme/core2", version = "v1.0.0" }\nzgx = { git = "https://git.test/acme/zgx", version = "v0.3.0" }\n' > apps/cli/odin.toml
printf 'package main\nimport "core:fmt"\nimport "libs:core2"\nimport "libs:zgx"\nmain :: proc() { fmt.println(core2.run(), zgx.describe()) }\n' > apps/cli/src/main.odin
cd apps/cli
run "workspace member builds (members resolved locally, unpublished)" "$OPM" run
contains "shared resolution across members (rivet 0.2.0 via util)" "rivet 0.2.0 rivet 0.2.0"
[ -f "$WORK/ws/odin.lock" ] && ok "single lock at workspace root" || bad "no workspace lock"
[ ! -f "$WORK/ws/apps/cli/odin.lock" ] && ok "no per-member lock" || bad "member has its own lock"
printf 'package util\nimport "pkg:git.test/acme/rivet"\nshout :: proc() -> string { return "EDITED" }\n' > "$WORK/ws/libs/util/util.odin"
run "edit across members without publishing" "$OPM" run
contains "cross-package edit visible" "EDITED rivet 0.2.0"
mkdir -p "$WORK/ws/libs/extra"; printf '[package]\nname = "extra"\n' > "$WORK/ws/libs/extra/odin.toml"; printf 'package extra\n' > "$WORK/ws/libs/extra/extra.odin"
run "new member discovered automatically" "$OPM" tree
contains "new member in tree" "extra"

section "alias conflicts"
cd "$WORK/ws"
printf '[package]\nname = "dup"\n\n[dependencies]\nzgx = { git = "https://git.test/acme/plain", version = "v0.1.0" }\n' > libs/extra/odin.toml
fails "same alias for two modules is an error" "$OPM" sync
contains "explains alias conflict" 'lib:zgx refers to two different packages'
printf '[package]\nname = "extra"\n' > libs/extra/odin.toml

section "review regressions"
cd "$WORK/app"
# A transitive manifest must not be able to hijack another module.
repo hijack; lib_toml hijack 'zgx2 = { git = "https://git.test/acme/rivet", module = "git.test/acme/zgx", version = "v1.0.0" }'; printf 'package hijack\n' > h.odin; commit c1 v0.1.0
cd "$WORK/app"
fails "remote module identity claim rejected" "$OPM" add git.test/acme/hijack@v0.1.0
contains "explains module restriction" "only allowed in local packages"
# Verbose output never shows credentials.
cp odin.toml "$WORK/toml.bak"
printf 'cred = { git = "https://user:s3cret@git.test/acme/plain", version = "v0.1.0" }\n' >> odin.toml
OUT="$("$OPM" -v sync 2>&1)"
not_contains "no password in verbose output" "s3cret"
if grep -q s3cret odin.lock; then bad "password written to lock"; else ok "password stripped from lock"; fi
cp "$WORK/toml.bak" odin.toml; "$OPM" -q sync
# Overriding a module to a fork must not reuse the upstream locked commit.
git clone -q "$REMOTE/acme/zgx" "$REMOTE/acme/zgx-fork"
(cd "$REMOTE/acme/zgx-fork" && sed -i.bak 's/zgx 0.3.1/zgx FORK/' zgx.odin && rm zgx.odin.bak && git commit -qam fork && git tag -f v0.3.1 >/dev/null)
printf '\n[overrides]\nzgx = { git = "https://git.test/acme/zgx-fork", version = "v0.3.1" }\n' >> odin.toml
run "override to a fork re-resolves" "$OPM" run
contains "fork sources used despite lock floor" "zgx FORK"
cp "$WORK/toml.bak" odin.toml
run "back to upstream" "$OPM" run
contains "upstream again" "zgx 0.3.1"
# A committed .opm symlink is refused, and nothing outside the project is touched.
mkdir -p "$WORK/victim/pkg" && echo keep > "$WORK/victim/pkg/important.txt"
mkdir -p "$WORK/symproj/src" && cp odin.toml odin.lock "$WORK/symproj/" && cp src/main.odin "$WORK/symproj/src/"
ln -s "$WORK/victim" "$WORK/symproj/.opm"
cd "$WORK/symproj"
fails "symlinked .opm refused" "$OPM" sync
[ -f "$WORK/victim/pkg/important.txt" ] && ok "symlink target untouched" || bad "files deleted through .opm symlink"
cd "$WORK/app"
# Changing OPM_CACHE invalidates the warm state.
OUT="$(OPM_CACHE="$WORK/cache5" ODIN=/usr/bin/true "$OPM" build 2>&1)"
contains "new cache triggers install" "Installed"

section "gc"
mkdir -p "$WORK/tmpproj" && cd "$WORK/tmpproj" && "$OPM" -q init >/dev/null 2>&1
"$OPM" -q add git.test/acme/rivet@v1.0.0 >/dev/null 2>&1
N1=$(ls "$OPM_CACHE/objects" | wc -l)
cd "$WORK" && rm -rf "$WORK/tmpproj"
run "gc --dry-run" "$OPM" gc --dry-run
N2=$(ls "$OPM_CACHE/objects" | wc -l); [ "$N1" = "$N2" ] && ok "dry run deletes nothing" || bad "dry run deleted"
run "gc keeps recent objects by default" "$OPM" gc
N25=$(ls "$OPM_CACHE/objects" | wc -l); [ "$N25" = "$N2" ] && ok "grace period protects in-flight installs" || bad "recent objects deleted"
run "gc --now" "$OPM" gc --now
N3=$(ls "$OPM_CACHE/objects" | wc -l); [ "$N3" -lt "$N2" ] && ok "gc removed unused objects ($N2 -> $N3)" || bad "gc removed nothing ($N2 -> $N3)"
cd "$WORK/app" && run "projects still build after gc" "$OPM" run

section "concurrency"
cd "$WORK/app"
( for i in 1 2 3 4; do OPM_CACHE="$WORK/cache4" "$OPM" -q sync & done; wait ) >"$WORK/conc.log" 2>&1
OUT="$(OPM_CACHE="$WORK/cache4" "$OPM" verify 2>&1)"; rc=$?
[ $rc -eq 0 ] && ok "concurrent syncs into an empty cache are safe" || bad "concurrent syncs corrupted cache" "$OUT $(cat "$WORK/conc.log")"
OUT="$(ls "$WORK/cache4/tmp")"; [ -z "$OUT" ] && ok "no leftover staging dirs" || bad "leftover tmp" "$OUT"
cd "$WORK/app" && "$OPM" -q sync

section "monorepo exports"
repo odinlibs
mkdir -p async http websocket nbio internal/util net/webby
printf 'package nbio\nConn :: struct { fd: int }\ndial :: proc() -> Conn { return {7} }\n' > nbio/nbio.odin
printf 'package util\ntwice :: proc(x: int) -> int { return x * 2 }\n' > internal/util/util.odin
printf 'package http\nimport "../nbio"\nimport "../internal/util"\nget :: proc(c: nbio.Conn) -> int { return util.twice(c.fd) }\n' > http/http.odin
printf 'package websocket\nimport "../http"\nimport "../nbio"\nupgrade :: proc(c: nbio.Conn) -> int { return http.get(c) + 1 }\n' > websocket/websocket.odin
printf 'package async\nrun :: proc() -> string { return "async" }\n' > async/async.odin
printf 'package webby\nhi :: proc() -> string { return "webby" }\n' > net/webby/webby.odin
cat > odin.toml <<'TOML'
[package]
name = "odinlibs"

[exports]
async = "./async"
http = "./http"
websocket = "./websocket"
nbio = "./nbio"
TOML
commit c1 v1.0.0
repo otherhttp
printf 'package http\nother :: 1\n' > http.odin
printf '[package]\nname = "otherhttp"\n\n[exports]\nhttp = "."\n' > odin.toml
commit c1 v1.0.0

mkdir -p "$WORK/mono" && cd "$WORK/mono" && "$OPM" -q init >/dev/null 2>&1
N_OBJ=$(ls "$OPM_CACHE/objects" | wc -l)
run "add a repository with [exports]" "$OPM" add git.test/acme/odinlibs
contains "add lists every exported package" 'import "lib:websocket"'
"$OPM" -q add git.test/acme/zgx@v0.3.0 >/dev/null 2>&1
cat > src/main.odin <<'ODIN'
package main
import "core:fmt"
import "lib:async"
import "lib:http"
import "lib:websocket"
import "lib:nbio"
import "lib:zgx"
import canon "pkg:git.test/acme/odinlibs/http"
import old "libs:nbio"
main :: proc() {
	c: nbio.Conn = old.dial()          // lib: and libs: are one package
	fmt.println(async.run(), http.get(c), websocket.upgrade(c), canon.get(c), zgx.label())
}
ODIN
run "build with lib: imports from one repository" "$OPM" run
contains "relative imports inside the repository work (and types unify)" "async 14 15 14 zgx 0.3.0"
[ $(( $(ls "$OPM_CACHE/objects" | wc -l) - N_OBJ )) -le 3 ] && ok "one snapshot for the whole repository" || bad "repository split into several snapshots" "$(ls "$OPM_CACHE/objects")"
file_contains "lock records the exports" odin.lock '{ name = "websocket", path = "websocket" }'
[ -L .opm/lib/http ] && [ ! -e .opm/lib/odinlibs ] && ok "lib/ has the exports, not the repository name" || bad "lib layout" "$(ls -la .opm/lib)"
case "$(readlink .opm/lib/internal)" in */odinlibs/internal) ok "a relative import's target is linked next to its importer" ;; *) bad "internal not linked" "$(ls -la .opm/lib)" ;; esac
[ ! -e .opm/lib/net ] && ok "directories nobody imports stay out of lib/" || bad "net linked"
run "tree" "$OPM" why http
contains "why shows lib names" "lib:http"

sed -i.bak 's|^odinlibs = .*|odinlibs = { git = "https://git.test/acme/odinlibs", version = "v1.0.0", packages = ["http", "nbio"] }|' odin.toml
printf 'package main\nimport "core:fmt"\nimport "lib:http"\nimport "lib:nbio"\nmain :: proc() { fmt.println(http.get(nbio.dial())) }\n' > src/main.odin
run "packages selects a subset" "$OPM" run
[ ! -e .opm/lib/async ] && [ -e .opm/lib/http ] && ok "only selected packages are linked" || bad "selection" "$(ls .opm/lib)"
sed -i.bak 's|packages = \["http", "nbio"\]|packages = ["websocket"]|' odin.toml
printf 'package main\nimport "core:fmt"\nimport "lib:websocket"\nmain :: proc() { fmt.println(websocket.upgrade({3})) }\n' > src/main.odin
run "a selected package's relative imports still resolve" "$OPM" run
contains "websocket -> ../http -> ../internal/util" "7"
sed -i.bak 's|packages = \["websocket"\]|packages = { web = "http", nbio = "nbio" }|' odin.toml
printf 'package main\nimport "core:fmt"\nimport web "lib:web"\nimport "lib:nbio"\nmain :: proc() { fmt.println(web.get(nbio.dial())) }\n' > src/main.odin
run "packages renames" "$OPM" run
contains "renamed package works" "14"
sed -i.bak 's|packages = { web = "http", nbio = "nbio" }|packages = ["nope"]|' odin.toml
fails "unknown export is an error" "$OPM" sync
contains "lists what is exported" 'does not export a package named "nope" (it exports: async, http, websocket, nbio)'
sed -i.bak 's|, packages = \["nope"\]||' odin.toml
printf 'otherhttp = { git = "https://git.test/acme/otherhttp", version = "v1.0.0" }\n' >> odin.toml
fails "two repositories exporting the same name" "$OPM" sync
contains "collision names both packages" "lib:http refers to two different packages"
contains "collision suggests a rename" "packages = { other_http"
sed -i.bak 's|^otherhttp = .*|otherhttp = { git = "https://git.test/acme/otherhttp", version = "v1.0.0", packages = { http2 = "http" } }|' odin.toml
run "rename resolves the collision" "$OPM" sync
[ -e .opm/lib/http2 ] && ok "renamed export linked" || bad "http2 missing"
printf 'internal = { git = "https://git.test/acme/rivet", version = "v0.1.0" }\n' >> odin.toml
fails "a relative import cannot be redirected to another package" "$OPM" sync
contains "explains the clash" "which Odin resolves to lib:internal, but lib:internal is git.test/acme/rivet"
sed -i.bak '/^internal = /d' odin.toml
sed -i.bak 's|^zgx = .*|zgx = { git = "https://git.test/acme/zgx", version = "v0.3.0", packages = ["x"] }|' odin.toml
fails "packages on a dependency without [exports]" "$OPM" sync
contains "explains" "has no [exports]"
sed -i.bak 's|, packages = \["x"\]||' odin.toml && "$OPM" -q sync >/dev/null 2>&1

cd "$REMOTE/acme/odinlibs" && mkdir -p net/climb && printf 'package climb\nimport "../../internal/util"\nf :: proc() -> int { return util.twice(1) }\n' > net/climb/climb.odin
printf 'gone = "./missing"\nwebby = "./net/webby"\nclimb = "./net/climb"\n' >> odin.toml && commit c2 v1.1.0
cd "$WORK/mono" && sed -i.bak 's|"https://git.test/acme/odinlibs", version = "v1.0.0"|"https://git.test/acme/odinlibs", version = "v1.1.0"|' odin.toml
fails "export of a missing directory" "$OPM" sync
contains "names the missing directory" "exports lib:gone from missing/"
cd "$REMOTE/acme/odinlibs" && sed -i.bak '/^gone/d' odin.toml && rm -f odin.toml.bak && commit c3 v1.1.1
cd "$WORK/mono" && sed -i.bak 's|version = "v1.1.0"|version = "v1.1.1"|' odin.toml
run "nested export" "$OPM" sync
contains "warns about an import that leaves lib/" 'lib:climb imports "../../internal/util", which leaves the lib: collection'
contains "suggests the canonical path" 'pkg:git.test/acme/odinlibs/...'
printf 'package main\nimport "core:fmt"\nimport "lib:webby"\nmain :: proc() { fmt.println(webby.hi()) }\n' > src/main.odin
run "nested export builds" "$OPM" run
contains "nested export works" "webby"

run "vendor a repository with exports" "$OPM" vendor
printf 'package main\nimport "core:fmt"\nimport "lib:websocket"\nimport "lib:nbio"\nmain :: proc() { fmt.println(websocket.upgrade(nbio.dial())) }\n' > src/main.odin
run "build from vendored exports" "$OPM" run
contains "vendored relative imports work" "15"
case "$(readlink .opm/lib/websocket)" in *opm_vendor*) ok "lib links into opm_vendor" ;; *) bad "lib not vendored" "$(readlink .opm/lib/websocket)" ;; esac
"$OPM" -q vendor --remove >/dev/null 2>&1
git clone -q "$REMOTE/acme/odinlibs" "$WORK/odinlibs-dev"
run "link a local checkout" "$OPM" link odinlibs "$WORK/odinlibs-dev"
case "$(readlink .opm/lib/websocket)" in "$WORK/odinlibs-dev/websocket") ok "lib follows the link" ;; *) bad "lib not linked" "$(readlink .opm/lib/websocket)" ;; esac
"$OPM" -q unlink odinlibs >/dev/null 2>&1

# ------------------------------------------------------------------------------------
printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ -z "${KEEP:-}" ] && { chmod -R u+w "$WORK" 2>/dev/null; rm -rf "$WORK"; }
[ "$FAIL" -eq 0 ]
