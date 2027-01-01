#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CONFIGURATION="${CONFIGURATION:-release}"
APP="${SAYTYPE_APP_PATH:-$ROOT/build/SayType.app}"
UNIVERSAL=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --universal)
      UNIVERSAL=1
      shift
      ;;
    --app)
      if [[ $# -lt 2 ]]; then
        echo "--app requires a path" >&2
        exit 2
      fi
      APP="$2"
      shift 2
      ;;
    -h|--help)
      cat <<'USAGE'
Usage: scripts/build-app.sh [--app PATH] [--universal]

--universal builds for both Apple silicon (with MLX) and Intel Macs.

Environment:
  CONFIGURATION            Swift build configuration. Defaults to release.
  SAYTYPE_APP_PATH         App bundle path. Defaults to build/SayType.app.
  SAYTYPE_DISABLE_MLX      Set to 1 to build without MLX / Bilingual mode.
  SAYTYPE_SIGN_IDENTITY    Codesigning identity. Defaults to auto-detect.
                           Use "-" to force ad-hoc signing.
USAGE
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 2
      ;;
  esac
done

if [[ -z "${SAYTYPE_DISABLE_MLX+x}" ]]; then
  if [[ "$UNIVERSAL" -eq 0 && "$(uname -m)" != "arm64" ]]; then
    DISABLE_MLX=1
  else
    DISABLE_MLX=0
  fi
else
  DISABLE_MLX="$SAYTYPE_DISABLE_MLX"
fi

CONTENTS="$APP/Contents"
MACOS="$CONTENTS/MacOS"
X86_SCRATCH="$ROOT/.build-x86_64"

cleanup() {
  if [[ "$UNIVERSAL" -eq 1 && "$DISABLE_MLX" != "1" ]]; then
    rm -rf "$X86_SCRATCH"
  fi
}
trap cleanup EXIT

ensure_xcode_developer_dir() {
  local xcode_dev_dir="/Applications/Xcode.app/Contents/Developer"
  local metal_bin=""
  if metal_bin="$(xcrun -sdk macosx --find metal 2>/dev/null)" && [[ -n "$metal_bin" ]] && "$metal_bin" --version >/dev/null 2>&1; then
    return
  fi
  if [[ -d "$xcode_dev_dir" ]]; then
    export DEVELOPER_DIR="$xcode_dev_dir"
  fi
}

detect_sign_identity() {
  if [[ -n "${SAYTYPE_SIGN_IDENTITY:-}" ]]; then
    echo "$SAYTYPE_SIGN_IDENTITY"
    return
  fi

  local identity
  identity="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/"Apple Development:/{print $2; exit}')"
  if [[ -n "$identity" ]]; then
    echo "$identity"
    return
  fi

  identity="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/"Developer ID Application:/{print $2; exit}')"
  if [[ -n "$identity" ]]; then
    echo "$identity"
    return
  fi

  identity="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/^[[:space:]]*[0-9]+\)/{print $2; exit}')"
  if [[ -n "$identity" ]]; then
    echo "$identity"
    return
  fi

  echo "-"
}

cd "$ROOT"
# Read before building so the stamp describes the sources that are about to be compiled.
BUILD_METADATA="$("$ROOT/scripts/build-metadata.sh" "$ROOT")"
mkdir -p "$MACOS"
rm -rf "$CONTENTS/_CodeSignature"
# Remove obsolete and previous resource bundles when upgrading an existing install.
rm -rf "$CONTENTS/Resources/SayType_SayTypeCore.bundle"
rm -rf "$CONTENTS/Resources/mlx-swift_Cmlx.bundle"
rm -f "$CONTENTS/Resources/default.metallib"

if [[ "$DISABLE_MLX" == "1" ]]; then
  if [[ "$UNIVERSAL" -eq 1 ]]; then
    SAYTYPE_DISABLE_MLX=1 swift build -c "$CONFIGURATION" --product SayType --arch arm64 --arch x86_64
    BIN_DIR="$(SAYTYPE_DISABLE_MLX=1 swift build -c "$CONFIGURATION" --product SayType --arch arm64 --arch x86_64 --show-bin-path)"
  else
    SAYTYPE_DISABLE_MLX=1 swift build -c "$CONFIGURATION" --product SayType
    BIN_DIR="$(SAYTYPE_DISABLE_MLX=1 swift build -c "$CONFIGURATION" --product SayType --show-bin-path)"
  fi
  cp "$BIN_DIR/SayType" "$MACOS/SayType"
else
  ensure_xcode_developer_dir
  if [[ "$UNIVERSAL" -eq 1 ]]; then
    SAYTYPE_DISABLE_MLX=0 swift build -c "$CONFIGURATION" --product SayType --arch arm64
    ARM64_BIN_DIR="$(SAYTYPE_DISABLE_MLX=0 swift build -c "$CONFIGURATION" --product SayType --arch arm64 --show-bin-path)"

    rm -rf "$X86_SCRATCH"
    if [[ -d "$ROOT/.build/checkouts" && -f "$ROOT/.build/workspace-state.json" ]]; then
      mkdir -p "$X86_SCRATCH"
      cp -cR "$ROOT/.build/checkouts" "$X86_SCRATCH/checkouts" 2>/dev/null || cp -R "$ROOT/.build/checkouts" "$X86_SCRATCH/checkouts"
      if [[ -d "$ROOT/.build/repositories" ]]; then
        cp -cR "$ROOT/.build/repositories" "$X86_SCRATCH/repositories" 2>/dev/null || cp -R "$ROOT/.build/repositories" "$X86_SCRATCH/repositories"
      fi
      cp "$ROOT/.build/workspace-state.json" "$X86_SCRATCH/workspace-state.json"
    fi

    SAYTYPE_DISABLE_MLX=1 swift build -c "$CONFIGURATION" --product SayType --arch x86_64 --scratch-path "$X86_SCRATCH"
    X86_BIN_DIR="$(SAYTYPE_DISABLE_MLX=1 swift build -c "$CONFIGURATION" --product SayType --arch x86_64 --scratch-path "$X86_SCRATCH" --show-bin-path)"

    lipo -create "$ARM64_BIN_DIR/SayType" "$X86_BIN_DIR/SayType" -output "$MACOS/SayType"
    rm -rf "$X86_SCRATCH"
  else
    SAYTYPE_DISABLE_MLX=0 swift build -c "$CONFIGURATION" --product SayType
    BIN_DIR="$(SAYTYPE_DISABLE_MLX=0 swift build -c "$CONFIGURATION" --product SayType --show-bin-path)"
    cp "$BIN_DIR/SayType" "$MACOS/SayType"
  fi

  METALLIB_PATH="$("$ROOT/scripts/build-mlx-metallib.sh")"
  mkdir -p "$CONTENTS/Resources"
  cp "$METALLIB_PATH" "$CONTENTS/Resources/default.metallib"
fi

chmod +x "$MACOS/SayType"
mkdir -p "$CONTENTS/Resources"
cp "$ROOT/THIRD-PARTY-LICENSES.txt" "$CONTENTS/Resources/THIRD-PARTY-LICENSES.txt"

cat > "$CONTENTS/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleExecutable</key>
  <string>SayType</string>
  <key>CFBundleIdentifier</key>
  <string>com.matthewowusu.saytype</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>SayType</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>0.3.0</string>
  <key>CFBundleVersion</key>
  <string>3</string>
  <key>LSMinimumSystemVersion</key>
  <string>26.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSMicrophoneUsageDescription</key>
  <string>SayType records your voice only while the hotkey recording session is active.</string>
  <key>NSSpeechRecognitionUsageDescription</key>
  <string>SayType uses Apple on-device speech recognition to turn your voice into text.</string>
</dict>
</plist>
PLIST

if [[ -n "$BUILD_METADATA" ]]; then
  read -r GIT_SHA GIT_DIRTY <<<"$BUILD_METADATA"
  plutil -insert SayTypeGitSHA -string "$GIT_SHA" "$CONTENTS/Info.plist"
  plutil -insert SayTypeGitDirty -bool "$GIT_DIRTY" "$CONTENTS/Info.plist"
fi

SIGN_IDENTITY="$(detect_sign_identity)"
if [[ "$SIGN_IDENTITY" == "-" ]]; then
  cat >&2 <<'WARNING'
warning: no stable codesigning identity found; signed ad-hoc.
warning: macOS may ask for Accessibility again after rebuilds.
warning: run scripts/create-local-signing-identity.sh or add an Apple Development certificate to avoid that loop.
WARNING
else
  echo "Signing with identity: $SIGN_IDENTITY" >&2
fi

codesign --force --deep --timestamp=none --sign "$SIGN_IDENTITY" "$APP" >/dev/null
echo "$APP"
