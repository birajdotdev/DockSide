#!/bin/bash
# Builds Dockside.app into ./build (release).
#   scripts/build-app.sh            build
#   scripts/build-app.sh --install  build, copy to ~/Applications, launch, open at login
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release
BIN="$(swift build -c release --show-bin-path)/Dockside"

APP=build/Dockside.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Dockside"
cp Resources/Info.plist "$APP/Contents/Info.plist"
ICONSET="$APP/Contents/Resources/Dockside.iconset"
swift scripts/render-icons.swift Resources "$APP/Contents/Resources" "$ICONSET"
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/Dockside.icns"
rm -rf "$ICONSET"

# Signs with the self-signed "Dockside Dev" identity if present, else ad hoc.
# macOS ties the Accessibility permission to the signature, so
# with an ad-hoc signature it must be granted again after every rebuild (Privacy &
# Security › Accessibility). The stable identity avoids that.
IDENTITY="${SIGN_IDENTITY:-Dockside Dev}"
security find-identity -p codesigning | grep -q "\"$IDENTITY\"" || IDENTITY=-
codesign --force --sign "$IDENTITY" "$APP"
echo "Built $APP"

if [[ "${1:-}" == "--install" ]]; then
  mkdir -p ~/Applications
  rm -rf ~/Applications/Dockside.app
  cp -R "$APP" ~/Applications/
  echo "Installed ~/Applications/Dockside.app"
  osascript -e 'tell application id "local.dockside.Dockside" to quit' 2>/dev/null || true
  sleep 1
  open ~/Applications/Dockside.app --args --enable-login
  echo "Launched it and turned on Open at Login"
fi
