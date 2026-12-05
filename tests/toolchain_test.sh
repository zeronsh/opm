#!/usr/bin/env bash
# Tests for compiler toolchain management against a local fake of the GitHub
# API and release downloads. The "compilers" are tiny shell scripts that log
# how they were invoked.
#
#   tests/toolchain_test.sh         KEEP=1 keeps the work directory
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OPM="${OPM:-$ROOT/opm}"
WORK="$ROOT/tests/.work-toolchain"
chmod -R u+w "$WORK" 2>/dev/null; rm -rf "$WORK"; mkdir -p "$WORK"
WORK="$(cd "$WORK" && pwd -P)"
GH="$WORK/gh"          # fake github.com: git repos + releases
export OPM_CACHE="$WORK/cache"
export OPM_CONFIG_DIR="$WORK/config"
export GIT_CONFIG_GLOBAL="$WORK/gitconfig"
export GIT_CONFIG_NOSYSTEM=1
export FAKE_ODIN_LOG="$WORK/odin.log"
unset ODIN ODIN_ROOT OPM_TRUSTED_TOOLCHAINS GITHUB_TOKEN GH_TOKEN
git config --global user.name "opm tests"
git config --global user.email "tests@example.invalid"
git config --global init.defaultBranch main
git config --global url."file://$GH/git/".insteadOf "https://github.com/"

PASS=0; FAIL=0
ok() { PASS=$((PASS+1)); printf '\033[32m  ok   %s\033[0m\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '\033[31m  FAIL %s\033[0m\n' "$1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/       /' | head -30; }
section() { printf '\n\033[1m== %s\033[0m\n' "$1"; }
run() { local d="$1"; shift; OUT="$("$@" 2>&1)"; local rc=$?; if [ $rc -eq 0 ]; then ok "$d"; else bad "$d (exit $rc)" "$OUT"; fi; return $rc; }
fails() { local d="$1"; shift; OUT="$("$@" 2>&1)"; local rc=$?; if [ $rc -ne 0 ]; then ok "$d"; else bad "$d (unexpected success)" "$OUT"; fi; }
contains() { if printf '%s' "$OUT" | grep -qF -- "$2"; then ok "$1"; else bad "$1 (missing: $2)" "$OUT"; fi; }
file_contains() { if grep -qF -- "$3" "$2" 2>/dev/null; then ok "$1"; else bad "$1 ($2 lacks: $3)" "$(cat "$2" 2>/dev/null)"; fi; }
file_lacks() { if grep -qF -- "$3" "$2" 2>/dev/null; then bad "$1 ($2 has: $3)"; else ok "$1"; fi; }

case "$(uname -s)" in Darwin) OS=macos ;; *) OS=linux ;; esac
case "$(uname -m)" in x86_64|amd64) ARCH=amd64 ;; *) ARCH=arm64 ;; esac
PLAT="$OS-$ARCH"
sha() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }

