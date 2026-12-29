#!/bin/zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-/tmp/voicedesk-clang-module-cache}"
export SWIFTPM_MODULECACHE_OVERRIDE="${SWIFTPM_MODULECACHE_OVERRIDE:-/tmp/voicedesk-swiftpm-module-cache}"
mkdir -p "$CLANG_MODULE_CACHE_PATH" "$SWIFTPM_MODULECACHE_OVERRIDE"

CLT_FRAMEWORKS="/Library/Developer/CommandLineTools/Library/Developer/Frameworks"
CLT_LIB="/Library/Developer/CommandLineTools/Library/Developer/usr/lib"

EXTRA_FLAGS=(
  -Xswiftc -module-cache-path -Xswiftc "$CLANG_MODULE_CACHE_PATH"
)
if [[ -d "$CLT_FRAMEWORKS" ]] && [[ ! -d "/Applications/Xcode.app" ]]; then
  EXTRA_FLAGS+=(
    -Xswiftc -F -Xswiftc "$CLT_FRAMEWORKS"
    -Xlinker -F -Xlinker "$CLT_FRAMEWORKS"
    -Xlinker -rpath -Xlinker "$CLT_FRAMEWORKS"
    -Xlinker -rpath -Xlinker "$CLT_LIB"
  )
fi

swift test --disable-sandbox --package-path "$ROOT_DIR" "${EXTRA_FLAGS[@]}" "$@"
