#!/bin/bash
# Installs Tinkjam Sync for Mac, or brings an older copy up to date, and opens it. Safe to run
# again. For people and agents who prefer a terminal:
#
#   curl -fsSL https://tinkjam.com/downloads/install.sh | bash
#
# It reads mac.json, checks that Tinkjam's release key signed it (the same check and keys as the
# app's ReleaseSignature.swift), downloads the zip mac.json names and checks it against the SHA-256
# signed there, puts the app in /Applications (or ~/Applications when /Applications is not
# writable), quits a running copy first and opens the new one. The app then sets up and runs
# Tinkjam Sync itself, and replaces an older `npx … --install` setup. Needs no sudo, no Node.js
# and no Xcode.
#
#   install.sh --dev                     reads mac.json from $TINKJAM_DOWNLOAD_BASE; still verified
#   install.sh --verify-only <mac.json> [zip]   only checks a manifest (and a zip against it)
set -euo pipefail

default_base="https://tinkjam.com/downloads"
name="Tinkjam Sync.app"
bundle_id="org.trellium.tinkjam-sync-app"

say() { printf 'Tinkjam Sync: %s\n' "$*"; }
fail() { printf 'Tinkjam Sync: %s\n' "$*" >&2; exit 1; }

# Tinkjam's release keys (P-256, SPKI), by keyId: the same keys as ReleaseSignature.swift.
# The second is held back for rotation.
release_key() {
  case "$1" in
    ef314cdf2274b761) cat <<'PEM' ;;
-----BEGIN PUBLIC KEY-----
MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEOWhWhpaREXvpaUlBj0bCM9JZ0wmu
arNs1D1LCKJXKb+yrCM9kSXnUGHkEzKVj5uSerr38r8Si488l03ltzl7wg==
-----END PUBLIC KEY-----
PEM
    abba1fb4c21713ca) cat <<'PEM' ;;
-----BEGIN PUBLIC KEY-----
MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEUgGkI4A4huZQzmxgXfcRXLA3KsIB
8/5kojMQOJRjVwVA4RQjHk8lQD7KvVZclEoPdjM1oUD2fTy7cwW+1zmh3w==
-----END PUBLIC KEY-----
PEM
    *) return 1 ;;
  esac
}

# One top-level value of a JSON file; fails when it is missing. plutil reads JSON on macOS 12+.
json_field() { plutil -extract "$2" raw -o - "$1" 2>/dev/null; }

# A DER INTEGER from 32 bytes of hex: no leading zero bytes, and a 00 when the top bit is set.
der_integer() {
  local hex="$1"
  while [ "${#hex}" -gt 2 ] && [ "${hex:0:2}" = "00" ]; do hex="${hex:2}"; done
  case "${hex:0:1}" in [89abcdef]) hex="00$hex" ;; esac
  printf '02%02x%s' $((${#hex} / 2)) "$hex"
}

# Sets release_version, release_build, release_url, release_sha256 and release_minimum from a
# manifest file, only when Tinkjam's release key signed exactly those values. Uses $work.
verify_manifest() {
  local file="$1" key_id signature value field hex body
  release_version="$(json_field "$file" version || true)"
  release_build="$(json_field "$file" build || true)"
  release_url="$(json_field "$file" url || true)"
  release_sha256="$(json_field "$file" sha256 || true)"
  release_minimum="$(json_field "$file" minimumSystemVersion || true)"
  key_id="$(json_field "$file" keyId || true)"
  signature="$(json_field "$file" signature || true)"

  [ -n "$release_version" ] && [ -n "$release_url" ] && [ -n "$release_sha256" ] || { verify_problem="it is not readable"; return 1; }
  [ -n "$key_id" ] && [ -n "$signature" ] || { verify_problem="it is not signed"; return 1; }
  for value in "$release_version" "$release_build" "$release_url" "$release_sha256" "$release_minimum"; do
    case "$value" in *$'\n'* | *$'\r'*) verify_problem="it is not readable"; return 1 ;; esac
  done
  release_key "$key_id" >"$work/release-key.pem" || { verify_problem="it is signed by a key Tinkjam does not use"; return 1; }

  # The manifest holds the raw r||s (64 bytes, base64); openssl wants it as DER.
  [[ "$signature" =~ ^[A-Za-z0-9+/]{86}==$ ]] || { verify_problem="its signature is not readable"; return 1; }
  printf '%s' "$signature" | openssl base64 -d -A >"$work/signature.raw" 2>/dev/null || { verify_problem="its signature is not readable"; return 1; }
  hex="$(od -An -v -tx1 "$work/signature.raw" | tr -d ' \n')"
  [ "${#hex}" -eq 128 ] || { verify_problem="its signature is not readable"; return 1; }
  body="$(der_integer "${hex:0:64}")$(der_integer "${hex:64:64}")"
  printf '30%02x%s' $((${#body} / 2)) "$body" | xxd -r -p >"$work/signature.der"

  # The exact text the signature covers, as ReleaseSignature.canonical builds it (no final newline).
  printf 'tinkjam-release-v1\nkind=mac\nversion=%s\nbuild=%s\nurl=%s\nsha256=%s\nminimumSystemVersion=%s' \
    "$release_version" "$release_build" "$release_url" "$release_sha256" "$release_minimum" >"$work/signed.txt"
  openssl dgst -sha256 -verify "$work/release-key.pem" -signature "$work/signature.der" "$work/signed.txt" >/dev/null 2>&1 \
    || { verify_problem="its signature does not match"; return 1; }

  [[ "$release_sha256" =~ ^[0-9a-f]{64}$ ]] || { verify_problem="its checksum is not readable"; return 1; }
  return 0
}

# Fails unless the file's SHA-256 is the one the verified manifest names.
check_download() {
  local actual
  actual="$(shasum -a 256 "$1" | awk '{print $1}')"
  [ "$actual" = "$release_sha256" ] \
    || fail "the download does not match the checksum Tinkjam signed (expected $release_sha256, got $actual). Nothing was installed."
}

dev=0
case "${1:-}" in
  --verify-only)
    [ -n "${2:-}" ] || fail "usage: install.sh --verify-only <mac.json> [zip]"
    work="$(mktemp -d "${TMPDIR:-/tmp}/tinkjam-sync-verify.XXXXXX")"
    trap 'rm -rf "$work"' EXIT
    verify_manifest "$2" || fail "$2 is not a release Tinkjam signed: $verify_problem."
    [ -z "${3:-}" ] || check_download "$3"
    say "$2 is signed by Tinkjam (version $release_version, build $release_build)${3:+, and $3 matches it}."
    exit 0
    ;;
  --dev) dev=1 ;;
  "") ;;
  *) fail "unknown option: $1" ;;
