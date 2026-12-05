#!/usr/bin/env bash
# Tests install.sh and `opm upgrade` against a local server that mimics the
# GitHub releases URL layout (/latest redirect, /download/<tag>/<asset>).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$ROOT/tests/.work-install"
rm -rf "$WORK"; mkdir -p "$WORK/releases/download" "$WORK/home"
PASS=0; FAIL=0
ok() { PASS=$((PASS+1)); printf '\033[32m  ok   %s\033[0m\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '\033[31m  FAIL %s\033[0m\n' "$1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/       /'; }

case "$(uname -s)" in Darwin) os=macos ;; *) os=linux ;; esac
case "$(uname -m)" in x86_64|amd64) arch=amd64 ;; *) arch=arm64 ;; esac
asset="opm-$os-$arch"
sha() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }

release() { # tag
  mkdir -p "$WORK/releases/download/$1"
  odin build "$ROOT/src" -out:"$WORK/releases/download/$1/$asset" -define:OPM_VERSION="$1" || exit 1
  (cd "$WORK/releases/download/$1" && printf '%s  %s\n' "$(sha "$asset")" "$asset" > checksums.txt)
  echo "$1" > "$WORK/latest"
}

PORT=$((20000 + RANDOM % 20000))
python3 - "$WORK" "$PORT" >"$WORK/server.log" 2>&1 <<'EOF' &
import http.server, os, sys
root, port = sys.argv[1], int(sys.argv[2])
class H(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *a, **k): super().__init__(*a, directory=root, **k)
    def redirect_latest(self):
        tag = open(os.path.join(root, "latest")).read().strip()
        self.send_response(302); self.send_header("Location", f"/releases/tag/{tag}"); self.end_headers()
    def do_HEAD(self):
        if self.path == "/releases/latest": return self.redirect_latest()
        if self.path.startswith("/releases/tag/"): self.send_response(200); self.end_headers(); return
        super().do_HEAD()
    def do_GET(self):
        if self.path == "/releases/latest": return self.redirect_latest()
        if self.path.startswith("/releases/tag/"): self.send_response(200); self.end_headers(); return
        super().do_GET()
http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
EOF
SERVER=$!
trap 'kill $SERVER 2>/dev/null' EXIT
export OPM_RELEASES_URL="http://127.0.0.1:$PORT/releases"
export OPM_INSTALL_DIR="$WORK/home/bin"
export HOME="$WORK/home"
for _ in $(seq 50); do curl -s -o /dev/null "$OPM_RELEASES_URL/../latest" && break; sleep 0.1; done

echo "== install.sh"
release v1.0.0
OUT="$(sh "$ROOT/install.sh" 2>&1)" && ok "fresh install" || bad "fresh install" "$OUT"
[ "$("$OPM_INSTALL_DIR/opm" --version)" = "opm v1.0.0" ] && ok "installed latest release" || bad "wrong version" "$("$OPM_INSTALL_DIR/opm" --version)"
printf '%s' "$OUT" | grep -q "not on your PATH" && ok "PATH hint shown" || bad "no PATH hint" "$OUT"

echo "== opm upgrade"
OPM="$OPM_INSTALL_DIR/opm"
OUT="$("$OPM" upgrade --check 2>&1)"; printf '%s' "$OUT" | grep -q "up to date" && ok "check: up to date" || bad "check" "$OUT"
OUT="$("$OPM" upgrade 2>&1)"; printf '%s' "$OUT" | grep -q "already installed" && ok "no-op when current" || bad "no-op" "$OUT"
release v1.1.0
OUT="$("$OPM" upgrade --check 2>&1)"; printf '%s' "$OUT" | grep -q "update available: opm v1.0.0 -> v1.1.0" && ok "check: update available" || bad "check available" "$OUT"
OUT="$("$OPM" upgrade 2>&1)" && ok "upgrade" || bad "upgrade" "$OUT"
[ "$("$OPM" --version)" = "opm v1.1.0" ] && ok "binary replaced" || bad "not replaced" "$("$OPM" --version)"
OUT="$("$OPM" upgrade v1.0.0 2>&1)" && [ "$("$OPM" --version)" = "opm v1.0.0" ] && ok "explicit version (downgrade)" || bad "explicit version" "$OUT"
ls "$OPM_INSTALL_DIR" | grep -q '\.new-\|\.sums-' && bad "temp files left behind" || ok "no temp files left"

echo "== tampering"
release v1.2.0
printf 'garbage' >> "$WORK/releases/download/v1.2.0/$asset"
OUT="$("$OPM" upgrade 2>&1)" && bad "tampered binary accepted" "$OUT" || ok "upgrade rejects checksum mismatch"
[ "$("$OPM" --version)" = "opm v1.0.0" ] && ok "existing binary untouched" || bad "binary changed"
OUT="$(sh "$ROOT/install.sh" 2>&1)" && bad "installer accepted tampered binary" || ok "installer rejects checksum mismatch"
[ "$("$OPM" --version)" = "opm v1.0.0" ] && ok "existing binary untouched by installer" || bad "binary changed by installer"

echo "== installer updates"
release v1.3.0
OUT="$(sh "$ROOT/install.sh" 2>&1)" && [ "$("$OPM" --version)" = "opm v1.3.0" ] && ok "re-running installer updates" || bad "installer update" "$OUT"
OUT="$(OPM_VERSION=1.1.0 sh "$ROOT/install.sh" 2>&1)" && [ "$("$OPM" --version)" = "opm v1.1.0" ] && ok "installer OPM_VERSION pin" || bad "installer pin" "$OUT"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
rm -rf "$WORK"
[ "$FAIL" -eq 0 ]
