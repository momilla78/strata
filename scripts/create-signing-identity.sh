#!/usr/bin/env bash
# Creates, once, the certificate that signs BackupTool.app on this Mac.
#
#   scripts/create-signing-identity.sh
#
# Why: an ad hoc signature changes with every build, so macOS sees a new app each time
# and Full Disk Access has to be granted again. Signed with the same certificate, every
# build is the same app to macOS and the permission stays.
#
# That makes the private key worth protecting: whoever can sign with it can make a program
# that macOS takes for BackupTool, Full Disk Access included. So it has its own keychain,
# with its own password, locked except while scripts/build-app.sh runs. You choose the
# password here: not the one of your Mac, and keep it in your password manager.
#
# The certificate is self-signed and valid only on this Mac: it is not an Apple Developer
# ID, and needs no trust setting. Its key is created in a temporary folder that is deleted
# at the end, goes straight into that keychain, and never into the login Keychain.
set -euo pipefail

name="BackupTool Signing $(date +%Y-%m)"
keychain="${SIGNING_KEYCHAIN:-$HOME/Library/Keychains/backuptool-signing.keychain-db}"   # SIGNING_KEYCHAIN: tests only

if [[ -e "$keychain" ]]; then
  echo "$keychain already exists: nothing to do."
  exit 0
fi

umask 077
work="$(mktemp -d)"
done=""
cleanup() {
  rm -rf "$work"
  if [[ -n "$done" ]]; then security lock-keychain "$keychain"; else security delete-keychain "$keychain" 2>/dev/null || true; fi
}
trap cleanup EXIT

cat > "$work/cert.cnf" <<EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $name
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
EOF

# create-keychain adds the new one to the search list: put the list back as it was, so that
# no other program finds the key by accident. build-app.sh names the keychain explicitly.
before=()
while IFS= read -r line; do
  line="${line#*\"}"; before+=("${line%\"*}")
done < <(security list-keychains -d user)

echo "Choose a NEW password for the signing keychain (not your Mac's), and save it in your password manager."
security create-keychain "$keychain"
security list-keychains -d user -s "${before[@]}"
security set-keychain-settings -l -u -t 300 "$keychain"

# LibreSSL from macOS on purpose: its PKCS#12 format is the one `security import` reads.
/usr/bin/openssl req -x509 -newkey rsa:3072 -nodes -days 3650 -config "$work/cert.cnf" \
  -keyout "$work/signing.pem" -out "$work/signing.crt" 2>/dev/null
transfer="$(/usr/bin/openssl rand -hex 24)"
/usr/bin/openssl pkcs12 -export -inkey "$work/signing.pem" -in "$work/signing.crt" \
  -name "$name" -passout "pass:$transfer" -out "$work/$name.p12"   # macOS shows this file name when it asks

# -T "": no program, codesign included, uses the key without asking. Without it, macOS trusts the
# program that imports, /usr/bin/security, which any process can run to export the key while a
# build keeps the keychain unlocked. -x: the key cannot be exported at all.
security import "$work/$name.p12" -k "$keychain" -P "$transfer" -x -T ""
# The key also has a list of who made the programs that may use it, checked apart: with codesign
# (Apple's) not in it, macOS asks twice for each signature. This does not let codesign in: the
# question above stays.
echo "The same password again, to finish:"
security set-key-partition-list -S apple: -s "$keychain" > /dev/null
done=yes

security find-identity -p codesigning "$keychain" | grep "\"$name\"" | head -1
echo
echo "Done, and locked again. Next: scripts/build-app.sh."
