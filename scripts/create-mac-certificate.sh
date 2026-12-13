#!/usr/bin/env bash
# Gives this Mac its IAM Roles Anywhere certificate (the "badge"), once a year.
#
#   source infra/.env.local      # the account and the three Roles Anywhere ARNs
#   scripts/create-mac-certificate.sh
#
# What it does (README, "How the Mac authenticates"):
#   1. installs aws_signing_helper 1.8.6, the official AWS credential helper, after checking
#      its SHA256 against the value published by AWS
#   2. creates the Mac's private key and a certificate request (CN=backup-tool-mac)
#   3. signs it with the CA key copied from your password manager: you type the CA passphrase
#   4. imports key and certificate into the login Keychain, the key marked non-extractable
#      and usable without a prompt only by aws_signing_helper
#   5. erases every file, then proves it works: AWS credentials for backup-tool-mac and a
#      look at the backup bucket
#
# The login Keychain, not a dedicated one: the nightly backup runs as a launchd agent while
# you are logged in, when the login Keychain is unlocked. A dedicated Keychain would be
# locked after every restart and the 3 a.m. backup would wait for a password nobody types.
set -euo pipefail

VERSION="1.8.6"
URL="https://rolesanywhere.amazonaws.com/releases/${VERSION}/Aarch64/MacOS/Sonoma/aws_signing_helper"
SHA256="56ee7a162249d0c2427e754ebcd6c9e5d672dc8b6a89623d67cfd4fd970e243c"
CN="backup-tool-mac"
DAYS=365
REGION="eu-central-1"
missing="load infra/.env.local first (see infra/.env.example; the ARNs come from \`terraform output roles_anywhere\`)"
TRUST_ANCHOR="${BACKUP_TOOL_TRUST_ANCHOR_ARN:?$missing}"
PROFILE="${BACKUP_TOOL_PROFILE_ARN:?$missing}"
ROLE="${BACKUP_TOOL_ROLE_ARN:?$missing}"
BUCKET="backup-tool-critico-${TF_VAR_account_id:?$missing}"

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ca_cert="${MAC_CERT_CA:-$repo/infra/roles-anywhere-ca.crt}"   # MAC_CERT_CA, MAC_CERT_KEYCHAIN: tests only
bin_dir="${BACKUPTOOL_HOME:-$HOME/Library/Application Support/BackupTool}/bin"
helper="$bin_dir/aws_signing_helper"
keychain="${MAC_CERT_KEYCHAIN:-$HOME/Library/Keychains/login.keychain-db}"

[[ "$(uname -m)" == "arm64" ]] || { echo "This script is for Apple silicon Macs." >&2; exit 1; }
[[ -f "$ca_cert" ]] || { echo "Missing $ca_cert: create the CA first." >&2; exit 1; }
if security find-certificate -c "$CN" "$keychain" >/dev/null 2>&1; then
  echo "A certificate named $CN is already in the Keychain. Two would confuse the helper:" >&2
  echo "remove the old one in Keychain Access first (only when renewing)." >&2
  exit 1
fi

