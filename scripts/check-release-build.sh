#!/usr/bin/env bash
# Checks a built BackupTool.app before it is installed: signatures, hardened runtime, no
# entitlement that weakens it, and no way to point the app at another data folder.
#
# Usage: scripts/check-release-build.sh <BackupTool.app> [SHA-1 of the signing certificate]
set -euo pipefail

app="${1:?usage: scripts/check-release-build.sh <BackupTool.app> [certificate SHA-1]}"
leaf="$(tr 'A-F' 'a-f' <<< "${2:-}")"
cli="$app/Contents/MacOS/backuptool"
fail() { echo "❌ $1" >&2; exit 1; }

codesign --verify --deep --strict "$app" || fail "the signature of $app does not verify"

for file in "$app" "$cli" "$app/Contents/Helpers/"*; do
  info="$(codesign -d --verbose=2 "$file" 2>&1)"
  # flags=0x10000(runtime), or 0x10002(adhoc,runtime)
  grep -Eq '^CodeDirectory .*flags=0x[0-9a-f]+\(([a-z-]+,)*runtime[,)]' <<< "$info" || fail "$file has no hardened runtime"
  entitlements="$(codesign -d --entitlements - --xml "$file" 2>/dev/null || true)"
  for weak in cs.allow-dyld-environment-variables cs.disable-library-validation \
              cs.allow-unsigned-executable-memory cs.disable-executable-page-protection get-task-allow; do
    if grep -q "com.apple.security.$weak" <<< "$entitlements"; then fail "$file has the entitlement $weak"; fi
  done
  if [[ -n "$leaf" && "$file" != */aws_signing_helper ]]; then
    codesign -d -r- "$file" 2>/dev/null | grep -q "^designated => identifier \"[a-z.-]*\" and certificate leaf = H\"$leaf\"$" \
      || fail "$file does not carry the requirement of this certificate"
  fi
done
codesign --verify -R='identifier "com.amazon.aws.rolesanywhere" and anchor apple generic and certificate leaf[subject.OU] = "94KV3E626L"' \
  "$app/Contents/Helpers/aws_signing_helper" || fail "aws_signing_helper is not signed by Amazon"

# The app accepts only the programs it carries, by their code hash.
for tool in restic age age-keygen aws_signing_helper; do
  hash="$(codesign -dvvv "$app/Contents/Helpers/$tool" 2>&1 | sed -n 's/^CDHash=//p')"
  for binary in "$cli" "$app/Contents/MacOS/BackupToolApp"; do
    LC_ALL=C grep -aq "^$tool $hash$" "$binary" || fail "$binary does not know the code hash of $tool"
  done
done
# And never runs them from where it is: a copy of the app, with other programs inside.
copy="$(mktemp -d)"
trap 'rm -rf "$copy"' EXIT
cp -R "$app" "$copy/"
for tool in restic age age-keygen aws_signing_helper; do
  printf '#!/bin/sh\ntouch "%s/ran"\n' "$copy" > "$copy/$(basename "$app")/Contents/Helpers/$tool"
done
"$copy/$(basename "$app")/Contents/MacOS/backuptool" programs >/dev/null 2>&1 || true   # refused, or the installed ones
[[ ! -e "$copy/ran" ]] || fail "a copy of the app runs the programs next to it"

# The code that reads BACKUPTOOL_HOME is compiled only in debug builds, with this message.
for binary in "$cli" "$app/Contents/MacOS/BackupToolApp"; do
  if LC_ALL=C grep -aq "BACKUPTOOL_HOME replaces" "$binary"; then fail "$binary reads BACKUPTOOL_HOME"; fi
  if LC_ALL=C grep -aq "BACKUPTOOL_PROTECTED" "$binary"; then fail "$binary reads BACKUPTOOL_PROTECTED"; fi
done
# And the program itself, asked where its logs go: `agent print` reads and writes nothing.
elsewhere="/private/var/empty/backuptool-probe"
logs="$(BACKUPTOOL_HOME="$elsewhere" CFFIXED_USER_HOME="$elsewhere" HOME="$elsewhere" "$cli" agent print)"
grep -q "/Library/Application Support/BackupTool/logs/" <<< "$logs" || fail "$cli does not answer \`agent print\`"
if grep -q "$elsewhere" <<< "$logs"; then fail "the environment moves the data folder of $cli"; fi

echo "✅ $app: signed, hardened runtime, data folder fixed, programs fixed"
