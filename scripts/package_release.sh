#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

OUT_BIN="${OUT_BIN:-./vst_screens}"
DIST_DIR="${DIST_DIR:-./dist}"
NAME="${NAME:-vst-screens}"
VERSION="${VERSION:-dev}"

if [[ ! -x "$OUT_BIN" ]]; then
  echo "Missing binary: $OUT_BIN"
  echo "Build first: ./build.sh"
  exit 1
fi

rm -rf "$DIST_DIR"
mkdir -p "$DIST_DIR/$NAME-$VERSION"

cp "$OUT_BIN" "$DIST_DIR/$NAME-$VERSION/"
cp README.md LICENSE THIRD_PARTY_NOTICES.md "$DIST_DIR/$NAME-$VERSION/"

(
  cd "$DIST_DIR"
  /usr/bin/zip -r "$NAME-$VERSION-macos.zip" "$NAME-$VERSION" >/dev/null
)

echo "Packaged: $DIST_DIR/$NAME-$VERSION-macos.zip"

