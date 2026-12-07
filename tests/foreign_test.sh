#!/usr/bin/env bash
# Tests for foreign libraries ([foreign] in odin.toml) against a local fake of
# the GitHub API and release downloads. The library is a tiny C static
# library built here with cc, linked by a real `odin build` when both are
# available.
#
#   tests/foreign_test.sh         KEEP=1 keeps the work directory
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OPM="${OPM:-$ROOT/opm}"
WORK="$ROOT/tests/.work-foreign"
chmod -R u+w "$WORK" 2>/dev/null; rm -rf "$WORK"; mkdir -p "$WORK"
WORK="$(cd "$WORK" && pwd -P)"
GH="$WORK/gh"          # fake github.com: git repos + releases
export OPM_CACHE="$WORK/cache"
export OPM_CONFIG_DIR="$WORK/config"
export GIT_CONFIG_GLOBAL="$WORK/gitconfig"
export GIT_CONFIG_NOSYSTEM=1
unset ODIN ODIN_ROOT OPM_TRUSTED_TOOLCHAINS GITHUB_TOKEN GH_TOKEN
git config --global user.name "opm tests"
git config --global user.email "tests@example.invalid"
git config --global init.defaultBranch main
git config --global url."file://$GH/git/".insteadOf "https://github.com/"

PASS=0; FAIL=0; SKIP=0
ok() { PASS=$((PASS+1)); printf '\033[32m  ok   %s\033[0m\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '\033[31m  FAIL %s\033[0m\n' "$1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/       /' | head -30; }
skip() { SKIP=$((SKIP+1)); printf '\033[33m  skip %s\033[0m\n' "$1"; }
section() { printf '\n\033[1m== %s\033[0m\n' "$1"; }
run() { local d="$1"; shift; OUT="$("$@" 2>&1)"; local rc=$?; if [ $rc -eq 0 ]; then ok "$d"; else bad "$d (exit $rc)" "$OUT"; fi; return $rc; }
fails() { local d="$1"; shift; OUT="$("$@" 2>&1)"; local rc=$?; if [ $rc -ne 0 ]; then ok "$d"; else bad "$d (unexpected success)" "$OUT"; fi; }
contains() { if printf '%s' "$OUT" | grep -qF -- "$2"; then ok "$1"; else bad "$1 (missing: $2)" "$OUT"; fi; }
file_contains() { if grep -qF -- "$3" "$2" 2>/dev/null; then ok "$1"; else bad "$1 ($2 lacks: $3)" "$(cat "$2" 2>/dev/null)"; fi; }
file_lacks() { if grep -qF -- "$3" "$2" 2>/dev/null; then bad "$1 ($2 has: $3)"; else ok "$1"; fi; }

case "$(uname -s)" in Darwin) OS=macos ;; *) OS=linux ;; esac
case "$(uname -m)" in x86_64|amd64) ARCH=amd64 ;; *) ARCH=arm64 ;; esac
PLAT="$OS-$ARCH"
OTHER=windows-amd64
sha() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }

# The library: libzx.a answering 42, or a placeholder without a C compiler
# (everything but the real link is still tested).
LINK=0
mkdir -p "$WORK/lib"
if command -v cc >/dev/null && command -v ar >/dev/null && command -v odin >/dev/null; then
  echo 'int zx_answer(void) { return 42; }' > "$WORK/lib/zx.c"
  if cc -c -o "$WORK/lib/zx.o" "$WORK/lib/zx.c" && ar rcs "$WORK/lib/libzx.a" "$WORK/lib/zx.o"; then LINK=1; fi
fi
[ "$LINK" = 1 ] || echo "placeholder" > "$WORK/lib/libzx.a"

# archive <out> <name> <platform> [extra file]: a release archive holding
# <name>/<platform>/static/libzx.a, as zgx's bindings/odin/build.sh packs it.
archive() {
  local out="$1" name="$2" plat="$3" extra="${4:-}" stage
  stage="$(mktemp -d "$WORK/stage.XXXXXX")"
  mkdir -p "$stage/$name/$plat/static"
  cp "$WORK/lib/libzx.a" "$stage/$name/$plat/static/"
  [ -n "$extra" ] && echo "$extra" > "$stage/$name/$plat/EXTRA"
  case "$out" in
    *.zip) (cd "$stage" && python3 -m zipfile -c "$out" "$name") ;;
    *) tar -czf "$out" -C "$stage" "$name" ;;
  esac
  rm -rf "$stage"
}

