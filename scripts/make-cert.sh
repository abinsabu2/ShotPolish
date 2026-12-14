#!/bin/bash
# Creates the self-signed "ShotPolish Dev" code-signing identity in the login keychain (once per Mac).
# build.sh signs with it, so macOS keeps the Screen Recording grant across rebuilds.
# Remove: Keychain Access › login › My Certificates › ShotPolish Dev › Delete.
set -euo pipefail
NAME="ShotPolish Dev"
if security find-identity -p codesigning | grep -q "\"$NAME\""; then echo "$NAME already exists"; exit 0; fi

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT   # the private key only lives in the keychain
cat > "$TMP/cert.cnf" <<CNF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $NAME
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
CNF
# /usr/bin/openssl (LibreSSL) writes a PKCS#12 that `security import` reads; Homebrew's OpenSSL 3 would need -legacy.
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$TMP/cert.cnf" -keyout "$TMP/key.pem" -out "$TMP/cert.pem" 2>/dev/null
PASS=$(/usr/bin/openssl rand -hex 16)   # throwaway, protects only the temporary .p12
/usr/bin/openssl pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" -name "$NAME" -passout "pass:$PASS" -out "$TMP/id.p12"
security import "$TMP/id.p12" -k "$HOME/Library/Keychains/login.keychain-db" -P "$PASS" -T /usr/bin/codesign
echo "Created $NAME"
