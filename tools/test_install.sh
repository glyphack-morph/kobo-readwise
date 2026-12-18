#!/usr/bin/env bash
# Checks install.sh against a stand-in Kobo: a folder that has KOReader's
# plugins folder. Uses the release files in the folder given (the release
# workflow passes dist/, so a release is only published when the installer
# can install it), else a zip made from the source here. Linux only (setsid,
# util-linux's script).
#
#   tools/test_install.sh [folder with koboreadwise.koplugin.zip and its .sha256]
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

zip=koboreadwise.koplugin.zip
dist="${1:-}"
if [ -z "$dist" ]; then
  dist="$work/dist"
  mkdir -p "$dist"
  mkdir -p "$work/stage"
  cp -R "$root/koboreadwise.koplugin" "$work/stage/"
  rm -rf "$work/stage/koboreadwise.koplugin/tests"
  (cd "$work/stage" && python3 -m zipfile -c "$dist/$zip" koboreadwise.koplugin)
  (cd "$dist" && sha256sum "$zip" > "$zip.sha256")
fi
dist="$(cd "$dist" && pwd)"

# The token file's name as the plugin knows it.
token_name="$(sed -n 's/^Settings\.TOKEN_FILE = "\(.*\)"$/\1/p' "$root/koboreadwise.koplugin/settings.lua")"

fail() {
  echo "FAIL: $1" >&2
  [ -z "${out:-}" ] || echo "$out" >&2
  exit 1
}

# install: runs the installer without a terminal; its output is in $out,
# its exit code in $code. Extra arguments are environment settings.
install() {
  code=0
  out="$(env KOBOREADWISE_BASE="file://$dist" KOBOREADWISE_KOBO="$kobo" "$@" \
    setsid -w bash "$root/install.sh" 2>&1 < /dev/null)" || code=$?
}

new_kobo() {
  kobo="$work/kobo-$1"
  plugin="$kobo/.adds/koreader/plugins/koboreadwise.koplugin"
  mkdir -p "$kobo/.adds/koreader/plugins"
}

echo "no Kobo, and a Kobo without KOReader"
kobo="$work/nothing"
install
[ "$code" = 1 ] || fail "no Kobo should end with exit 1, got $code"
[[ "$out" == *"No Kobo found"* ]] || fail "no Kobo: the message"
mkdir -p "$work/bare"
kobo="$work/bare"
install
[ "$code" = 1 ] || fail "a Kobo without KOReader should end with exit 1, got $code"
[[ "$out" == *"has no KOReader"* ]] || fail "a Kobo without KOReader: the message"

echo "a first install, no terminal"
new_kobo first
install
[ "$code" = 0 ] || fail "first install: exit $code"
[ -f "$plugin/main.lua" ] || fail "first install: the plugin is not on the Kobo"
[ ! -e "$plugin/tests" ] || fail "first install: the tests came along"
unzip -p "$dist/$zip" koboreadwise.koplugin/version.lua | cmp -s - "$plugin/version.lua" \
  || fail "first install: version.lua is not the release's"
[ ! -e "$kobo/$token_name" ] || fail "first install without a terminal wrote a token file"
[[ "$out" == *"No access token yet"*"$kobo/$token_name"* ]] || fail "first install: where the token goes"

echo "installing again replaces the folder and does not ask for the token"
touch "$plugin/left-over.lua"
install
[ "$code" = 0 ] || fail "second install: exit $code"
[ -f "$plugin/main.lua" ] && [ ! -e "$plugin/left-over.lua" ] || fail "second install: the old folder was not replaced"
[[ "$out" != *"access token"* ]] || fail "second install spoke of the token"

echo "a download that does not match its checksum changes nothing"
bad="$work/bad"
mkdir -p "$bad"
cp "$dist/$zip" "$bad/"
echo "0000000000000000000000000000000000000000000000000000000000000000  $zip" > "$bad/$zip.sha256"
touch "$plugin/still-here.lua"
install KOBOREADWISE_BASE="file://$bad"
[ "$code" = 1 ] || fail "bad checksum: exit $code"
[ -f "$plugin/still-here.lua" ] || fail "bad checksum: the installed plugin was touched"
install KOBOREADWISE_BASE="file://$work/no-such-folder"
[ "$code" = 1 ] && [ -f "$plugin/still-here.lua" ] || fail "failed download: exit $code, or the installed plugin was touched"

echo "a version that is not a tag is refused"
install KOBOREADWISE_VERSION="v1 && true"
[ "$code" = 1 ] || fail "bad version: exit $code"

if script --version 2>/dev/null | grep -q util-linux; then
  echo "a first install at a terminal asks for the token and leaves it on the Kobo"
  new_kobo terminal
  # Typed after the question is up, so the terminal no longer echoes.
  out="$( (sleep 3; printf '  not-a-real-token \n') | env KOBOREADWISE_BASE="file://$dist" KOBOREADWISE_KOBO="$kobo" \
    script -qec "bash '$root/install.sh'" /dev/null 2>&1)" || fail "install at a terminal failed"
  [ "$(cat "$kobo/$token_name")" = "not-a-real-token" ] || fail "the token file does not hold what was typed"
  [[ "$out" != *"not-a-real-token"* ]] || fail "the token was shown"
  [[ "$out" == *"The token is on the Kobo"* ]] || fail "terminal install: the message"
  out="$( (sleep 3; printf '\n') | env KOBOREADWISE_BASE="file://$dist" KOBOREADWISE_KOBO="$work/kobo-first" \
    script -qec "rm -rf '$work/kobo-first/.adds/koreader/plugins/koboreadwise.koplugin'; bash '$root/install.sh'" /dev/null 2>&1)" \
    || fail "install at a terminal with Enter failed"
  [ ! -e "$work/kobo-first/$token_name" ] || fail "Enter wrote a token file"
  [[ "$out" == *"No access token yet"* ]] || fail "Enter: the message"
else
  echo "skipped: the terminal question (needs util-linux's script)"
fi

echo "install.sh: all checks passed"
