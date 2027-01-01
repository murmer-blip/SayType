#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

swift build --target SayTypeCoreChecks
"$(swift build --show-bin-path)/SayTypeCoreChecks"
Tests/BuildMetadataChecks/run.sh

PASTE_CHECK_DIR="$(mktemp -d)"
trap 'rm -rf "$PASTE_CHECK_DIR"' EXIT
swiftc -swift-version 6 -parse-as-library \
  Sources/SayTypeApp/PasteService.swift \
  Sources/SayTypeApp/PermissionPrompter.swift \
  Tests/SayTypePasteChecks/main.swift \
  -o "$PASTE_CHECK_DIR/SayTypePasteChecks"
"$PASTE_CHECK_DIR/SayTypePasteChecks"

swiftc -swift-version 6 -emit-library -static -emit-module -module-name SayTypeCore \
  Sources/SayTypeCore/*.swift \
  -emit-module-path "$PASTE_CHECK_DIR/SayTypeCore.swiftmodule" \
  -o "$PASTE_CHECK_DIR/libSayTypeCore.a"
swiftc -swift-version 6 -parse-as-library \
  -I "$PASTE_CHECK_DIR" -L "$PASTE_CHECK_DIR" -lSayTypeCore \
  Sources/SayTypeApp/VocabularyStore.swift \
  Sources/SayTypeApp/AppLog.swift \
  Tests/SayTypeSetupChecks/main.swift \
  -o "$PASTE_CHECK_DIR/SayTypeSetupChecks"
"$PASTE_CHECK_DIR/SayTypeSetupChecks"

# Budgets are only meaningful in optimized builds.
OPT_DIR="$PASTE_CHECK_DIR/optimized"
TARGET="$(uname -m)-apple-macosx26.0"
mkdir -p "$OPT_DIR/home"
swiftc -target "$TARGET" -swift-version 6 -O -wmo -emit-library -static -emit-module -module-name SayTypeCore \
  Sources/SayTypeCore/*.swift \
  -emit-module-path "$OPT_DIR/SayTypeCore.swiftmodule" \
  -o "$OPT_DIR/libSayTypeCore.a"
swiftc -target "$TARGET" -swift-version 6 -O -parse-as-library \
  -I "$OPT_DIR" -L "$OPT_DIR" -lSayTypeCore \
  Tests/SayTypePerfChecks/*.swift \
  -o "$OPT_DIR/SayTypePerfChecks"
"$OPT_DIR/SayTypePerfChecks"
