#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

swift run SayTypeCoreChecks

PASTE_CHECK_DIR="$(mktemp -d)"
trap 'rm -rf "$PASTE_CHECK_DIR"' EXIT
swiftc -swift-version 6 -parse-as-library \
  Sources/SayTypeApp/PasteService.swift \
  Sources/SayTypeApp/PermissionPrompter.swift \
  Tests/SayTypePasteChecks/main.swift \
  -o "$PASTE_CHECK_DIR/SayTypePasteChecks"
"$PASTE_CHECK_DIR/SayTypePasteChecks"

swiftc -swift-version 6 -emit-library -static -emit-module -module-name SayTypeCore \
  Sources/SayTypeCore/DomainVocabulary.swift \
  Sources/SayTypeCore/TranscriptAssembler.swift \
  Sources/SayTypeCore/WalkthroughPreferences.swift \
  -emit-module-path "$PASTE_CHECK_DIR/SayTypeCore.swiftmodule" \
  -o "$PASTE_CHECK_DIR/libSayTypeCore.a"
swiftc -swift-version 6 -parse-as-library \
  -I "$PASTE_CHECK_DIR" -L "$PASTE_CHECK_DIR" -lSayTypeCore \
  Sources/SayTypeApp/VocabularyStore.swift \
  Sources/SayTypeApp/AppLog.swift \
  Tests/SayTypeSetupChecks/main.swift \
  -o "$PASTE_CHECK_DIR/SayTypeSetupChecks"
"$PASTE_CHECK_DIR/SayTypeSetupChecks"
