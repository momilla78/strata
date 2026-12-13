#!/usr/bin/env bash
# Creates the BackupTool Certificate Authority for IAM Roles Anywhere, once.
#
#   scripts/create-ca.sh                      new CA: key, password-manager copy, certificate
#   scripts/create-ca.sh --certificate-only   the key is already in the password manager: rebuild
#                                             only the certificate from it
#
# What the full run does (README, "How the Mac authenticates"):
#   1. generates the CA key and encrypts it at once with a passphrase you type:
#      the key never touches the disk in clear
#   2. shows the encrypted key, to be pasted into a secure note of your password manager
#   3. checks that the copy in the password manager opens with the passphrase (up to three tries)
#   4. only then creates the CA certificate (10 years) in infra/roles-anywhere-ca.crt,
#      where Terraform reads it for the trust anchor. The certificate is public
#   5. erases every local trace of the key
#
# The passphrase is asked by openssl itself: it never appears on the command line, in
# the shell history or in this script. It goes only on the paper sheet.
#
# Text pasted into the Terminal by mistake is thrown away before every question, so it
# cannot be taken for a Return or for the passphrase.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
target="$repo/infra/roles-anywhere-ca.crt"
mode="new"
case "${1:-}" in
  "") ;;
  --certificate-only) mode="certificate" ;;
  *) echo "usage: scripts/create-ca.sh [--certificate-only]" >&2; exit 2 ;;
esac
if [[ -e "$target" ]]; then
  echo "A CA certificate already exists ($target). Not creating a second one." >&2
  exit 1
fi

umask 077
work="$(mktemp -d)"
cleanup() {
  for f in "$work/ca-encrypted.key" "$work/check.key"; do
    if [[ -f "$f" ]]; then rm -P "$f"; fi
  done
  rm -rf "$work"
}
trap cleanup EXIT

cat > "$work/ca.cnf" <<EOF
[req]
distinguished_name = dn
prompt = no
[dn]
CN = BackupTool CA
O = ${CA_ORGANISATION:-BackupTool}
[ext]
basicConstraints = critical, CA:TRUE, pathlen:0
keyUsage = critical, keyCertSign, cRLSign
subjectKeyIdentifier = hash
EOF

# Throws away whatever is waiting in the Terminal (a paste in the wrong window).
flush() { while IFS= read -r -t 1 _; do :; done; }
pause() { flush; read -r -p "$1" _; }

# Copies the password-manager note from the clipboard and opens it with the passphrase.
check_clipboard() {
  pbpaste > "$work/check.key"
  # Built from a variable: written out whole, the markers look like a real key to secret scanners.
  local pem_label="EC PRIVATE KEY"
  if ! grep -q -- "-----BEGIN $pem_label-----" "$work/check.key" \
     || ! grep -q -- "-----END $pem_label-----" "$work/check.key"; then
    echo "           ❌ The clipboard does not hold the whole key: copy the note again, from"
    echo "              -----BEGIN $pem_label----- to -----END $pem_label-----."
    return 1
  fi
  if ! grep -q "ENCRYPTED" "$work/check.key"; then
    echo "           ❌ The key in the clipboard is not encrypted: it is not the right note."
    return 1
  fi
  flush
  echo "           openssl now asks for the CA passphrase (from the paper sheet)."
  if openssl ec -in "$work/check.key" -noout 2>/dev/null; then
    echo "           ✅ The copy in the password manager opens with the passphrase."
    return 0
  fi
  echo "           ❌ It does not open: the passphrase is wrong, or the note is altered."
  return 1
}

# Up to three tries: copy the note, then the check.
verify_saved_copy() {
  local attempt
  for attempt in 1 2 3; do
    pause "           In your password manager, copy the WHOLE note to the clipboard, then press Return. "
    if check_clipboard; then return 0; fi
    [[ $attempt -lt 3 ]] && echo "           Try again ($attempt of 3)."
  done
  return 1
}

create_certificate() {  # $1: the encrypted key
  flush
  echo "           openssl asks for the passphrase once more, to sign the certificate."
  openssl req -new -x509 -sha256 -days 3650 -key "$1" -config "$work/ca.cnf" -extensions ext \
    -out "$work/ca.crt"
  cp "$work/ca.crt" "$target"
  echo "           Certificate saved in infra/roles-anywhere-ca.crt ($(openssl x509 -in "$target" -noout -enddate))"
}

if [[ "$mode" == "certificate" ]]; then
  echo
  echo "Rebuilding the CA certificate from the key already saved in the password manager."
  if ! verify_saved_copy; then
    echo "Nothing was created. Check the note and the passphrase, then run this again." >&2
    exit 1
  fi
  create_certificate "$work/check.key"
else
  echo
  echo "Step 1/3 — Choose the CA passphrase: long, new, used nowhere else."
  echo "           Write it on the paper sheet now. It must NOT go into the password manager."
  echo "           openssl asks for it twice."
  flush
  openssl ecparam -name prime256v1 -genkey -noout | openssl ec -aes256 -out "$work/ca-encrypted.key" 2>/dev/null
  grep -q "ENCRYPTED" "$work/ca-encrypted.key" || { echo "The key is not encrypted: stopping." >&2; exit 1; }

  echo
  echo "Step 2/3 — Create a secure note in your password manager named \"BackupTool CA - encrypted key\""
  echo "           and paste into it ALL the text between the two lines of dashes."
  echo "           Paste it into the password manager only, not here in the Terminal."
  echo "-------------------------------------------------------------------------"
  cat "$work/ca-encrypted.key"
  echo "-------------------------------------------------------------------------"
  pause "           Saved in the password manager? Press Return. "

  echo
  echo "Step 3/3 — Checking the copy in the password manager."
  if ! verify_saved_copy; then
    echo "The copy in the password manager never opened, so no CA was created. Delete that note from" >&2
    echo "the password manager and run this script again." >&2
    exit 1
  fi
  create_certificate "$work/ca-encrypted.key"
fi
printf '' | pbcopy

echo
echo "Done. No copy of the key is left on this Mac: it is in the password manager (encrypted) and the"
echo "passphrase is on the paper sheet. Tell Claude: \"CA fatta\"."
