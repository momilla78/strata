#!/usr/bin/env bash
# Runs one backup now, the way the nightly agent does: started by launchd.
#
# Usage: scripts/run-as-agent.sh <job>
#
# macOS gives its permissions to the program that launchd starts (the command line inside
# BackupTool.app), not to the app and not to Terminal, and asks for Contacts and Calendars the
# first time they are used. After a new signing certificate, run a backup that uses them
# while you are at the Mac: at night nobody would answer.
set -euo pipefail

job="${1:?usage: scripts/run-as-agent.sh <job>}"
[[ "$job" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || { echo "not the name of a backup: $job" >&2; exit 2; }
cli="${BACKUPTOOL_CLI:-/Applications/BackupTool.app/Contents/MacOS/backuptool}"   # BACKUPTOOL_CLI: tests only
label="com.momillalab.backuptool.once"
service="gui/$(id -u)/$label"
if launchctl print "$service" >/dev/null 2>&1; then
  echo "$label is already running: wait for it to end." >&2
  exit 1
fi

work="$(mktemp -d)"
# The job is loaded for this run only. Ctrl-C stops the backup too; the next one resumes.
trap 'launchctl bootout "$service" 2>/dev/null || true; rm -rf "$work"' EXIT
plist="$work/$label.plist"
plutil -create xml1 "$plist"
plutil -insert Label -string "$label" "$plist"
plutil -insert ProgramArguments -array "$plist"
for argument in "$cli" run "$job"; do plutil -insert ProgramArguments -string "$argument" -append "$plist"; done
plutil -insert RunAtLoad -bool true "$plist"
plutil -insert StandardOutPath -string "$work/log" "$plist"
plutil -insert StandardErrorPath -string "$work/log" "$plist"

launchctl bootstrap "gui/$(id -u)" "$plist"
echo "$job is running, started by launchd. If macOS asks for a permission for backuptool, allow it."
while true; do
  sleep 1
  status="$(launchctl print "$service" | sed -n 's/^[[:space:]]*last exit code = //p' | head -1)"
  [[ "$status" =~ ^[0-9]+ ]] && break
  [[ "$status" == "" || "$status" == "(never exited)" ]] || { echo "launchd: $status" >&2; exit 1; }
done
cat "$work/log"
exit "${status%%:*}"
