#!/bin/bash
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="${HERE}/build/AMD610MShim.bundle"

rm -rf "${OUT}"
mkdir -p "${OUT}/Contents/MacOS"
cp "${HERE}/Info.plist" "${OUT}/Contents/Info.plist"
plutil -lint "${OUT}/Contents/Info.plist" >/dev/null

clang -arch x86_64 -mmacosx-version-min=15.0 -O2 -Wall -Wextra -Werror \
  -fobjc-arc -bundle \
  -Wl,-undefined,dynamic_lookup \
  -framework Foundation -framework Metal \
  "${HERE}/AMD610MShim.m" \
  -o "${OUT}/Contents/MacOS/AMD610MShim"

codesign --force --sign - --timestamp=none "${OUT}" >/dev/null 2>&1
codesign --verify --strict "${OUT}"

echo "[shim-build] OK -> ${OUT}"
ls -lh "${OUT}/Contents/MacOS/AMD610MShim"
shasum -a 256 "${OUT}/Contents/MacOS/AMD610MShim"
