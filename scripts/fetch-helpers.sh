#!/usr/bin/env bash
# Puts restic, age, age-keygen and aws_signing_helper in a folder, at the versions and with
# the SHA-256 of Support/helpers.lock. Used by scripts/build-app.sh.
#
# Usage: scripts/fetch-helpers.sh <folder> [lock-file]
#
# Downloads are kept in .build/helpers and checked again every time they are used.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
out="${1:?usage: scripts/fetch-helpers.sh <folder> [lock-file]}"
lock="${2:-$repo/Support/helpers.lock}"
cache="${HELPERS_CACHE:-$repo/.build/helpers}"
mkdir -p "$out" "$cache"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

while read -r name version url sha; do
  [[ -z "$name" || "$name" == \#* ]] && continue
  [[ "$url" == https://* && "$sha" =~ ^[0-9a-f]{64}$ ]] || { echo "helpers.lock: bad line for $name" >&2; exit 1; }
  file="$cache/$sha"
  [[ -f "$file" ]] || { curl -fsSL --proto '=https' --proto-redir '=https' "$url" -o "$work/$name" && mv "$work/$name" "$file"; }
  got="$(shasum -a 256 "$file" | cut -d' ' -f1)"
  if [[ "$got" != "$sha" ]]; then
    rm -f "$file"
    echo "❌ $name $version: SHA-256 is $got, helpers.lock says $sha. Not used." >&2
    exit 1
  fi
  case "$name" in
    restic) bunzip2 -c "$file" > "$out/restic" ;;
    age)
      tar -xzf "$file" -C "$work" age/age age/age-keygen
      cp "$work/age/age" "$work/age/age-keygen" "$out/" ;;
    aws_signing_helper)
      cp "$file" "$out/aws_signing_helper" ;;
    *) echo "helpers.lock: unknown program $name" >&2; exit 1 ;;
  esac
  echo "$name $version: checksum verified"
done < "$lock"
for tool in restic age age-keygen aws_signing_helper; do
  [[ -s "$out/$tool" ]] || { echo "❌ helpers.lock does not provide $tool" >&2; exit 1; }
  chmod 755 "$out/$tool"
done
