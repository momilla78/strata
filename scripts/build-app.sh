#!/usr/bin/env bash
# Builds BackupTool.app: the SwiftUI app plus the backuptool command line, which the
# launchd agent runs from inside the bundle.
#
# Usage: scripts/build-app.sh [output-folder]   (default: .build/app)
#
# The bundle is signed with the "BackupTool Local Signing" certificate when it exists
# (scripts/create-signing-identity.sh, once per Mac): macOS ties Full Disk Access to the
# signature, and with the same certificate every build keeps the permission. Without it
# the signature is ad hoc and the permission has to be granted again after each rebuild.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
out="${1:-.build/app}"
app="$out/BackupTool.app"

swift build -c release --product BackupToolApp
swift build -c release --product backuptool
bin="$(swift build -c release --show-bin-path)"

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Support/Info-app.plist "$app/Contents/Info.plist"
cp "$bin/BackupToolApp" "$app/Contents/MacOS/BackupToolApp"
cp "$bin/backuptool" "$app/Contents/MacOS/backuptool"
# The recovery instructions travel with the app: the monthly maintenance uploads them
# next to the backups (recovery kit).
cp docs/RECOVERY.md "$app/Contents/Resources/RECOVERY.md"
# Icon drawn by scripts/make-icon.swift (olive green, mustard B).
cp Support/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"

identity="BackupTool Local Signing"
if security find-identity -v -p codesigning | grep -q "\"$identity\""; then
  sign=(--sign "$identity")
else
  sign=(--sign -)
  echo "warning: no \"$identity\" certificate, signing ad hoc (run scripts/create-signing-identity.sh)" >&2
fi
codesign --force "${sign[@]}" "$app/Contents/MacOS/backuptool"
codesign --force "${sign[@]}" "$app"
codesign --verify --deep --strict "$app"

echo "Built $app"
echo "Command line: $app/Contents/MacOS/backuptool"