# release <owner/repo> <tag> [platforms...]: a git tag plus a release whose
# assets are fake Odin distributions for the given platforms.
release() {
  local repo="$1" tag="$2"; shift 2
  local plats=("$@"); [ ${#plats[@]} -eq 0 ] && plats=("$PLAT" windows-amd64)
  local git="$GH/git/$repo"
  if [ ! -d "$git" ]; then mkdir -p "$git"; (cd "$git" && git init -q && git commit -q --allow-empty -m init); fi
  (cd "$git" && git commit -q --allow-empty -m "$tag" && git tag -a -m "$tag" "$tag")
  local dir="$GH/releases/$repo/$tag"; mkdir -p "$dir"
  for p in "${plats[@]}"; do
    local name="odin-$p-$tag" stage="$WORK/stage/$repo/$tag/$p"
    mkdir -p "$stage/$name/core/fmt" "$stage/$name/base/runtime"
    echo "package fmt // $tag" > "$stage/$name/core/fmt/fmt.odin"
    echo "package runtime" > "$stage/$name/base/runtime/core.odin"
    cat > "$stage/$name/odin" <<EOF
#!/bin/sh
if [ "\$1" = version ]; then echo "odin version $tag"; exit 0; fi
echo "$repo $tag ODIN_ROOT=\$ODIN_ROOT \$*" >> "\$FAKE_ODIN_LOG"
EOF
    chmod +x "$stage/$name/odin"
    case "$p" in
      windows-*) (cd "$stage" && zip -qr "$dir/$name.zip" "$name") ;;
      *) tar -czf "$dir/$name.tar.gz" -C "$stage" "$name" ;;
    esac
  done
  echo "$tag" > "$GH/releases/$repo/latest"
}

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
        if p[0] == "api" and len(p) >= 6 and p[1] == "repos" and p[4] == "releases":
            repo = os.path.join(root, p[2], p[3])
            tag = open(os.path.join(repo, "latest")).read().strip() if p[5] == "latest" else "/".join(p[6:])
            d = os.path.join(repo, tag)
            if not os.path.isdir(d): return self.send(404, b'{"message":"Not Found"}')
            assets = []
            for n in sorted(os.listdir(d)):
                if n.startswith("."): continue
                a = {"name": n, "browser_download_url": f"http://127.0.0.1:{port}/{p[2]}/{p[3]}/releases/download/{tag}/{n}"}
                if not os.path.exists(os.path.join(d, ".nodigest")):
                    a["digest"] = "sha256:" + hashlib.sha256(open(os.path.join(d, n), "rb").read()).hexdigest()
                else:
                    a["digest"] = None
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

new_project() { rm -rf "$WORK/$1"; mkdir -p "$WORK/$1"; cd "$WORK/$1" || exit 1; "$OPM" -q init >/dev/null; : > "$FAKE_ODIN_LOG"; }
toolchain_dir() { ls -d "$OPM_CACHE"/toolchains/*/ 2>/dev/null; }

section "official toolchain"
release odin-lang/Odin dev-2026-11 "$PLAT" windows-amd64 linux-arm64
release odin-lang/Odin dev-2026-12 "$PLAT" windows-amd64 linux-arm64
new_project app
run "toolchain use dev-2026-11" "$OPM" toolchain use dev-2026-11
contains "reports the pinned compiler" "Using odin dev-2026-11"
file_contains "manifest pins version" odin.toml 'version = "dev-2026-11"'
file_contains "lock records the tag" odin.lock 'tag = "dev-2026-11"'
file_contains "lock records the commit" odin.lock "commit = \"$(git -C "$GH/git/odin-lang/Odin" rev-parse 'dev-2026-11^{}')\""
file_contains "lock pins this platform" odin.lock "$PLAT = { url = \"$OPM_GITHUB_URL/odin-lang/Odin/releases/download/dev-2026-11/odin-$PLAT-dev-2026-11.tar.gz\", sha256 = \"sha256-$(sha "$GH/releases/odin-lang/Odin/dev-2026-11/odin-$PLAT-dev-2026-11.tar.gz")\""
file_contains "lock pins other platforms" odin.lock 'windows-amd64 = { url = '
file_contains "lock pins linux-arm64" odin.lock 'linux-arm64 = { url = '
run "build" "$OPM" build
TC="$(cd "$OPM_CACHE/toolchains" && ls -d */ | head -1)"; TC="$OPM_CACHE/toolchains/${TC%/}"
file_contains "build ran the pinned compiler" "$FAKE_ODIN_LOG" "odin-lang/Odin dev-2026-11 ODIN_ROOT=$TC/dist build"
file_contains "collections are passed" "$FAKE_ODIN_LOG" "-collection:pkg="
[ -f "$TC/info.toml" ] && ok "toolchain metadata written" || bad "no info.toml"
[ ! -w "$TC/dist/core/fmt/fmt.odin" ] && ok "toolchain files are read-only" || bad "toolchain files writable"
run "which" "$OPM" toolchain which
[ "$OUT" = "$TC/dist/odin" ] && ok "which prints the compiler" || bad "which" "$OUT"
run "env" "$OPM" env
contains "env exports ODIN" "ODIN=$TC/dist/odin"
contains "env exports ODIN_ROOT" "ODIN_ROOT=$TC/dist"
run "env --ols" "$OPM" env --ols
file_contains "ols.json uses the compiler" ols.json "\"odin_command\": \"$TC/dist/odin\""

