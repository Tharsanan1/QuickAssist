#!/bin/bash
# One-time: create a stable self-signed code-signing certificate so macOS
# privacy permissions (Screen Recording) survive app rebuilds.
set -euo pipefail
CN="QuickAssist Dev Signing"

if security find-certificate -c "$CN" >/dev/null 2>&1; then
  echo "Certificate '$CN' already exists."
  exit 0
fi

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

cat > "$TMP/openssl.cnf" <<EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $CN
[ext]
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
basicConstraints = critical,CA:FALSE
EOF

# Use system LibreSSL: Homebrew OpenSSL 3 produces p12 files macOS can't import.
/usr/bin/openssl req -x509 -newkey rsa:2048 -keyout "$TMP/key.pem" -out "$TMP/cert.pem" \
  -days 3650 -nodes -config "$TMP/openssl.cnf" 2>/dev/null
/usr/bin/openssl pkcs12 -export -out "$TMP/qa.p12" -inkey "$TMP/key.pem" -in "$TMP/cert.pem" \
  -passout pass:quickassist -name "$CN"

security import "$TMP/qa.p12" -k "$HOME/Library/Keychains/login.keychain-db" \
  -P quickassist -T /usr/bin/codesign

# Mark the cert trusted (user domain) — this pops a password dialog once.
security add-trusted-cert -r trustRoot -k "$HOME/Library/Keychains/login.keychain-db" "$TMP/cert.pem"

echo "Done. Identities:"
security find-identity -v -p codesigning
