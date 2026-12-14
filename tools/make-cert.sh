#!/bin/bash
# Создаёт в связке ключей постоянный сертификат «YMSync Signing» для подписи сборок.
# С ним macOS считает все версии Mirror Music одним приложением и не сбрасывает разрешения.
set -euo pipefail
if security find-identity -p codesigning | grep -q "YMSync Signing"; then
  echo "Сертификат уже есть"; exit 0
fi
D=$(mktemp -d)
trap 'rm -rf "$D"' EXIT
cat > "$D/cfg" <<CFG
[req]
distinguished_name=dn
prompt=no
x509_extensions=ext
[dn]
CN=YMSync Signing
[ext]
basicConstraints=critical,CA:false
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,codeSigning
CFG
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$D/key.pem" -out "$D/cert.pem" -days 7300 -config "$D/cfg"
PW=$(openssl rand -hex 16)
openssl pkcs12 -export -legacy -inkey "$D/key.pem" -in "$D/cert.pem" -name "YMSync Signing" -out "$D/id.p12" -passout "pass:$PW"
security import "$D/id.p12" -k ~/Library/Keychains/login.keychain-db -P "$PW" -T /usr/bin/codesign
echo "Готово"
