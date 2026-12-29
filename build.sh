#!/bin/zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
CONFIG="debug"
INSTALL_APP=0
OPEN_APP=0
SKIP_SIGN=0
ALLOW_ADHOC=0

for arg in "$@"; do
  case "$arg" in
    --release) CONFIG="release" ;;
    --debug) CONFIG="debug" ;;
    --install) INSTALL_APP=1 ;;
    --open) OPEN_APP=1 ;;
    --skip-sign) SKIP_SIGN=1 ;;
    --allow-adhoc) ALLOW_ADHOC=1 ;;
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

if [[ "$SKIP_SIGN" -eq 1 ]]; then
  echo "Compiled binary (bundle left untouched due to --skip-sign): $SCRATCH_DIR/$CONFIG/VoiceDesk"
  exit 0
fi

BIN_PATH="$SCRATCH_DIR/$CONFIG/VoiceDesk"
APP_BUNDLE="$ROOT_DIR/build/VoiceDesk.app"

# Stable identity keeps the designated requirement tied to the certificate instead of cdhash,
# so macOS TCC permissions (Microphone, Speech Recognition, Accessibility) survive rebuilds.
# Never silently downgrade to ad-hoc signing unless --allow-adhoc is explicitly passed.
IDENTITY="${VOICEDESK_SIGNING_IDENTITY:-}"
if [[ -z "$IDENTITY" ]]; then
  IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development/ {print $2; exit}' || true)
fi
if [[ -z "$IDENTITY" ]]; then
  IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/WeSnap Dev/ {print $2; exit}' || true)
fi
if [[ -z "$IDENTITY" ]]; then
  IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' 'NF >= 2 {print $2; exit}' || true)
fi

if [[ -z "$IDENTITY" && "$ALLOW_ADHOC" -ne 1 ]]; then
  echo "ERROR: no stable codesigning identity visible in Keychain (are you running inside a sandbox?)." >&2
  echo "Refusing to overwrite $APP_BUNDLE with an ad-hoc signature that would reset macOS TCC permissions." >&2
  echo "Re-run codesign with Keychain access, set VOICEDESK_SIGNING_IDENTITY, or pass --allow-adhoc explicitly." >&2
  exit 2
fi

# Update bundle contents in-place so the .app path and directory identity remain stable.
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"
rm -rf "$APP_BUNDLE/Contents/_CodeSignature"
cp "$BIN_PATH" "$APP_BUNDLE/Contents/MacOS/VoiceDesk"
cp "$ROOT_DIR/Info.plist" "$APP_BUNDLE/Contents/Info.plist"
chmod +x "$APP_BUNDLE/Contents/MacOS/VoiceDesk"

if [[ -n "$IDENTITY" ]]; then
  # Do not enable hardened runtime on local builds: without audio-input entitlements it suppresses microphone TCC prompts.
  echo "Signing with identity: $IDENTITY"
  codesign --force --sign "$IDENTITY" "$APP_BUNDLE"
else
  echo "WARNING: signing ad-hoc (--allow-adhoc); macOS TCC permissions will reset on rebuild" >&2
  codesign --force --sign - "$APP_BUNDLE"
fi

codesign --verify --verbose=2 "$APP_BUNDLE"

if [[ "$INSTALL_APP" -eq 1 ]]; then
  mkdir -p "$HOME/Applications/VoiceDesk.app/Contents/MacOS" "$HOME/Applications/VoiceDesk.app/Contents/Resources"
  rm -rf "$HOME/Applications/VoiceDesk.app/Contents/_CodeSignature"
  cp "$APP_BUNDLE/Contents/MacOS/VoiceDesk" "$HOME/Applications/VoiceDesk.app/Contents/MacOS/VoiceDesk"
  cp "$APP_BUNDLE/Contents/Info.plist" "$HOME/Applications/VoiceDesk.app/Contents/Info.plist"
  if [[ -n "$IDENTITY" ]]; then
    codesign --force --sign "$IDENTITY" "$HOME/Applications/VoiceDesk.app"
  else
    codesign --force --sign - "$HOME/Applications/VoiceDesk.app"
  fi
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