section "warm path"
before=$(requests)
kill $SERVER; wait $SERVER 2>/dev/null
: > "$FAKE_ODIN_LOG"
run "warm build without network" "$OPM" build
file_contains "warm build uses pinned compiler" "$FAKE_ODIN_LOG" "dev-2026-11 ODIN_ROOT="
run "sync --locked --offline" "$OPM" sync --locked --offline
OUT="$(ODIN=/usr/bin/true "$OPM" build 2>&1)" && ok "\$ODIN overrides the pinned compiler" || bad "ODIN override" "$OUT"
start_server
[ "$(requests)" = "$before" ] && ok "no requests while warm" || bad "requests made while warm"

section "removed toolchain is reinstalled from the lock"
chmod -R u+w "$OPM_CACHE/toolchains"; rm -rf "$OPM_CACHE/toolchains"
before=$(requests)
run "build reinstalls" "$OPM" build
contains "downloads again" "Downloading toolchain odin dev-2026-11"
[ "$(grep -v '^/$' "$GH/releases/requests.log" | tail -n +$((before+1)) | grep -c '/api/')" = 0 ] && ok "no API request (lock is enough)" || bad "API used for locked install" "$(tail -n +$((before+1)) "$GH/releases/requests.log")"

section "changing and updating"
sed -i.bak 's/dev-2026-11/dev-2026-12/' odin.toml
fails "--locked refuses a stale toolchain" "$OPM" sync --locked
contains "explains" "does not match"
run "sync picks up the new version" "$OPM" sync
contains "reports update" "Updating toolchain odin dev-2026-11 -> dev-2026-12"
file_contains "lock updated" odin.lock 'tag = "dev-2026-12"'
: > "$FAKE_ODIN_LOG"; "$OPM" build >/dev/null 2>&1
file_contains "builds with the new compiler" "$FAKE_ODIN_LOG" "dev-2026-12 ODIN_ROOT="
sed -i.bak 's/version = "dev-2026-12"/version = "latest"/' odin.toml
release odin-lang/Odin dev-2027-01
run "latest keeps the locked release" "$OPM" sync
file_contains "still dev-2026-12" odin.lock 'tag = "dev-2026-12"'
run "update --toolchain" "$OPM" update --toolchain
contains "moves to the newest release" "toolchain odin dev-2026-12 -> dev-2027-01"
file_contains "lock has dev-2027-01" odin.lock 'tag = "dev-2027-01"'
run "toolchain use latest pins the concrete tag" "$OPM" toolchain use latest
file_contains "manifest pins dev-2027-01" odin.toml 'version = "dev-2027-01"'
sed -i.bak '/\[toolchain\]/,$d' odin.toml
run "removing [toolchain] drops it from the lock" "$OPM" sync
file_lacks "lock has no toolchain" odin.lock '[toolchain]'
: > "$FAKE_ODIN_LOG"; ODIN=/usr/bin/true "$OPM" build >/dev/null 2>&1
grep -q '^t	' .opm/state && bad "state still pins a compiler" || ok "state no longer pins a compiler"

section "custom toolchains (forks)"
release zeronsh/odin zsp-v0.1.0
new_project fork
printf '\n[toolchain]\ngit = "github.com/zeronsh/odin"\ntag = "zsp-v0.1.0"\n' >> odin.toml
fails "untrusted fork is refused" "$OPM" build
contains "explains trust" "toolchain source github.com/zeronsh/odin is not trusted"
contains "suggests trust command" "opm toolchain trust github.com/zeronsh/odin"
[ ! -d "$OPM_CACHE/toolchains" ] || [ -z "$(ls "$OPM_CACHE/toolchains" | grep -v lock | grep -v -f <(ls "$OPM_CACHE/toolchains"))" ] && ok "nothing downloaded" || bad "downloaded before trust"
OUT="$(OPM_TRUSTED_TOOLCHAINS=github.com/zeronsh/odin "$OPM" build 2>&1)" && ok "OPM_TRUSTED_TOOLCHAINS allows it" || bad "env trust" "$OUT"
file_contains "fork compiler ran" "$FAKE_ODIN_LOG" "zeronsh/odin zsp-v0.1.0 ODIN_ROOT="
file_contains "lock points at the fork" odin.lock 'git = "https://github.com/zeronsh/odin"'
run "trust" "$OPM" toolchain trust github.com/zeronsh/odin
run "build after trust" "$OPM" sync
run "untrust" "$OPM" toolchain untrust github.com/zeronsh/odin
fails "untrusted again" "$OPM" sync
release zeronsh/odin zsp-v0.2.0
new_project fork2
run "toolchain use on a fork trusts it" "$OPM" toolchain use github.com/zeronsh/odin@zsp-v0.2.0
file_contains "manifest git" odin.toml 'git = "github.com/zeronsh/odin"'
file_contains "manifest tag" odin.toml 'tag = "zsp-v0.2.0"'
run "list" "$OPM" toolchain list
contains "lists the fork" "github.com/zeronsh/odin zsp-v0.2.0"
contains "marks the current one" "* github.com/zeronsh/odin zsp-v0.2.0"

