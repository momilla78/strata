#!/usr/bin/env bash
# Moves one of the programs inside the app to another version: downloads it from its official
# site, checks it, and writes its version and SHA-256 in Support/helpers.lock.
#
# Usage: scripts/update-helpers.sh <restic|age|aws_signing_helper> <version>
#
# What is checked, beyond HTTPS:
#   restic              the SHA256SUMS of the release, its GPG signature when gpg is installed
#                       and has the restic key, and the digest GitHub recorded at upload
#   age                 the digest GitHub recorded at upload
#   aws_signing_helper  Amazon's Developer ID signature (Team ID 94KV3E626L)
# Then: look at the diff, run the tests, build and install the app.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
lock="${HELPERS_LOCK:-$repo/Support/helpers.lock}"
name="${1:-}" version="${2:-}"
if [[ ! "$name" =~ ^(restic|age|aws_signing_helper)$ || ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "usage: scripts/update-helpers.sh <restic|age|aws_signing_helper> <version, e.g. 1.2.3>" >&2
  exit 2
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
get() { curl -fsSL --proto '=https' --proto-redir '=https' "$1" -o "$2"; }
refuse() { echo "❌ $name $version: $1. helpers.lock not changed." >&2; exit 1; }

# The SHA-256 GitHub computed when the release file was uploaded.
github_digest() {
  get "https://api.github.com/repos/$1/releases/tags/v$version" "$work/release.json"
  python3 -I -c 'import json,sys
print(next((a.get("digest") or "" for a in json.load(open(sys.argv[1]))["assets"] if a["name"] == sys.argv[2]), ""))' \
    "$work/release.json" "$2"
}

case "$name" in
  restic)
    asset="restic_${version}_darwin_arm64.bz2"
    base="https://github.com/restic/restic/releases/download/v$version" ;;
  age)
    asset="age-v${version}-darwin-arm64.tar.gz"
    base="https://github.com/FiloSottile/age/releases/download/v$version" ;;
  aws_signing_helper)
    asset="aws_signing_helper"
    base="https://rolesanywhere.amazonaws.com/releases/$version/Aarch64/MacOS/Sonoma" ;;
esac
get "$base/$asset" "$work/download"
sha="$(shasum -a 256 "$work/download" | cut -d' ' -f1)"

case "$name" in
  restic)
    get "$base/SHA256SUMS" "$work/SHA256SUMS"
    grep -qx "$sha  $asset" "$work/SHA256SUMS" || refuse "the checksum is not the one in SHA256SUMS"
    [[ "$(github_digest restic/restic "$asset")" == "sha256:$sha" ]] || refuse "the checksum is not the one GitHub recorded"
    if command -v gpg >/dev/null; then
      get "$base/SHA256SUMS.asc" "$work/SHA256SUMS.asc"
      gpg --verify "$work/SHA256SUMS.asc" "$work/SHA256SUMS" || refuse "the GPG signature does not verify (https://restic.net has the key)"
    else
      echo "note: gpg is not installed, the signature of SHA256SUMS was not checked" >&2
    fi ;;
  age)
    [[ "$(github_digest FiloSottile/age "$asset")" == "sha256:$sha" ]] || refuse "the checksum is not the one GitHub recorded" ;;
  aws_signing_helper)
    codesign --verify --strict -R='identifier "com.amazon.aws.rolesanywhere" and anchor apple generic and certificate leaf[subject.OU] = "94KV3E626L"' \
      "$work/download" || refuse "it is not signed by Amazon" ;;
esac

awk -v n="$name" -v line="$name $version $base/$asset $sha" '$1 == n { print line; next } { print }' "$lock" > "$work/lock"
grep -qF "$name $version $base/$asset $sha" "$work/lock" || refuse "there is no line for it"
cat "$work/lock" > "$lock"
echo "✅ $name $version verified and written to helpers.lock. Next: scripts/test.sh, scripts/build-app.sh, install."
