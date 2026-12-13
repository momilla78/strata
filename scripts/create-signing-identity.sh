#!/usr/bin/env bash
# Creates, once, the certificate that signs BackupTool.app on this Mac.
#
#   scripts/create-signing-identity.sh
#
# Why: an ad hoc signature changes with every build, so macOS sees a new app each time
# and Full Disk Access has to be granted again. Signed with the same certificate, every
# build is the same app to macOS and the permission stays.
#
# The certificate is self-signed and valid only on this Mac: it is not an Apple
# Developer ID. Its private key is created inside a temporary folder, imported into the
# login Keychain, and the temporary copies are deleted: it never lands in the repository.
# macOS asks for your password once, to trust the certificate for code signing.
set -euo pipefail

name="BackupTool Local Signing"
keychain="$HOME/Library/Keychains/login.keychain-db"

if security find-identity -v -p codesigning "$keychain" | grep -q "\"$name\""; then
  echo "The identity \"$name\" already exists: nothing to do."
  exit 0
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
chmod 700 "$work"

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

# LibreSSL from macOS on purpose: its PKCS#12 format is the one `security import` reads.
/usr/bin/openssl req -x509 -newkey rsa:3072 -nodes -days 3650 -config "$work/cert.cnf" \
  -keyout "$work/signing.pem" -out "$work/signing.crt" 2>/dev/null
transfer="$(/usr/bin/openssl rand -hex 24)"
/usr/bin/openssl pkcs12 -export -inkey "$work/signing.pem" -in "$work/signing.crt" \
  -name "$name" -passout "pass:$transfer" -out "$work/signing.p12"

# Only codesign may use the private key without asking.
security import "$work/signing.p12" -k "$keychain" -P "$transfer" -T /usr/bin/codesign
security add-trusted-cert -r trustRoot -p codeSign -k "$keychain" "$work/signing.crt"

security find-identity -v -p codesigning "$keychain" | grep "\"$name\""
echo
echo "Done. Next: scripts/build-app.sh, install the app, then grant Full Disk Access one last time."
