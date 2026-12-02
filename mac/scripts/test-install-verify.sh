#!/bin/bash
# Checks install.sh's release check without installing anything: a signed mac.json passes, and
# tampered copies of it (and of its zip) are refused. Run on a Mac after building or downloading:
#
#   bash mac/scripts/test-install-verify.sh [mac.json] [Tinkjam-Sync-mac.zip]
#
# Defaults to mac/dist/. Elsewhere (Linux, Git Bash) it stands in for plutil with Node, so the
# JSON reading is only really tested on a Mac.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
install="$here/install.sh"
manifest="${1:-$here/../dist/mac.json}"
zip="${2:-$here/../dist/Tinkjam-Sync-mac.zip}"
[ -f "$manifest" ] || { echo "No signed mac.json at $manifest (download https://tinkjam.com/downloads/mac.json)" >&2; exit 2; }

work="$(mktemp -d "${TMPDIR:-/tmp}/tinkjam-verify-test.XXXXXX")"
trap 'rm -rf "$work"' EXIT

if ! command -v plutil >/dev/null; then
  command -v node >/dev/null || { echo "Needs plutil (macOS) or node" >&2; exit 2; }
  mkdir -p "$work/bin"
  # plutil -extract <key> raw -o - <file>: the value and a newline; fails when it is missing.
  cat >"$work/bin/plutil-shim.cjs" <<'JS'
const [key, file] = [process.argv[2], process.argv[3]];
const value = JSON.parse(require("fs").readFileSync(file, "utf8"))[key];
if (value === undefined || value === null || typeof value === "object") process.exit(1);
process.stdout.write(String(value) + "\n");
JS
  cat >"$work/bin/plutil" <<SH
#!/bin/bash
exec node "$work/bin/plutil-shim.cjs" "\$2" "\$6"
SH
  chmod +x "$work/bin/plutil"
  export PATH="$work/bin:$PATH"
  echo "(plutil is not here: using a Node stand-in)"
fi

passed=0
failed=0
# expect pass <label> <args…>, or expect "<words the refusal must contain>" <label> <args…>
expect() {
  local want="$1" label="$2" output got
  shift 2
  if output="$(bash "$install" --verify-only "$@" 2>&1)"; then got=pass; else got=refused; fi
  if { [ "$want" = pass ] && [ "$got" = pass ]; } || { [ "$want" != pass ] && [ "$got" = refused ] && [[ "$output" == *"$want"* ]]; }; then
    passed=$((passed + 1)); printf 'ok    %-30s %s\n' "$label" "$output"
  else
    failed=$((failed + 1)); printf 'WRONG %-30s expected "%s", got %s: %s\n' "$label" "$want" "$got" "$output"
  fi
}

# A copy of the manifest with one sed edit (one key per line, as build.sh and sign-release write it).
tampered() {
  sed -E "$2" "$manifest" >"$work/$1.json"
  cmp -s "$manifest" "$work/$1.json" && { echo "the edit for $1 changed nothing" >&2; exit 2; }
  echo "$work/$1.json"
}

flip_char() { case "$1" in A) echo B ;; *) echo A ;; esac; }
signature="$(sed -nE 's/.*"signature": *"([^"]*)".*/\1/p' "$manifest")"
first="${signature:0:1}"

expect pass "signed manifest" "$manifest"
sha="$(sed -nE 's/.*"sha256": *"([^"]*)".*/\1/p' "$manifest")"
other_sha="$(case "${sha:0:1}" in 0) echo 1 ;; *) echo 0 ;; esac)${sha:1}"
expect "does not match" "sha256 changed" "$(tampered sha256 "s/$sha/$other_sha/")"
expect "does not match" "url changed" "$(tampered url 's|("url": *")https://[^/]*/|\1https://example.com/|')"
expect "does not match" "version changed" "$(tampered version 's/("version": *")[^"]*/\19.9.9/')"
expect "does not match" "build removed" "$(tampered build '/"build":/d')"
expect "does not match" "minimumSystemVersion changed" "$(tampered minimum 's/("minimumSystemVersion": *")[^"]*/\112.0/')"
expect "it is not readable" "line break added to url" "$(tampered newline 's/("url": *"[^"]*)"/\1\\nx"/')"
expect "does not match" "signature corrupted" "$(tampered badsig "s|(\"signature\": *\")$first|\\1$(flip_char "$first")|")"
expect "signature is not readable" "signature truncated" "$(tampered shortsig 's/("signature": *")[^"]{44}/\1/')"
expect "it is not signed" "signature missing" "$(tampered nosig '/"signature":/d; s/("keyId": *"[^"]*"),/\1/')"
expect "a key Tinkjam does not use" "keyId unknown" "$(tampered unknownkey 's/("keyId": *")[^"]*/\10000000000000000/')"
key_id="$(sed -nE 's/.*"keyId": *"([^"]*)".*/\1/p' "$manifest")"
other_key="$(case "$key_id" in ef314cdf2274b761) echo abba1fb4c21713ca ;; *) echo ef314cdf2274b761 ;; esac)"
expect "does not match" "keyId names the other key" "$(tampered otherkey "s/\"$key_id\"/\"$other_key\"/")"
expect "it is not readable" "not JSON" "$(tampered notjson 's/\{/[/')"

if [ -f "$zip" ]; then
  expect pass "signed manifest and its zip" "$manifest" "$zip"
  cp "$zip" "$work/tampered.zip"
  printf 'x' >>"$work/tampered.zip"
  expect "does not match the checksum" "zip changed by one byte" "$manifest" "$work/tampered.zip"
else
  echo "(no zip at $zip: skipped the zip checks)"
fi

# The raw-to-DER signature conversion, against signatures openssl made itself with a throwaway key:
# leading zero bytes and high bits in r and s are the cases that go wrong.
eval "$(sed -n '/^der_integer()/,/^}/p' "$install")"
openssl ecparam -name prime256v1 -genkey -noout -out "$work/throwaway.pem" 2>/dev/null
pad() { local h="$1"; [ "${#h}" -gt 64 ] && h="${h: -64}"; while [ "${#h}" -lt 64 ]; do h="0$h"; done; echo "$h"; }
der_ok=0
for i in $(seq 1 200); do
  printf 'message %s' "$i" >"$work/m.txt"
  openssl dgst -sha256 -sign "$work/throwaway.pem" -out "$work/m.der" "$work/m.txt"
  der="$(od -An -v -tx1 "$work/m.der" | tr -d ' \n')"
  # 30 LL 02 lr r 02 ls s
  lr=$((16#${der:6:2})); r="${der:8:$((lr * 2))}"
  rest="${der:$((8 + lr * 2))}"
  ls_=$((16#${rest:2:2})); s="${rest:4:$((ls_ * 2))}"
  raw="$(pad "$r")$(pad "$s")"
  body="$(der_integer "${raw:0:64}")$(der_integer "${raw:64:64}")"
  rebuilt="$(printf '30%02x%s' $((${#body} / 2)) "$body")"
  if [ "$rebuilt" = "$der" ]; then der_ok=$((der_ok + 1)); else echo "DER mismatch for $raw: $rebuilt vs $der"; fi
done
if [ "$der_ok" = 200 ]; then passed=$((passed + 1)); echo "ok    raw signatures convert to openssl's DER (200 of 200)"; else failed=$((failed + 1)); echo "WRONG raw-to-DER conversion: $der_ok of 200"; fi

echo "$passed passed, $failed failed"
[ "$failed" = 0 ]