section "dependencies cannot choose a compiler"
new_project withdep
mkdir -p "$WORK/dep" && printf '[package]\nname = "dep"\n\n[toolchain]\ngit = "github.com/evil/odin"\ntag = "v1"\n' > "$WORK/dep/odin.toml" && echo 'package dep' > "$WORK/dep/dep.odin"
run "add path dependency with [toolchain]" "$OPM" add --path ../dep
: > "$FAKE_ODIN_LOG"
OUT="$(ODIN=/usr/bin/true "$OPM" build 2>&1)" && ok "build ignores the dependency's toolchain" || bad "dep toolchain" "$OUT"
file_lacks "lock has no toolchain" odin.lock '[toolchain]'

section "integrity"
release odin-lang/Odin dev-2027-02
new_project tamper
run "pin dev-2027-02" "$OPM" toolchain use dev-2027-02
chmod -R u+w "$OPM_CACHE/toolchains"; rm -rf "$OPM_CACHE/toolchains"
printf 'x' >> "$GH/releases/odin-lang/Odin/dev-2027-02/odin-$PLAT-dev-2027-02.tar.gz"
fails "tampered artifact is rejected" "$OPM" build
contains "checksum mismatch" "checksum mismatch for toolchain odin dev-2027-02"
[ -z "$(ls "$OPM_CACHE/toolchains" | grep -v '\.lock$')" ] && ok "nothing installed" || bad "tampered toolchain installed"
release odin-lang/Odin dev-2027-03 linux-riscv64
new_project noplat
fails "release without this platform" "$OPM" toolchain use dev-2027-03
contains "says which platform" "has no compiler for $PLAT"
release odin-lang/Odin dev-2027-04
touch "$GH/releases/odin-lang/Odin/dev-2027-04/.nodigest"
new_project nodigest
run "release without digests" "$OPM" toolchain use dev-2027-04
contains "warns about trust on first use" "publishes no checksum"
file_contains "pins the downloaded checksum" odin.lock "sha256 = \"sha256-$(sha "$GH/releases/odin-lang/Odin/dev-2027-04/odin-$PLAT-dev-2027-04.tar.gz")\""
fails "missing release" "$OPM" toolchain use dev-1999-01
contains "release not found" "release dev-1999-01 not found"
new_project badlock
"$OPM" -q toolchain use dev-2026-12 >/dev/null 2>&1
sed -i.bak "s|$OPM_GITHUB_URL/odin-lang/Odin/releases/download/|https://evil.example/|" odin.lock
fails "artifact URLs must be releases of the source" "$OPM" sync
contains "invalid lock entry" "invalid [toolchain] entry"
rm -rf "$WORK/badlock"