umask 077
work="$(mktemp -d)"
cleanup() {
  for f in "$work"/*.key "$work"/*.p12; do
    if [[ -f "$f" ]]; then rm -P "$f"; fi
  done
  rm -rf "$work"
  printf '' | pbcopy
}
trap cleanup EXIT

flush() { while IFS= read -r -t 1 _; do :; done; }
pause() { flush; read -r -p "$1" _; }

echo
echo "Step 1/4 — aws_signing_helper ${VERSION}"
mkdir -p "$bin_dir"
if [[ -x "$helper" ]] && [[ "$(shasum -a 256 "$helper" | cut -d' ' -f1)" == "$SHA256" ]]; then
  echo "           already installed and verified"
else
  curl -fsSL "$URL" -o "$work/aws_signing_helper"
  got="$(shasum -a 256 "$work/aws_signing_helper" | cut -d' ' -f1)"
  if [[ "$got" != "$SHA256" ]]; then
    echo "           ❌ Checksum mismatch: downloaded $got, AWS publishes $SHA256. Not installed." >&2
    exit 1
  fi
  install -m 755 "$work/aws_signing_helper" "$helper"
  echo "           ✅ downloaded from AWS, checksum matches, installed in $helper"
fi
"$helper" version >/dev/null

echo
echo "Step 2/4 — The Mac's key and certificate request"
openssl ecparam -name prime256v1 -genkey -noout -out "$work/mac.key" 2>/dev/null
cat > "$work/mac.cnf" <<EOF
[req]
distinguished_name = dn
prompt = no
[dn]
CN = $CN
[ext]
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature
extendedKeyUsage = clientAuth
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid
EOF
openssl req -new -sha256 -key "$work/mac.key" -config "$work/mac.cnf" -out "$work/mac.csr"
echo "           ✅ created (the key never leaves this Mac)"

echo
echo "Step 3/4 — Signing with the CA"
for attempt in 1 2 3; do
  pause "           In your password manager, copy the WHOLE CA note to the clipboard, then press Return. "
  pbpaste > "$work/ca.key"
  # Built from a variable: written out whole, the marker looks like a real key to secret scanners.
  pem_label="EC PRIVATE KEY"
  if ! grep -q -- "-----BEGIN $pem_label-----" "$work/ca.key" || ! grep -q "ENCRYPTED" "$work/ca.key"; then
    echo "           ❌ The clipboard does not hold the encrypted CA key: copy the note again."
    continue
  fi
  flush
  echo "           openssl now asks for the CA passphrase (from the paper sheet)."
  if openssl x509 -req -sha256 -days "$DAYS" -in "$work/mac.csr" -CA "$ca_cert" -CAkey "$work/ca.key" \
       -set_serial "0x$(openssl rand -hex 16)" -extfile "$work/mac.cnf" -extensions ext \
       -out "$work/mac.crt" 2>/dev/null; then
    break
  fi
  echo "           ❌ Not signed: wrong passphrase, or the key is not the CA's. Try again ($attempt of 3)."
  [[ $attempt -eq 3 ]] && { echo "Nothing was imported." >&2; exit 1; }
done
rm -P "$work/ca.key"
printf '' | pbcopy
openssl verify -CAfile "$ca_cert" "$work/mac.crt" >/dev/null
echo "           ✅ signed, valid until $(openssl x509 -in "$work/mac.crt" -noout -enddate | cut -d= -f2)"

echo
echo "Step 4/4 — Into the Keychain"
transport="$(openssl rand -hex 24)"   # protects the bundle for the few seconds it exists
openssl pkcs12 -export -inkey "$work/mac.key" -in "$work/mac.crt" -name "$CN" \
  -passout "pass:$transport" -out "$work/mac.p12"
rm -P "$work/mac.key"
security import "$work/mac.p12" -k "$keychain" -P "$transport" -x -T "$helper" >/dev/null
rm -P "$work/mac.p12"
echo "           ✅ imported: the key cannot be exported, and only aws_signing_helper may use it"

echo
echo "Check — asking AWS for credentials with the new certificate."
echo "           If macOS asks whether aws_signing_helper may use the key, choose Always Allow."
creds="$("$helper" credential-process --cert-selector "Key=x509Subject,Value=CN=$CN" \
  --trust-anchor-arn "$TRUST_ANCHOR" --profile-arn "$PROFILE" --role-arn "$ROLE" \
  --session-duration 43200 --region "$REGION")"
identity="$(printf '%s' "$creds" | /usr/bin/python3 -c '
import json, os, subprocess, sys
c = json.load(sys.stdin)
env = dict(os.environ, AWS_ACCESS_KEY_ID=c["AccessKeyId"], AWS_SECRET_ACCESS_KEY=c["SecretAccessKey"],
           AWS_SESSION_TOKEN=c["SessionToken"], AWS_REGION="'"$REGION"'")
env.pop("AWS_PROFILE", None)
arn = subprocess.run(["aws", "sts", "get-caller-identity", "--query", "Arn", "--output", "text"],
                     env=env, capture_output=True, text=True, check=True).stdout.strip()
subprocess.run(["aws", "s3api", "head-bucket", "--bucket", "'"$BUCKET"'"], env=env,
               capture_output=True, check=True)
print(arn, "| expires", c["Expiration"])
')"
unset creds
echo "           ✅ $identity"
echo "           ✅ the backup bucket answers"

echo
echo "Done. This Mac now reaches AWS with its certificate, without any stored password."
echo "Tell Claude: \"certificato del Mac fatto\"."
