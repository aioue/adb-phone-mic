#!/usr/bin/env bash
# One-time: create a self-signed code-signing identity for Phone Mic in a keychain of your choice.
#
# Why: an ad-hoc signature is the binary's hash, so every rebuild is a new app to macOS privacy
# control (TCC), and grants given to the old build (Local Network for wireless phones, notifications,
# removable volumes) are lost each time. Signed with a fixed certificate, the designated requirement
# is `identifier "net.aioue.phonemic" and certificate leaf = H"..."`, which survives rebuilds.
# Then build with: make SIGN_IDENTITY="<CERT_NAME's leaf hash or name>" KEYCHAIN=<keychain>
#
# Run in a GUI Terminal, not over SSH: `security add-trusted-cert` shows a macOS password dialog and
# fails without a GUI session. codesign refuses an untrusted self-signed certificate ("no identity
# found"), hence the trust, limited to code signing (-p codeSign) in the user domain.
#
# Variables (environment):
#   CERT_NAME            certificate and identity name   (default "Phone Mic Signing")
#   KEYCHAIN             keychain file to put it in      (default ~/Library/Keychains/login.keychain-db)
#   KEYCHAIN_PASS_FILE   file holding that keychain's password; unset: you are asked for it
#
# Touches only that keychain, and not the keychain search list. Idempotent: exits if the identity is
# already valid. To start over, delete the certificate and key from the keychain in Keychain Access,
# then rerun.
set -euo pipefail

name="${CERT_NAME:-Phone Mic Signing}"
keychain="${KEYCHAIN:-${HOME}/Library/Keychains/login.keychain-db}"
pass_file="${KEYCHAIN_PASS_FILE:-}"
# LibreSSL on purpose: Homebrew's OpenSSL (first on PATH) writes PKCS#12 that `security import`
# rejects.
openssl=/usr/bin/openssl

if security find-identity -v -p codesigning "${keychain}" | grep -qF "\"${name}\""; then
  echo "${name}: already valid"
  exit 0
fi

if [[ -n "${pass_file}" ]]; then
  keychain_pass="$(tr -d '\n' <"${pass_file}")"
else
  read -r -s -p "Password of ${keychain}: " keychain_pass
  echo
fi
security unlock-keychain -p "${keychain_pass}" "${keychain}"

work="$(mktemp -d)"
chmod 700 "${work}"
trap 'rm -rf "${work}"' EXIT

if ! security find-certificate -c "${name}" "${keychain}" >/dev/null 2>&1; then
  cat >"${work}/cert.cnf" <<CNF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = ${name}
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
subjectKeyIdentifier = hash
CNF
  # 20 years: renewing means a new leaf hash, so one more round of TCC grants.
  "${openssl}" req -x509 -newkey rsa:2048 -nodes -days 7300 -config "${work}/cert.cnf" \
    -keyout "${work}/key.pem" -out "${work}/cert.pem" 2>/dev/null
  p12_pass="$("${openssl}" rand -hex 16)"
  "${openssl}" pkcs12 -export -inkey "${work}/key.pem" -in "${work}/cert.pem" \
    -name "${name}" -out "${work}/id.p12" -passout "pass:${p12_pass}"
  # -T: codesign may use the key without a prompt; the partition list does the same for the
  # newer ACL check, so signing works over SSH too.
  security import "${work}/id.p12" -k "${keychain}" -P "${p12_pass}" -T /usr/bin/codesign
  security set-key-partition-list -S apple-tool:,apple:,codesign: -s -l "${name}" -k "${keychain_pass}" \
    "${keychain}" >/dev/null
fi

security find-certificate -c "${name}" -p "${keychain}" >"${work}/cert.pem"
echo "Approve the macOS dialog to trust ${name} for code signing"
security add-trusted-cert -r trustRoot -p codeSign -k "${keychain}" "${work}/cert.pem"

security find-identity -v -p codesigning "${keychain}" | grep -F "\"${name}\""