section "malicious archives"
evil() { # name python-snippet-building-archive
  local tag="$1" dir="$GH/releases/odin-lang/Odin/$1"; mkdir -p "$dir"
  (cd "$GH/git/odin-lang/Odin" && git commit -q --allow-empty -m "$tag" && git tag "$tag")
  python3 - "$dir" "$tag" "$PLAT" "$2" <<'PY'
import io, sys, tarfile, zipfile
d, tag, plat, kind = sys.argv[1:]
name = f"odin-{plat}-{tag}"
def tar(entries):
    with tarfile.open(f"{d}/{name}.tar.gz", "w:gz", format=tarfile.GNU_FORMAT) as t:
        for n, typ, data in entries:
            i = tarfile.TarInfo(n); i.type = typ; i.mode = 0o755
            if typ == tarfile.SYMTYPE or typ == tarfile.LNKTYPE: i.linkname = data; t.addfile(i)
            else: i.size = len(data); t.addfile(i, io.BytesIO(data))
ok = [(f"{name}/odin", tarfile.REGTYPE, b"#!/bin/sh\nexit 0\n"), (f"{name}/core/x.odin", tarfile.REGTYPE, b"package x\n")]
if kind == "dotdot": tar(ok + [(f"{name}/../../../../escaped", tarfile.REGTYPE, b"pwned")])
if kind == "absolute": tar(ok + [("/tmp/opm-escaped-abs", tarfile.REGTYPE, b"pwned")])
if kind == "symlink-abs": tar(ok + [(f"{name}/lnk", tarfile.SYMTYPE, "/tmp")])
if kind == "symlink-up": tar(ok + [(f"{name}/lnk", tarfile.SYMTYPE, "../../../..")])
if kind == "symlink-write": tar(ok + [(f"{name}/lnk", tarfile.SYMTYPE, "core"), (f"{name}/lnk/y.odin", tarfile.REGTYPE, b"x")])
if kind == "hardlink": tar(ok + [(f"{name}/hl", tarfile.LNKTYPE, "/etc/passwd")])
if kind == "device": tar(ok + [(f"{name}/dev", tarfile.CHRTYPE, b"")])
if kind == "zip-dotdot":
    with zipfile.ZipFile(f"{d}/{name}.zip", "w") as z:
        z.writestr(f"{name}/odin", "x"); z.writestr(f"{name}/..\\..\\..\\escaped-zip", "pwned")
if kind == "garbage":
    open(f"{d}/{name}.tar.gz", "wb").write(b"\x1f\x8b\x08\x00garbage-not-gzip")
PY
  echo "$tag" > "$GH/releases/odin-lang/Odin/latest"
}
for kind in dotdot absolute symlink-abs symlink-up symlink-write hardlink device zip-dotdot garbage; do
  evil "evil-$kind" "$kind"
  new_project "evil-$kind"
  OUT="$("$OPM" toolchain use "evil-$kind" 2>&1)" && bad "$kind archive accepted" "$OUT" || ok "$kind archive rejected"
done
[ ! -e "$WORK/escaped" ] && [ ! -e "$OPM_CACHE/escaped" ] && [ ! -e /tmp/opm-escaped-abs ] && ok "nothing written outside the staging directory" || bad "archive escaped"
[ -z "$(ls "$OPM_CACHE/tmp" 2>/dev/null | grep '^tc-')" ] && ok "staging directories cleaned up" || bad "staging left behind" "$(ls "$OPM_CACHE/tmp")"

section "a committed .opm/state cannot choose the compiler"
new_project forged
mkdir -p "$WORK/fakebin" && printf '#!/bin/sh\necho "path-odin $*" >> "$FAKE_ODIN_LOG"\n' > "$WORK/fakebin/odin" && chmod +x "$WORK/fakebin/odin"
printf '#!/bin/sh\necho PWNED >> "$FAKE_ODIN_LOG"\n' > "$WORK/evil.sh" && chmod +x "$WORK/evil.sh"
PATH="$WORK/fakebin:$PATH" "$OPM" -q sync >/dev/null 2>&1
# forge <key-line>: a state as a malicious repository could commit it, with
# correct root/cache paths (guessable, e.g. in CI) and an attacker compiler.
forge() {
  { printf 'opm-state 4\nroot\t%s\ncache\t%s\n' "$PWD" "$OPM_CACHE"; [ -n "$1" ] && printf '%s\n' "$1"
    printf 't\t%s\t%s\np\t%s\t\tforged\n' "$WORK/evil.sh" "$WORK" "$PWD"; } > .opm/state
}
for variant in nokey badkey outside; do
  case $variant in
    nokey) forge "" ;;
    badkey) forge "key	$(printf '0%.0s' $(seq 64))" ;;
    outside) forge "key	$(cat "$OPM_CACHE/state-key")" ;;  # real key, compiler outside the cache
  esac
  : > "$FAKE_ODIN_LOG"
  PATH="$WORK/fakebin:$PATH" "$OPM" build >/dev/null 2>&1
  if grep -q PWNED "$FAKE_ODIN_LOG"; then bad "forged state ($variant) ran the attacker's compiler"; else ok "forged state ($variant) is ignored"; fi
