#!/bin/sh
# opm installer for macOS and Linux.
#
#   curl -fsSL https://raw.githubusercontent.com/zeronsh/opm/main/install.sh | sh
#
# Environment:
#   OPM_VERSION       release to install, e.g. v0.1.0 (default: latest)
#   OPM_INSTALL_DIR   install directory (default: ~/.local/bin)
#   OPM_RELEASES_URL  releases base URL (default: https://github.com/zeronsh/opm/releases)
#
# Re-running the installer updates an existing installation; so does `opm upgrade`.
set -eu

RELEASES="${OPM_RELEASES_URL:-https://github.com/zeronsh/opm/releases}"
RELEASES="${RELEASES%/}"
INSTALL_DIR="${OPM_INSTALL_DIR:-$HOME/.local/bin}"

say() { printf '%s\n' "$*"; }
die() { printf 'opm install: %s\n' "$*" >&2; exit 1; }

case "$(uname -s)" in
  Darwin) os=macos ;;
  Linux) os=linux ;;
  MINGW*|MSYS*|CYGWIN*) die "on Windows, use: irm https://raw.githubusercontent.com/zeronsh/opm/main/install.ps1 | iex" ;;
  *) die "unsupported OS: $(uname -s) (build from source: https://github.com/zeronsh/opm)" ;;
esac
case "$(uname -m)" in
  x86_64|amd64) arch=amd64 ;;
  arm64|aarch64) arch=arm64 ;;
  *) die "unsupported architecture: $(uname -m)" ;;
esac
# Rosetta: prefer the native arm64 build on Apple silicon.
if [ "$os" = macos ] && [ "$arch" = amd64 ] && [ "$(sysctl -n sysctl.proc_translated 2>/dev/null || echo 0)" = 1 ]; then
  arch=arm64
fi
asset="opm-$os-$arch"

if command -v curl >/dev/null 2>&1; then
  fetch() { curl -fsSL --retry 2 -o "$2" "$1"; }
  final_url() { curl -fsSLI -o /dev/null -w '%{url_effective}' "$1"; }
elif command -v wget >/dev/null 2>&1; then
  fetch() { wget -q -O "$2" "$1"; }
  final_url() { wget -q -S --spider "$1" 2>&1 | sed -n 's/^ *[Ll]ocation: *//p' | tail -n 1 | tr -d '\r'; }
else
  die "curl or wget is required"
fi

version="${OPM_VERSION:-}"
if [ -z "$version" ]; then
  url="$(final_url "$RELEASES/latest")" || die "cannot reach $RELEASES"
  version="${url##*/tag/}"
  [ "$version" != "$url" ] && [ -n "$version" ] || die "no releases found at $RELEASES"
fi
case "$version" in v*) ;; *) version="v$version" ;; esac

if command -v sha256sum >/dev/null 2>&1; then sha() { sha256sum "$1" | cut -d' ' -f1; }
elif command -v shasum >/dev/null 2>&1; then sha() { shasum -a 256 "$1" | cut -d' ' -f1; }
else die "sha256sum or shasum is required to verify the download"; fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT INT TERM
say "Downloading opm $version ($asset)..."
fetch "$RELEASES/download/$version/$asset" "$tmp/opm" || die "download failed: $RELEASES/download/$version/$asset"
fetch "$RELEASES/download/$version/checksums.txt" "$tmp/checksums.txt" || die "cannot download checksums.txt"
expected="$(awk -v a="$asset" '$2 == a || $2 == "*" a { print $1 }' "$tmp/checksums.txt")"
[ -n "$expected" ] || die "$asset is not listed in checksums.txt"
actual="$(sha "$tmp/opm")"
[ "$expected" = "$actual" ] || die "checksum mismatch for $asset (expected $expected, got $actual)"
chmod 755 "$tmp/opm"
"$tmp/opm" --version >/dev/null 2>&1 || die "the downloaded binary does not run on this system"

mkdir -p "$INSTALL_DIR" || die "cannot create $INSTALL_DIR (set OPM_INSTALL_DIR)"
mv -f "$tmp/opm" "$INSTALL_DIR/opm" || die "cannot write to $INSTALL_DIR (set OPM_INSTALL_DIR or use sudo)"
say "Installed $("$INSTALL_DIR/opm" --version) to $INSTALL_DIR/opm"

case ":$PATH:" in
  *":$INSTALL_DIR:"*) ;;
  *)
    shell_rc="your shell profile"
    case "${SHELL:-}" in
      */zsh) shell_rc="~/.zshrc" ;;
      */bash) shell_rc="~/.bashrc" ;;
      */fish) shell_rc="~/.config/fish/config.fish" ;;
    esac
    say ""
    say "$INSTALL_DIR is not on your PATH. Add this line to $shell_rc:"
    case "${SHELL:-}" in
      */fish) say "  fish_add_path $INSTALL_DIR" ;;
      *) say "  export PATH=\"$INSTALL_DIR:\$PATH\"" ;;
    esac
    ;;
esac
command -v git >/dev/null 2>&1 || say "note: opm needs git on PATH to fetch dependencies."
command -v odin >/dev/null 2>&1 || say "note: opm needs the Odin compiler (https://odin-lang.org/docs/install/)."
say "Update later with: opm upgrade"
