#!/bin/zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
CONFIG="debug"
INSTALL_APP=0
OPEN_APP=0

for arg in "$@"; do
  case "$arg" in
    --release) CONFIG="release" ;;
    --debug) CONFIG="debug" ;;
    --install) INSTALL_APP=1 ;;
    --open) OPEN_APP=1 ;;
    *)
      echo "Unknown flag: $arg" >&2
      exit 1
      ;;
  esac
done

SCRATCH_DIR="${VOICEDESK_SCRATCH_DIR:-$ROOT_DIR/.build}"
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-/tmp/voicedesk-clang-module-cache}"
export SWIFTPM_MODULECACHE_OVERRIDE="${SWIFTPM_MODULECACHE_OVERRIDE:-/tmp/voicedesk-swiftpm-module-cache}"
mkdir -p "$CLANG_MODULE_CACHE_PATH" "$SWIFTPM_MODULECACHE_OVERRIDE"

swift build --disable-sandbox -c "$CONFIG" --package-path "$ROOT_DIR" --scratch-path "$SCRATCH_DIR" -Xswiftc -module-cache-path -Xswiftc "$CLANG_MODULE_CACHE_PATH"

BIN_PATH="$SCRATCH_DIR/$CONFIG/VoiceDesk"
APP_BUNDLE="$ROOT_DIR/build/VoiceDesk.app"

rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"
cp "$BIN_PATH" "$APP_BUNDLE/Contents/MacOS/VoiceDesk"
cp "$ROOT_DIR/Info.plist" "$APP_BUNDLE/Contents/Info.plist"
chmod +x "$APP_BUNDLE/Contents/MacOS/VoiceDesk"

IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development/ {print $2; exit}' || true)
if [[ -n "$IDENTITY" ]]; then
  echo "Signing with identity: $IDENTITY"
  codesign --force --options runtime --sign "$IDENTITY" "$APP_BUNDLE"
else
  echo "No Apple Development certificate in keychain; signing ad-hoc (-)"
  codesign --force --sign - "$APP_BUNDLE"
fi

codesign --verify --verbose=2 "$APP_BUNDLE"

if [[ "$INSTALL_APP" -eq 1 ]]; then
  mkdir -p "$HOME/Applications"
  rm -rf "$HOME/Applications/VoiceDesk.app"
  cp -R "$APP_BUNDLE" "$HOME/Applications/VoiceDesk.app"
  echo "Installed: $HOME/Applications/VoiceDesk.app"
fi

if [[ "$OPEN_APP" -eq 1 ]]; then
  TARGET_APP="$APP_BUNDLE"
  if [[ "$INSTALL_APP" -eq 1 ]]; then
    TARGET_APP="$HOME/Applications/VoiceDesk.app"
  fi
  open "$TARGET_APP"
fi

echo "Built signed bundle: $APP_BUNDLE"