# package <owner/repo> <tag> <manifest> [platforms...]: commits a binding
# package (odin.toml + zx.odin), tags it, and publishes a release with an
# archive per platform.
package() {
  local repo="$1" tag="$2" manifest="$3"; shift 3
  local git="$GH/git/$repo"
  if [ ! -d "$git" ]; then mkdir -p "$git"; (cd "$git" && git init -q); fi
  printf '%s\n' "$manifest" > "$git/odin.toml"
  cat > "$git/zx.odin" <<EOF
package zx
foreign import lib "foreign:zx/$PLAT/static/libzx.a"
foreign lib {
	zx_answer :: proc "c" () -> i32 ---
}
answer :: proc() -> i32 {return zx_answer()}
EOF
  (cd "$git" && git add -A && git commit -q --allow-empty -m "$tag" && git tag -a -m "$tag" "$tag")
  local dir="$GH/releases/$repo/$tag"; mkdir -p "$dir"
  for p in "$@"; do
    case "$p" in windows-*) archive "$dir/zx-foreign-$p.zip" zx "$p" ;; *) archive "$dir/zx-foreign-$p.tar.gz" zx "$p" ;; esac
  done
}
assets() { printf 'assets = { %s = "zx-foreign-%s.tar.gz", %s = "zx-foreign-%s.zip" }' "$PLAT" "$PLAT" "$OTHER" "$OTHER"; }

mkdir -p "$GH/releases"
PORT=$((20000 + RANDOM % 20000))
cat > "$WORK/server.py" <<'EOF'
import hashlib, http.server, json, os, sys, urllib.parse
root, port = sys.argv[1], int(sys.argv[2])
class H(http.server.BaseHTTPRequestHandler):
    def send(self, code, body=b"", ctype="application/json"):
        self.send_response(code); self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def do_GET(self):
        path = urllib.parse.unquote(self.path)
        with open(os.path.join(root, "requests.log"), "a") as f: f.write(path + "\n")
        p = path.strip("/").split("/")
        if p[0] == "api" and len(p) >= 7 and p[1] == "repos" and p[4] == "releases" and p[5] == "tags":
            tag = "/".join(p[6:])
            d = os.path.join(root, p[2], p[3], tag)
            if not os.path.isdir(d): return self.send(404, b'{"message":"Not Found"}')
            assets = []
            for n in sorted(os.listdir(d)):
                if n.startswith("."): continue
                a = {"name": n, "browser_download_url": f"http://127.0.0.1:{port}/{p[2]}/{p[3]}/releases/download/{tag}/{n}"}
                a["digest"] = None if os.path.exists(os.path.join(d, ".nodigest")) else "sha256:" + hashlib.sha256(open(os.path.join(d, n), "rb").read()).hexdigest()
                assets.append(a)
            return self.send(200, json.dumps({"tag_name": tag, "assets": assets}).encode())
        if len(p) >= 6 and p[2] == "releases" and p[3] == "download":
            f = os.path.join(root, p[0], p[1], "/".join(p[4:-1]), p[-1])
            if os.path.isfile(f): return self.send(200, open(f, "rb").read(), "application/octet-stream")
        self.send(404, b"not found", "text/plain")
    def log_message(self, *a): pass
http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
EOF
start_server() { python3 "$WORK/server.py" "$GH/releases" "$PORT" >>"$WORK/server.log" 2>&1 & SERVER=$!; for _ in $(seq 50); do curl -s -o /dev/null "http://127.0.0.1:$PORT/" && break; sleep 0.1; done; }
start_server
trap 'kill $SERVER 2>/dev/null' EXIT
export OPM_GITHUB_API="http://127.0.0.1:$PORT/api"
export OPM_GITHUB_URL="http://127.0.0.1:$PORT"
requests() { grep -vc '^/$' "$GH/releases/requests.log" 2>/dev/null || echo 0; }

