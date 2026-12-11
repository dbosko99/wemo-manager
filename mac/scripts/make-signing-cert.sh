#!/bin/bash
# Creates a private code-signing certificate in your login keychain, used only
# to sign Wemo Manager on this Mac. Signing every build with the same
# certificate keeps the app's identity stable, so macOS remembers permissions
# (Local Network, Location) across rebuilds.
#
# The certificate is self-signed: it isn't trusted by anyone else and can't be
# used to distribute apps. Run once; running again does nothing if it exists.
# To remove it later: Keychain Access › login › My Certificates › delete
# "Wemo Manager Local Signing".
set -euo pipefail

NAME="Wemo Manager Local Signing"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

if security find-certificate -c "$NAME" "$KEYCHAIN" >/dev/null 2>&1; then
  echo "Certificate \"$NAME\" already exists."
  exit 0
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT      # the private key file never outlives this script
chmod 700 "$WORK"

cat > "$WORK/cert.cnf" <<EOF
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
EOF

/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
  -keyout "$WORK/key.pem" -out "$WORK/cert.pem" -config "$WORK/cert.cnf" 2>/dev/null

# Bundle key + certificate for import. The bundle password is random and thrown away.
PASS="$(/usr/bin/openssl rand -hex 16)"
/usr/bin/openssl pkcs12 -export -inkey "$WORK/key.pem" -in "$WORK/cert.pem" \
  -name "$NAME" -out "$WORK/identity.p12" -passout "pass:$PASS" 2>/dev/null

# -T lets codesign use the key without a keychain prompt on every build.
security import "$WORK/identity.p12" -k "$KEYCHAIN" -P "$PASS" -T /usr/bin/codesign >/dev/null

echo "Created \"$NAME\" in your login keychain."
