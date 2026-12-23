#!/usr/bin/env bash
# MegaDB Version Control helper (MAJOR.UPDATE.PATCH, e.g. 1.0.00).
# Usage:
#   ./Scripts/version.sh current
#   ./Scripts/version.sh patch                 # 1.0.05 -> 1.0.06
#   ./Scripts/version.sh update                # 1.0.05 -> 1.1.05 (keeps patch unchanged)
#   ./Scripts/version.sh major --approve       # 1.0.05 -> 2.0.00 (requires explicit approval flag)
#
# Never invoke during normal development; only use when preparing a release.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
VERSION_FILE="${ROOT_DIR}/Config/Version.xcconfig"
MACLOVING_JSON="${ROOT_DIR}/macloving.json"

current_version() {
  grep -E '^MARKETING_VERSION[[:space:]]*=' "$VERSION_FILE" | head -n1 | sed -E 's/^MARKETING_VERSION[[:space:]]*=[[:space:]]*//' | tr -d '[:space:]'
}

current_build() {
  grep -E '^CURRENT_PROJECT_VERSION[[:space:]]*=' "$VERSION_FILE" | head -n1 | sed -E 's/^CURRENT_PROJECT_VERSION[[:space:]]*=[[:space:]]*//' | tr -d '[:space:]'
}

CMD="${1:-current}"
CUR="$(current_version)"
BUILD="$(current_build)"

if [ "$CMD" = "current" ]; then
  echo "$CUR"
  exit 0
fi

IFS='.' read -r MAJOR UPDATE PATCH_RAW <<< "$CUR"
# Preserve zero-padding width (minimum 2 digits) while supporting unlimited digits.
PATCH_WIDTH=${#PATCH_RAW}
if [ "$PATCH_WIDTH" -lt 2 ]; then
  PATCH_WIDTH=2
fi
PATCH_NUM=$((10#$PATCH_RAW))

case "$CMD" in
  patch)
    NEW_MAJOR="$MAJOR"
    NEW_UPDATE="$UPDATE"
    NEW_PATCH_NUM=$((PATCH_NUM + 1))
    NEW_PATCH=$(printf "%0${PATCH_WIDTH}d" "$NEW_PATCH_NUM")
    ;;
  update)
    NEW_MAJOR="$MAJOR"
    NEW_UPDATE=$((10#$UPDATE + 1))
    NEW_PATCH="$PATCH_RAW"
    ;;
  major)
    if [ "${2:-}" != "--approve" ]; then
      echo "error: Major version bumps require explicit owner approval (--approve)." >&2
      exit 1
    fi
    NEW_MAJOR=$((10#$MAJOR + 1))
    NEW_UPDATE="0"
    NEW_PATCH="00"
    ;;
  *)
    echo "Usage: $0 [current|patch|update|major --approve]" >&2
    exit 1
    ;;
esac

NEW_VERSION="${NEW_MAJOR}.${NEW_UPDATE}.${NEW_PATCH}"
NEW_BUILD=$((10#$BUILD + 1))

cat > "$VERSION_FILE" <<EOF
// Single source of truth for MegaDB's version.
// Format: MAJOR.UPDATE.PATCH (e.g. 1.0.00).
// Do not change during normal development; update only when preparing a release via Scripts/version.sh.
MARKETING_VERSION = ${NEW_VERSION}
CURRENT_PROJECT_VERSION = ${NEW_BUILD}
EOF

if [ -f "$MACLOVING_JSON" ]; then
  python3 - "$MACLOVING_JSON" "$NEW_VERSION" <<'PY'
import json, sys
path, version = sys.argv[1], sys.argv[2]
with open(path, "r", encoding="utf-8") as f:
    data = json.load(f)
data["version"] = version
with open(path, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2)
    f.write("\n")
PY
fi

echo "Updated MegaDB version: ${CUR} -> ${NEW_VERSION}"
