#!/usr/bin/env bash
# Strips non-arm64 slices from embedded Universal frameworks (such as Sparkle.framework)
# and re-signs nested code inside out for Apple silicon-only Macloving builds.
set -euo pipefail

FW_DIR="${TARGET_BUILD_DIR}/${FRAMEWORKS_FOLDER_PATH}"
[ -d "$FW_DIR" ] || exit 0

FW="${FW_DIR}/Sparkle.framework"
[ -d "$FW" ] || exit 0

thinned=0
while IFS= read -r -d '' f; do
  file -b "$f" | grep -q 'Mach-O universal' || continue
  lipo "$f" -thin arm64 -output "$f.arm64" && mv "$f.arm64" "$f"
  thinned=1
done < <(find "$FW/Versions/B" -type f -print0)

[ "$thinned" = 1 ] || exit 0

IDENTITY="${EXPANDED_CODE_SIGN_IDENTITY:--}"
[ -n "$IDENTITY" ] || IDENTITY=-
sign() {
  # shellcheck disable=SC2086
  codesign --force --sign "$IDENTITY" ${OTHER_CODE_SIGN_FLAGS:-} \
    --preserve-metadata=identifier,entitlements,requirements,flags,runtime "$1"
}

for xpc in "$FW"/Versions/B/XPCServices/*.xpc; do
  [ -e "$xpc" ] && sign "$xpc"
done
[ -e "$FW/Versions/B/Updater.app" ] && sign "$FW/Versions/B/Updater.app"
[ -e "$FW/Versions/B/Autoupdate" ] && sign "$FW/Versions/B/Autoupdate"
sign "$FW"