esac

[ "$(uname -s)" = "Darwin" ] || fail "this installer is for macOS. For Windows and Linux, download Tinkjam Sync from https://tinkjam.com/download"
arch="$(uname -m)"
case "$arch" in
  arm64 | x86_64) ;;
  *) fail "unsupported processor: $arch" ;;
esac
major="$(sw_vers -productVersion | cut -d. -f1)"
[ "$major" -ge 13 ] || fail "needs macOS 13 or newer; this Mac has $(sw_vers -productVersion)."

base="$default_base"
if [ "$dev" = 1 ]; then
  base="${TINKJAM_DOWNLOAD_BASE:-$default_base}"
  say "development mode: reading mac.json from $base (its signature is still checked)"
elif [ -n "${TINKJAM_DOWNLOAD_BASE:-}" ]; then
  say "ignoring TINKJAM_DOWNLOAD_BASE (it is only used with --dev)"
fi

if [ -w /Applications ]; then dir=/Applications; else dir="$HOME/Applications"; mkdir -p "$dir"; fi
dest="$dir/$name"

work="$(mktemp -d "${TMPDIR:-/tmp}/tinkjam-sync-install.XXXXXX")"
trap 'rm -rf "$work"' EXIT

curl -fsSL --retry 3 -o "$work/mac.json" "$base/mac.json" || fail "could not download $base/mac.json"
verify_manifest "$work/mac.json" || fail "the release information at $base/mac.json is not signed by Tinkjam ($verify_problem). Nothing was installed."

say "downloading version $release_version for $arch"
curl -fsSL --retry 3 -o "$work/app.zip" "$release_url" || fail "could not download $release_url"
check_download "$work/app.zip"

ditto -x -k "$work/app.zip" "$work/unpacked"
new="$work/unpacked/$name"
[ "$(defaults read "$new/Contents/Info.plist" CFBundleIdentifier 2>/dev/null)" = "$bundle_id" ] || fail "the download is not Tinkjam Sync. Nothing was installed."
codesign --verify --deep --strict "$new" 2>/dev/null || fail "the app's signature is broken. Nothing was installed."
# Once the app has a Developer ID, also require Tinkjam's team here (codesign -dv: TeamIdentifier).
new_version="$(defaults read "$new/Contents/Info.plist" CFBundleShortVersionString) ($(defaults read "$new/Contents/Info.plist" CFBundleVersion))"

version_of() { [ -d "$1" ] && echo "$(defaults read "$1/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null) ($(defaults read "$1/Contents/Info.plist" CFBundleVersion 2>/dev/null))"; }

# Running copies of this app only: the process whose executable is inside a Tinkjam Sync.app.
running_pids() {
  for pid in $(pgrep -x TinkjamSync 2>/dev/null || true); do
    case "$(ps -o comm= -p "$pid" 2>/dev/null)" in
      *"/Tinkjam Sync.app/Contents/MacOS/TinkjamSync") echo "$pid" ;;
    esac
  done
}

quit_running() {
  local pids
  pids="$(running_pids)"
  [ -n "$pids" ] || return 0
  say "quitting the running copy so it can be replaced (it stops Sync first)"
  # SIGTERM is the app's own Quit: it stops Tinkjam Sync and its helper, then exits.
  kill -TERM $pids 2>/dev/null || true
  for _ in $(seq 1 60); do
    [ -z "$(running_pids)" ] && return 0
    sleep 0.5
  done
  fail "the running Tinkjam Sync did not quit. Quit it from its menu bar icon and run this again."
}

current="$(version_of "$dest" || true)"
if [ "$current" = "$new_version" ]; then
  say "version $new_version is already installed in $dir"
else
  quit_running
  # One copy only: an older one in the other Applications folder goes too.
  for other in "/Applications/$name" "$HOME/Applications/$name"; do
    if [ "$other" != "$dest" ] && [ -d "$other" ] && [ "$(defaults read "$other/Contents/Info.plist" CFBundleIdentifier 2>/dev/null)" = "$bundle_id" ]; then
      rm -rf "$other" && say "removed the older copy in $(dirname "$other")"
    fi
  done
  rm -rf "$dest.installing"
  ditto "$new" "$dest.installing"
  rm -rf "$dest"
  mv "$dest.installing" "$dest"
  say "installed version $new_version in $dir${current:+ (was $current)}"
fi

open "$dest"
say "opened. Look for its icon in the menu bar; if this Mac is not connected yet, approve it in the browser page that opens."