# app <dir> <dependency spec>: a project printing zx.answer().
app() {
  rm -rf "$WORK/$1"; mkdir -p "$WORK/$1"; cd "$WORK/$1" || exit 1
  printf '[package]\nname = "app"\n\n[dependencies]\nzx = %s\n' "$2" > odin.toml
  cat > main.odin <<'EOF'
package app
import "core:fmt"
import zx "libs:zx"
main :: proc() {fmt.println("answer", zx.answer())}
EOF
}
DL="$OPM_GITHUB_URL/acme/zx/releases/download"

section "a versioned dependency's library"
package acme/zx v0.1.0 "$(printf '[package]\nname = "zx"\n\n[foreign.zx]\ndev = "foreign"\n%s' "$(assets)")" "$PLAT" "$OTHER"
app app '{ git = "https://github.com/acme/zx", version = "v0.1.0" }'
run "sync" "$OPM" sync
contains "reports the pin" "Locking foreign library zx v0.1.0 (2 platform(s))"
file_contains "lock pins this platform" odin.lock "{ name = \"zx\", tag = \"v0.1.0\", platform = \"$PLAT\", url = \"$DL/v0.1.0/zx-foreign-$PLAT.tar.gz\", sha256 = \"sha256-$(sha "$GH/releases/acme/zx/v0.1.0/zx-foreign-$PLAT.tar.gz")\" }"
file_contains "lock pins other platforms" odin.lock "platform = \"$OTHER\", url = \"$DL/v0.1.0/zx-foreign-$OTHER.zip\", sha256 = \"sha256-"
[ -L .opm/foreign/zx ] && ok ".opm/foreign/zx is a link" || bad ".opm/foreign/zx missing" "$(ls -la .opm 2>&1)"
[ -f .opm/foreign/zx/$PLAT/static/libzx.a ] && ok "this platform's library is installed" || bad "library missing"
[ ! -e .opm/foreign/zx/$OTHER ] && ok "other platforms are not downloaded" || bad "other platform downloaded"
[ "$(ls "$OPM_CACHE/foreign" | grep -vc '\.lock$')" = 1 ] && ok "one archive in the cache" || bad "cache" "$(ls "$OPM_CACHE/foreign")"
[ ! -w .opm/foreign/zx/$PLAT/static/libzx.a ] && ok "installed files are read-only" || bad "installed files writable"
run "env --flags" "$OPM" env --flags
contains "env passes the collection" "-collection:foreign=$WORK/app/.opm/foreign"
if [ "$LINK" = 1 ]; then
  run "run links the library" "$OPM" run
  contains "the program called it" "answer 42"
else
  skip "real link (no cc, ar or odin)"
fi

section "warm path and locked installs"
before=$(requests)
kill $SERVER; wait $SERVER 2>/dev/null
run "sync --locked --offline" "$OPM" sync --locked --offline
if [ "$LINK" = 1 ]; then run "warm build without network" "$OPM" build; fi
start_server
[ "$(requests)" = "$before" ] && ok "no requests while warm" || bad "requests made while warm"
chmod -R u+w "$OPM_CACHE/foreign"; rm -rf "$OPM_CACHE/foreign"
before=$(requests)
run "sync reinstalls from the lock" "$OPM" sync
contains "downloads again" "Downloading foreign library zx v0.1.0"
[ "$(tail -n +$((before+1)) "$GH/releases/requests.log" | grep -c '/api/')" = 0 ] && ok "no API request (lock is enough)" || bad "API used for a locked install"
chmod -R u+w "$OPM_CACHE/foreign"; rm -rf "$OPM_CACHE/foreign"
fails "--offline without the archive fails" "$OPM" sync --offline
contains "explains" "is not installed and --offline was given"

