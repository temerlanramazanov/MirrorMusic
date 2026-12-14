#!/bin/bash
# Собирает YMSync, подписывает обновление, делает DMG и ставит новую версию на этот Mac.
# Второй Mac получит обновление сам по сети, как только оба YMSync будут запущены.
#   ./build.sh               — собрать, сделать DMG и установить в /Applications
#   ./build.sh --no-install  — только собрать
set -euo pipefail
cd "$(dirname "$0")"

SUPPORT="$HOME/Library/Application Support/YMSync"
KEY="$SUPPORT/signing-key.p256"   # приватный ключ подписи: только на этом Mac
APP=build/YMSync.app
VERSION=$(date +%Y%m%d%H%M%S)

mkdir -p build
if [ ! -x build/keytool ] || [ tools/keytool.swift -nt build/keytool ]; then
  swiftc -O tools/keytool.swift -o build/keytool
fi
[ -f "$KEY" ] || build/keytool genkey "$KEY"

PUB=$(build/keytool pub "$KEY")
cat > Sources/YMSync/UpdateKey.swift <<SWIFT
// Сгенерировано build.sh. Публичный ключ, которым проверяются обновления.
enum UpdateKey {
    static let publicKey = "$PUB"
}
SWIFT

swift build -c release
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp .build/release/YMSync "$APP/Contents/MacOS/YMSync"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>local.ymsync</string>
  <key>CFBundleName</key><string>YMSync</string>
  <key>CFBundleExecutable</key><string>YMSync</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSLocalNetworkUsageDescription</key><string>YMSync находит второй Mac в локальной сети, чтобы синхронно играть музыку.</string>
  <key>NSBonjourServices</key><array><string>_ymsync._tcp</string></array>
</dict>
</plist>
PLIST
# Подпись постоянным сертификатом (tools/make-cert.sh), иначе ad-hoc.
IDENTITY=$(security find-identity -p codesigning | awk '/"YMSync Signing"/ {print $2; exit}')
if [ -n "$IDENTITY" ]; then
  codesign --force --deep --sign "$IDENTITY" "$APP"
else
  echo "Нет сертификата YMSync Signing: подписываю ad-hoc (запусти tools/make-cert.sh)"
  codesign --force --deep --sign - "$APP"
fi

# Пакет обновления: zip + подпись.
rm -f build/YMSync.zip build/YMSync.sig
ditto -c -k --keepParent "$APP" build/YMSync.zip
build/keytool sign "$KEY" build/YMSync.zip "$VERSION" > build/YMSync.sig

# DMG для первой установки.
STAGE=build/dmg
rm -rf "$STAGE" build/YMSync.dmg
mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname YMSync -srcfolder "$STAGE" -ov -format UDZO build/YMSync.dmg >/dev/null
rm -rf "$STAGE"

if [ "${1:-}" != "--no-install" ]; then
  mkdir -p "$SUPPORT/update"
  cp build/YMSync.zip build/YMSync.sig "$SUPPORT/update/"
  echo -n "$VERSION" > "$SUPPORT/update/version"
  pkill -x YMSync 2>/dev/null && sleep 1 || true
  rm -rf /Applications/YMSync.app
  ditto "$APP" /Applications/YMSync.app
  open /Applications/YMSync.app
  echo "Установлено в /Applications, версия $VERSION. Второй Mac обновится по сети."
fi
echo "DMG: $(pwd)/build/YMSync.dmg"
