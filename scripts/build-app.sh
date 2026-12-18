#!/usr/bin/env bash
# Builds BackupTool.app: the SwiftUI app, the backuptool command line, which the launchd
# agent runs from inside the bundle, and the programs they use (Support/helpers.lock). The
# programs never run from the bundle: an administrator installs them in a folder owned by root.
#
# Usage: scripts/build-app.sh [output-folder]   (default: .build/app)
#
# The bundle is signed with the certificate of scripts/create-signing-identity.sh (once per
# Mac): macOS ties Full Disk Access to the signature, and with the same certificate every
# build keeps the permission. The signing keychain is locked: this script asks for its
# password, then macOS asks once for each signature: codesign wants to use the key of the
# keychain "backuptool-signing". "Allow", never "Always Allow". Two signatures, the command
# line and the app, plus one for each program of helpers.lock that is new (README, Setup).
# Without the certificate the signature is ad hoc: the permission has to be granted again
# after each rebuild, and the app cannot tell its own helper programs from replaced ones.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

# The app gets Full Disk Access: it is built only from a commit, with no uncommitted changes,
# on which the whole test suite passed (scripts/test.sh leaves .build/tested-<commit>).
if [[ -n "$(git status --porcelain)" ]]; then
  echo "❌ There are uncommitted changes: commit them first. Nothing was built." >&2
  exit 1
fi
commit="$(git rev-parse HEAD)"
if [[ ! -f ".build/tested-$commit" ]]; then
  echo "The tests have not passed on $commit yet: running them now."
  scripts/test.sh < /dev/null || { echo "❌ The tests fail. Nothing was built." >&2; exit 1; }
  [[ -f ".build/tested-$commit" ]] || { echo "❌ The working tree changed during the tests. Nothing was built." >&2; exit 1; }
fi

out="${1:-.build/app}"
app="$out/BackupTool.app"
id="com.momillalab.backuptool"
keychain="${SIGNING_KEYCHAIN:-$HOME/Library/Keychains/backuptool-signing.keychain-db}"   # SIGNING_KEYCHAIN: tests only

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Helpers" "$app/Contents/Resources"
cp Support/Info-app.plist "$app/Contents/Info.plist"
scripts/fetch-helpers.sh "$app/Contents/Helpers"
# The recovery instructions travel with the app: the monthly maintenance uploads them
# next to the backups (recovery kit).
cp docs/RECOVERY.md "$app/Contents/Resources/RECOVERY.md"
cp Support/helpers.lock "$app/Contents/Resources/helpers.lock"
# The kit also carries the official downloads of restic and age, as published, so that a
# restore can check them against the SHA-256 of helpers.lock. fetch-helpers.sh has just
# verified them, and the app checks them again before each upload.
mkdir -p "$app/Contents/Resources/kit"
while read -r name _ url sha; do
  [[ "$name" == restic || "$name" == age ]] || continue
  cp "${HELPERS_CACHE:-.build/helpers}/$sha" "$app/Contents/Resources/kit/${url##*/}"
done < Support/helpers.lock
# Icon drawn by scripts/make-icon.swift (olive green, mustard B).
cp Support/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"

# Compiled before the keychain is unlocked: it locks itself again after a few minutes.
swift build -c release --product BackupToolApp
swift build -c release --product backuptool

leaf=""
if [[ -e "$keychain" ]]; then
  trap 'security lock-keychain "$keychain"' EXIT
  echo "Password of the signing keychain:"
  security unlock-keychain "$keychain"
  leaf="$(security find-identity -p codesigning "$keychain" | awk '/^ *1\)/ { print $2; exit }')"
  [[ "$leaf" =~ ^[0-9A-F]{40}$ ]] || { echo "No signing certificate in $keychain" >&2; exit 1; }
else
  echo "warning: no signing certificate, signing ad hoc (run scripts/create-signing-identity.sh)" >&2
fi

# sign <identifier> <file or bundle> [codesign option]...
sign() {
  local identifier="$1" target="$2"; shift 2
  local options=(--force --options runtime --timestamp=none --identifier "$identifier" "$@")
  if [[ -n "$leaf" ]]; then
    options+=(--sign "$leaf" --keychain "$keychain"
              -r="designated => identifier \"$identifier\" and certificate leaf = H\"$leaf\"")
  else
    options+=(--sign -)
  fi
  codesign "${options[@]}" "$target"
}
# Inside out: the seal of the bundle covers the signatures of what it contains.
# aws_signing_helper keeps Amazon's signature (see HelperTool.requirement).
# A program already signed, from the same download with the same certificate, is used again.
signed=0
for tool in restic age age-keygen; do
  file="$app/Contents/Helpers/$tool"
  kept="$PWD/.build/helpers/signed-$tool-$(cat "$file" <(echo "$leaf runtime") | shasum -a 256 | cut -c1-32)"
  wanted="identifier \"$id.$tool\"${leaf:+ and certificate leaf = H\"$leaf\"}"
  if [[ -f "$kept" ]] && codesign --verify --strict -R="$wanted" "$kept" 2>/dev/null; then
    cp "$kept" "$file"
  else
    sign "$id.$tool" "$file"
    cp "$file" "$kept"
    signed=$((signed + 1))
  fi
done
echo "Programs signed now: $signed; used again: $((3 - signed))"

# The code hash of each program is linked into the app, which accepts only those programs. It
# does not include the signature itself, so it is the same at every build of one version. The
# name of the list changes with its content: otherwise swift build would not link again.
list="$(for tool in restic age age-keygen aws_signing_helper; do
  echo "$tool $(codesign -dvvv "$app/Contents/Helpers/$tool" 2>&1 | sed -n 's/^CDHash=//p')"
done)"
helpers="$PWD/.build/helpers/list-$(shasum -a 256 <<< "$list" | cut -c1-16)"
echo "$list" > "$helpers"
embed=(-Xlinker -sectcreate -Xlinker __TEXT -Xlinker __helpers -Xlinker "$helpers")
swift build -c release --product BackupToolApp "${embed[@]}"
swift build -c release --product backuptool "${embed[@]}"
bin="$(swift build -c release --show-bin-path)"
cp "$bin/BackupToolApp" "$app/Contents/MacOS/BackupToolApp"
cp "$bin/backuptool" "$app/Contents/MacOS/backuptool"

sign "$id.cli" "$app/Contents/MacOS/backuptool" --entitlements Support/BackupTool.entitlements
sign "$id" "$app" --entitlements Support/BackupTool.entitlements

scripts/check-release-build.sh "$app" "$leaf"

echo "Built $app"
echo "Command line: $app/Contents/MacOS/backuptool"
