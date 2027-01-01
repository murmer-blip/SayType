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

swiftc -swift-version 6 -parse-as-library -D SAYTYPE_MLX \
  -I "$PASTE_CHECK_DIR" -L "$PASTE_CHECK_DIR" -lSayTypeCore \
  Sources/SayTypeApp/Qwen3ModelDownloader.swift \
  Sources/SayTypeApp/AppLog.swift \
  Tests/SayTypeDownloadChecks/main.swift \
  -o "$PASTE_CHECK_DIR/SayTypeDownloadChecks"
"$PASTE_CHECK_DIR/SayTypeDownloadChecks"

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

swiftc -target "$TARGET" -swift-version 6 -O -parse-as-library \
  -I "$OPT_DIR" -L "$OPT_DIR" -lSayTypeCore \
  Sources/SayTypeApp/AppLog.swift \
  Sources/SayTypeApp/BilingualSegmentPipeline.swift \
  Sources/SayTypeApp/CoreAudioInputDevice.swift \
  Sources/SayTypeApp/DebugAudioTap.swift \
  Sources/SayTypeApp/DictationConfiguration.swift \
  Sources/SayTypeApp/DictationCoordinator.swift \
  Sources/SayTypeApp/DictationEngine.swift \
  Sources/SayTypeApp/DictationSessionTrace.swift \
  Sources/SayTypeApp/KeyboardInputSource.swift \
  Sources/SayTypeApp/LiveTypingSession.swift \
  Sources/SayTypeApp/NativeDictationService.swift \
  Sources/SayTypeApp/PCMBufferConverter.swift \
  Sources/SayTypeApp/PasteService.swift \
  Sources/SayTypeApp/PermissionPrompter.swift \
  Sources/SayTypeApp/SampleAccumulator.swift \
  Sources/SayTypeApp/SpeechLocaleResolver.swift \
  Sources/SayTypeApp/VocabularyStore.swift \
  Tests/SayTypeCaptureChecks/main.swift \
  -o "$OPT_DIR/SayTypeCaptureChecks"
# A scratch home keeps the checks out of the real SayType.log.
CFFIXED_USER_HOME="$OPT_DIR/home" "$OPT_DIR/SayTypeCaptureChecks"
CAPTURE_LOG="$OPT_DIR/home/Library/Logs/SayType.log"
if [[ ! -s "$CAPTURE_LOG" ]]; then
  echo "SayTypeCaptureChecks wrote no SayType.log, so the transcript check proves nothing" >&2
  exit 1
fi
# Case-insensitive because Caps Lock uppercases the pasted text.
if grep -qi "transcript-canary" "$CAPTURE_LOG"; then
  echo "Transcript text reached SayType.log" >&2
  exit 1
fi