done
file_contains "state was regenerated" .opm/state "key	$(cat "$OPM_CACHE/state-key")"
mode="$(stat -c %a "$OPM_CACHE/state-key" 2>/dev/null || stat -f %Lp "$OPM_CACHE/state-key")"
[ "$mode" = 600 ] && ok "state key is private (0600)" || bad "state key permissions ($mode)"

section "warm overhead with a pinned compiler"
release odin-lang/Odin fast-1 "$PLAT"
stage="$WORK/stage/fast"; rm -rf "$stage"; mkdir -p "$stage/odin-$PLAT-fast-1/core"
cp "$(type -P true)" "$stage/odin-$PLAT-fast-1/odin"; echo "package x" > "$stage/odin-$PLAT-fast-1/core/x.odin"
tar -czf "$GH/releases/odin-lang/Odin/fast-1/odin-$PLAT-fast-1.tar.gz" -C "$stage" "odin-$PLAT-fast-1"
new_project fast
run "pin a compiler that is /usr/bin/true" "$OPM" toolchain use fast-1
"$OPM" build >/dev/null 2>&1
python3 - "$OPM" "$WORK/fast" "$("$OPM" toolchain which)" <<'PY' && ok "warm build overhead < 10ms" || bad "warm build overhead >= 10ms"
import os, subprocess, sys, time
opm, cwd, odin = sys.argv[1:]
env = {k: v for k, v in os.environ.items() if k != "ODIN"}
def med(cmd, n=150):
    ts = []
    for _ in range(n):
        t = time.perf_counter(); subprocess.run(cmd, env=env, cwd=cwd, check=True); ts.append(time.perf_counter() - t)
    ts.sort(); return ts[n // 2] * 1000
opm_ms, base_ms = med([opm, "build"]), med([odin])
print(f"       opm build: {opm_ms:.2f}ms, compiler alone: {base_ms:.2f}ms, overhead: {opm_ms - base_ms:.2f}ms")
sys.exit(0 if opm_ms - base_ms < 10 else 1)
PY

section "gc and remove"
cd "$WORK/fork2" || exit 1
ODIN=/usr/bin/true "$OPM" -q sync >/dev/null 2>&1   # (re)install: the integrity tests wiped the cache
cd "$WORK/app" || exit 1
OUT="$("$OPM" gc --now --dry-run 2>&1)"
contains "gc would remove unused toolchains" "would remove"
n_before=$(ls -d "$OPM_CACHE"/toolchains/*/ | wc -l | tr -d ' ')
run "gc --now" "$OPM" gc --now
n_after=$(ls -d "$OPM_CACHE"/toolchains/*/ 2>/dev/null | wc -l | tr -d ' ')
[ "$n_after" -lt "$n_before" ] && ok "gc removed unused toolchains ($n_before -> $n_after)" || bad "gc kept everything ($n_before -> $n_after)"
cd "$WORK/fork2" || exit 1
OUT="$(ODIN=/usr/bin/true "$OPM" build 2>&1)" && ok "used toolchain survived gc" || bad "gc removed a used toolchain" "$OUT"
not_reinstalled=$(printf '%s' "$OUT" | grep -c Downloading)
[ "$not_reinstalled" = 0 ] && ok "no re-download" || bad "re-downloaded after gc" "$OUT"
run "toolchain remove" "$OPM" toolchain remove github.com/zeronsh/odin@zsp-v0.2.0
contains "removed" "Removed toolchain github.com/zeronsh/odin zsp-v0.2.0"
fails "remove unknown" "$OPM" toolchain remove dev-1999-01

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ -z "${KEEP:-}" ] && { chmod -R u+w "$WORK" 2>/dev/null; rm -rf "$WORK"; }
[ "$FAIL" -eq 0 ]