section "integrity"
cp "$GH/releases/acme/zx/v0.1.0/zx-foreign-$PLAT.tar.gz" "$WORK/good.tar.gz"
archive "$GH/releases/acme/zx/v0.1.0/zx-foreign-$PLAT.tar.gz" zx "$PLAT" "replaced"
fails "a replaced archive is refused" "$OPM" sync
contains "checksum mismatch" "checksum mismatch for foreign library zx v0.1.0"
[ ! -e .opm/foreign/zx ] || [ -f .opm/foreign/zx/$PLAT/static/libzx.a ] && ok "nothing half-installed" || bad "half-installed"
cp "$WORK/good.tar.gz" "$GH/releases/acme/zx/v0.1.0/zx-foreign-$PLAT.tar.gz"
run "the original archive installs" "$OPM" sync
cp odin.lock "$WORK/lock.bak"
python3 - odin.lock <<'EOF'
import re, sys
s = open(sys.argv[1]).read()
open(sys.argv[1], "w").write(re.sub(r"foreign = \[\n(  .*\n)*\]\n", "", s))
EOF
file_lacks "pins removed" odin.lock 'name = "zx"'
fails "--locked with an unpinned library fails" "$OPM" sync --locked
contains "explains" "does not pin foreign library \"zx\" of github.com/acme/zx (v0.1.0) and --locked was given"
run "sync pins it again" "$OPM" sync
cmp -s odin.lock "$WORK/lock.bak" && ok "the same pins" || bad "pins differ" "$(diff "$WORK/lock.bak" odin.lock)"

section "releases without digests"
package acme/zx v0.1.1 "$(printf '[package]\nname = "zx"\n\n[foreign.zx]\n%s' "$(assets)")" "$PLAT" "$OTHER"
touch "$GH/releases/acme/zx/v0.1.1/.nodigest"
app nodigest '{ git = "https://github.com/acme/zx", version = "v0.1.1" }'
run "sync" "$OPM" sync
contains "warns" "the release publishes no checksum for $DL/v0.1.1/zx-foreign-$PLAT.tar.gz"
file_contains "this platform is pinned by its download" odin.lock "platform = \"$PLAT\", url = \"$DL/v0.1.1/zx-foreign-$PLAT.tar.gz\", sha256 = \"sha256-$(sha "$GH/releases/acme/zx/v0.1.1/zx-foreign-$PLAT.tar.gz")\""
file_contains "others stay unpinned" odin.lock "platform = \"$OTHER\", url = \"$DL/v0.1.1/zx-foreign-$OTHER.zip\" }"

section "errors"
package acme/zx v0.2.0 "$(printf '[package]\nname = "zx"\n\n[foreign.zx]\nassets = { %s = "zx-foreign-%s.zip" }' "$OTHER" "$OTHER")" "$OTHER"
app noplat '{ git = "https://github.com/acme/zx", version = "v0.2.0" }'
fails "a platform without an archive fails" "$OPM" sync
contains "names the platforms that exist" "foreign library \"zx\" of github.com/acme/zx has no release archive for $PLAT (it has: $OTHER)"
package acme/zx v0.3.0 "$(printf '[package]\nname = "zx"\n\n[foreign.zx]\n%s' "$(assets)")" "$OTHER"
app noasset '{ git = "https://github.com/acme/zx", version = "v0.3.0" }'
fails "a declared asset missing from the release fails" "$OPM" sync
contains "explains" "release v0.3.0 of github.com/acme/zx has no asset zx-foreign-$PLAT.tar.gz"
app branch '{ git = "https://github.com/acme/zx", branch = "main" }'
fails "a branch dependency with a versioned tag fails" "$OPM" sync
contains "explains" "is not depended on by version"
contains "suggests a version or a link" "depend on a version of github.com/acme/zx, or \`opm link\`"
# An archive escaping its folder.
package acme/zx v0.4.0 "$(printf '[package]\nname = "zx"\n\n[foreign.zx]\n%s' "$(assets)")" "$OTHER"
python3 - "$GH/releases/acme/zx/v0.4.0/zx-foreign-$PLAT.tar.gz" <<'EOF'
import io, sys, tarfile
with tarfile.open(sys.argv[1], "w:gz") as t:
    for name in ("zx/ok.txt", "../escaped.txt"):
        info = tarfile.TarInfo(name); data = b"x"; info.size = len(data); t.addfile(info, io.BytesIO(data))
