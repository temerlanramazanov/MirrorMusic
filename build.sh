#!/bin/bash
# Собирает Mirror Music, подписывает обновление, делает DMG и ставит новую версию на этот Mac.
# Второй Mac получит обновление сам по сети, как только оба приложения будут запущены.
#   ./build.sh               — собрать, сделать DMG и установить в /Applications
#   ./build.sh --no-install  — только собрать
set -euo pipefail
cd "$(dirname "$0")"

SUPPORT="$HOME/Library/Application Support/YMSync"   # старое имя папки оставлено: там ключ подписи
KEY="$SUPPORT/signing-key.p256"   # приватный ключ подписи: только на этом Mac
NAME="Mirror Music"
APP="build/$NAME.app"
VERSION=$(date +%Y%m%d%H%M%S)

mkdir -p build
if [ ! -x build/keytool ] || [ tools/keytool.swift -nt build/keytool ]; then
  swiftc -O tools/keytool.swift -o build/keytool
fi
[ -f "$KEY" ] || build/keytool genkey "$KEY"

PUB=$(build/keytool pub "$KEY")
cat > Sources/MirrorMusic/UpdateKey.swift <<SWIFT
// Сгенерировано build.sh. Публичный ключ, которым проверяются обновления.
enum UpdateKey {
    static let publicKey = "$PUB"
}
SWIFT

swift build -c release
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
[ -f assets/AppIcon.icns ] || swift tools/make-icon.swift
cp assets/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp .build/release/MirrorMusic "$APP/Contents/MacOS/MirrorMusic"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>local.ymsync</string>
  <key>CFBundleName</key><string>Mirror Music</string>
  <key>CFBundleDisplayName</key><string>Mirror Music</string>
  <key>CFBundleExecutable</key><string>MirrorMusic</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSLocalNetworkUsageDescription</key><string>Mirror Music находит второй Mac в локальной сети, чтобы синхронно играть музыку.</string>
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
# Внутри zip бандл называется YMSync.app: так его поймут и старые версии на других маках,
# а новая версия сама переименует себя в «Mirror Music.app».
rm -rf build/zipstage build/YMSync.zip build/YMSync.sig
mkdir -p build/zipstage
ditto "$APP" build/zipstage/YMSync.app
ditto -c -k --keepParent build/zipstage/YMSync.app build/YMSync.zip
rm -rf build/zipstage
build/keytool sign "$KEY" build/YMSync.zip "$VERSION" > build/YMSync.sig

# DMG для первой установки.
STAGE=build/dmg
rm -rf "$STAGE" build/*.dmg
mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "$NAME" -srcfolder "$STAGE" -ov -format UDZO "build/$NAME.dmg" >/dev/null
rm -rf "$STAGE"

if [ "${1:-}" != "--no-install" ]; then
  mkdir -p "$SUPPORT/update"
  cp build/YMSync.zip build/YMSync.sig "$SUPPORT/update/"
  echo -n "$VERSION" > "$SUPPORT/update/version"
  pkill -x YMSync 2>/dev/null || true
  pkill -x MirrorMusic 2>/dev/null || true
  sleep 1
  rm -rf /Applications/YMSync.app "/Applications/$NAME.app"
  ditto "$APP" "/Applications/$NAME.app"
  open "/Applications/$NAME.app"
  echo "Установлено в /Applications, версия $VERSION. Второй Mac обновится по сети."
fi
echo "DMG: $(pwd)/build/$NAME.dmg"
