#!/bin/sh
# Make a local, self-signed code signing identity for glue in its own keychain (once per machine).
set -e
KEYCHAIN="$HOME/Library/Keychains/glue-signing.keychain-db"
if [ -f "$KEYCHAIN" ]; then echo "already there: $KEYCHAIN"; exit 0; fi
DIR=$(mktemp -d)
trap 'rm -rf "$DIR"' EXIT
cat > "$DIR/cert.cnf" <<CNF
[req]
distinguished_name=dn
x509_extensions=ext
prompt=no
[dn]
CN=Glue Local Signing
[ext]
basicConstraints=critical,CA:false
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,codeSigning
CNF
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$DIR/key.pem" -out "$DIR/cert.pem" -days 3650 -config "$DIR/cert.cnf" 2>/dev/null
openssl pkcs12 -export -legacy -inkey "$DIR/key.pem" -in "$DIR/cert.pem" -out "$DIR/glue.p12" -passout pass:glue 2>/dev/null
security create-keychain -p glue "$KEYCHAIN"
security set-keychain-settings "$KEYCHAIN"
security unlock-keychain -p glue "$KEYCHAIN"
security import "$DIR/glue.p12" -k "$KEYCHAIN" -P glue -T /usr/bin/codesign >/dev/null
security set-key-partition-list -S apple-tool:,apple: -s -k glue "$KEYCHAIN" >/dev/null
echo "made: Glue Local Signing in $KEYCHAIN"