EOF
app unsafe '{ git = "https://github.com/acme/zx", version = "v0.4.0" }'
fails "an unsafe archive is refused" "$OPM" sync
contains "explains" "refusing unsafe archive entry \"../escaped.txt\""
[ ! -e "$OPM_CACHE/escaped.txt" ] && [ ! -e "$OPM_CACHE/tmp/escaped.txt" ] && ok "nothing written outside" || bad "escaped"
package acme/zx v0.5.0 "$(printf '[package]\nname = "zx"\n\n[foreign.zx]\n%s' "$(assets)")" "$OTHER"
archive "$GH/releases/acme/zx/v0.5.0/zx-foreign-$PLAT.tar.gz" other "$PLAT"
app wrongname '{ git = "https://github.com/acme/zx", version = "v0.5.0" }'
fails "an archive without the library's folder is refused" "$OPM" sync
contains "explains" "zx-foreign-$PLAT.tar.gz has no zx/ folder at its root"

section "local packages use their dev folder"
rm -rf "$WORK/local"; mkdir -p "$WORK/local/zx/foreign/zx/$PLAT/static" "$WORK/devapp"
cp "$GH/git/acme/zx/zx.odin" "$WORK/local/zx/"
cp "$WORK/lib/libzx.a" "$WORK/local/zx/foreign/zx/$PLAT/static/"
printf '[package]\nname = "zx"\n\n[foreign.zx]\ndev = "foreign"\n%s\n' "$(assets)" > "$WORK/local/zx/odin.toml"
app devapp '{ path = "../local/zx" }'
before=$(requests)
run "a path dependency's library" "$OPM" sync
[ "$(cd .opm/foreign/zx && pwd -P)" = "$WORK/local/zx/foreign/zx" ] && ok "links the dev folder" || bad "dev link" "$(ls -la .opm/foreign)"
file_lacks "nothing pinned for a local package" odin.lock 'foreign = ['
[ "$(requests)" = "$before" ] && ok "no release lookup" || bad "a local package looked up a release"
if [ "$LINK" = 1 ]; then run "run links the dev library" "$OPM" run; contains "the program called it" "answer 42"; fi
rm -rf "$WORK/rootlib"; mkdir -p "$WORK/rootlib/native/mine"; cd "$WORK/rootlib"
printf '[package]\nname = "rootlib"\n\n[foreign.mine]\ndev = "native"\n' > odin.toml
echo 'package rootlib' > main.odin
run "the root package's own library" "$OPM" sync
[ "$(cd .opm/foreign/mine && pwd -P)" = "$WORK/rootlib/native/mine" ] && ok "links the root's dev folder" || bad "root dev link"
rm -rf native
run "a dev folder not built yet only warns" "$OPM" sync
contains "warns" "foreign library \"mine\" of local/rootlib is not built"
[ ! -e .opm/foreign ] && ok ".opm/foreign is gone with nothing in it" || bad ".opm/foreign left behind"
run "env --flags" "$OPM" env --flags
if printf '%s' "$OUT" | grep -q -- '-collection:foreign='; then bad "collection passed with no library"; else ok "no foreign collection without libraries"; fi
mkdir -p native/zx
printf '[package]\nname = "rootlib"\n\n[foreign.zx]\ndev = "native"\n\n[dependencies]\nzx = { git = "https://github.com/acme/zx", version = "v0.1.0" }\n' > odin.toml
fails "a name declared twice fails" "$OPM" sync
contains "explains" "foreign library \"zx\" is declared twice"

section "gc"
cd "$WORK/app"
run "sync" "$OPM" sync
fake="$OPM_CACHE/foreign/$(printf '0%.0s' $(seq 64))"
mkdir -p "$fake/zx"
run "gc --now" "$OPM" gc --now
[ -f .opm/foreign/zx/$PLAT/static/libzx.a ] && ok "gc keeps a library in use" || bad "gc removed a library in use"
[ ! -e "$fake" ] && ok "gc removes an unused library" || bad "gc kept an unused library"
contains "reports it" "1 foreign library"

section "summary"
printf '%d passed, %d failed, %d skipped\n' "$PASS" "$FAIL" "$SKIP"
[ -z "${KEEP:-}" ] && { chmod -R u+w "$WORK" 2>/dev/null; rm -rf "$WORK"; }
[ "$FAIL" = 0 ]
