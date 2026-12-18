#!/usr/bin/env bash
# Puts the Readwise plugin on a Kobo connected over USB: downloads the
# latest release, checks it against its SHA-256 and replaces
# koboreadwise.koplugin in KOReader's plugins folder on the Kobo. Run it
# again to install a newer version; on the Kobo, Readwise > Update does the
# same over Wi-Fi. The first time it also asks for your Readwise access
# token and leaves it on the Kobo for the plugin (Enter skips).
#
#   KOBOREADWISE_VERSION=v0.2.0-test.1  that version, not the latest release
#   KOBOREADWISE_KOBO=/path/to/kobo     where the Kobo's drive is mounted
#   KOBOREADWISE_BASE=url               where the release files are (tests)
set -euo pipefail

version="${KOBOREADWISE_VERSION:-}"
releases="https://github.com/glyphack-morph/kobo-readwise/releases"
if [ -z "$version" ]; then
  base="$releases/latest/download"
else
  tag_pattern='^v[0-9A-Za-z.+_-]+$'
  if [[ ! "$version" =~ $tag_pattern ]]; then
    echo "KOBOREADWISE_VERSION=$version is not a version tag like v0.2.0 or v0.2.0-test.1." >&2
    exit 1
  fi
  base="$releases/download/$version"
fi
base="${KOBOREADWISE_BASE:-$base}"

# The Kobo's drive: where macOS mounts it, then the usual Linux places.
kobo="${KOBOREADWISE_KOBO:-}"
if [ -z "$kobo" ]; then
  for dir in /Volumes/KOBOeReader "/media/${USER:-}/KOBOeReader" "/run/media/${USER:-}/KOBOeReader"; do
    if [ -d "$dir" ]; then
      kobo="$dir"
      break
    fi
  done
fi
if [ -z "$kobo" ] || [ ! -d "$kobo" ]; then
  echo "No Kobo found. Connect it over USB, tap Connect on its screen and run this again." >&2
  echo "(KOBOREADWISE_KOBO=/path says where its drive is when it is mounted somewhere unusual.)" >&2
  exit 1
fi
plugins="$kobo/.adds/koreader/plugins"
if [ ! -d "$plugins" ]; then
  echo "The Kobo at $kobo has no KOReader ($plugins is missing). Install KOReader first." >&2
  exit 1
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

zip=koboreadwise.koplugin.zip
for file in "$zip" "$zip.sha256"; do
  if ! curl -fsSL "$base/$file" -o "$tmp/$file"; then
    echo "Could not download $file from $base. Nothing was changed on the Kobo." >&2
    exit 1
  fi
done
if command -v shasum >/dev/null 2>&1; then
  sum="shasum -a 256"
else
  sum="sha256sum"
fi
if ! (cd "$tmp" && $sum -c "$zip.sha256" >/dev/null); then
  echo "The download does not match its checksum. Nothing was changed on the Kobo." >&2
  exit 1
fi

first_time=1
if [ -d "$plugins/koboreadwise.koplugin" ]; then
  first_time=0
fi
rm -rf "$plugins/koboreadwise.koplugin"
unzip -qo "$tmp/$zip" -d "$plugins"
installed="$(sed -n 's/^return "\(.*\)"$/\1/p' "$plugins/koboreadwise.koplugin/version.lua")"
echo "Readwise ${installed:-(a development build)} is on the Kobo at $kobo."

# The plugin reads this file when its menu first opens, stores the token
# and deletes the file. The script itself may arrive on standard input
# (curl | bash), so the question goes to the terminal, when there is one.
token_file="$kobo/readwise-token.txt"
if [ "$first_time" = 1 ] && [ ! -e "$token_file" ]; then
  token=""
  if (: < /dev/tty) 2>/dev/null; then
    echo "Your Readwise access token is at https://readwise.io/access_token"
    IFS= read -rs -p "Paste it here (it is not shown), or press Enter to do this later: " token < /dev/tty || token=""
    echo
    token="$(printf '%s' "$token" | tr -d '[:space:]')"
  fi
  if [ -n "$token" ]; then
    printf '%s\n' "$token" > "$token_file"
    echo "The token is on the Kobo. The plugin takes it and deletes the file."
  else
    echo "No access token yet. Save it as plain text in $token_file,"
    echo "or type it on the Kobo: Readwise > Settings > Access token."
  fi
fi

echo "Eject the Kobo and start KOReader: Readwise is at the top of the tools tab (the wrench)."
