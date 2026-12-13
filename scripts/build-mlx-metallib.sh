#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PINNED_MLX_SWIFT_VERSION="0.33.1"

METAL_DIR="${1:-${MLX_METAL_DIR:-$ROOT_DIR/.build/checkouts/mlx-swift/Source/Cmlx/mlx-generated/metal}}"
CACHE_ROOT="${MLX_METALLIB_CACHE_DIR:-$ROOT_DIR/.build/mlx-metallib-cache}"

XCODE_DEV_DIR="/Applications/Xcode.app/Contents/Developer"

if ! xcrun -sdk macosx --find metal >/dev/null 2>&1; then
  if [[ -d "$XCODE_DEV_DIR" ]]; then
    export DEVELOPER_DIR="$XCODE_DEV_DIR"
  fi
fi

METAL_BIN=""
METALLIB_BIN=""

if ! METAL_BIN="$(xcrun -sdk macosx --find metal 2>/dev/null)" || [[ -z "$METAL_BIN" ]] \
   || ! METALLIB_BIN="$(xcrun -sdk macosx --find metallib 2>/dev/null)" || [[ -z "$METALLIB_BIN" ]]; then
  cat >&2 <<'EOF'
error: Metal shader compiler (`metal` / `metallib`) not found via `xcrun -sdk macosx`.
Install Xcode's Metal Toolchain component and retry:
  DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild -downloadComponent MetalToolchain
EOF
  exit 1
fi

if ! "$METAL_BIN" --version >/dev/null 2>&1; then
  if [[ -d "$XCODE_DEV_DIR" && "${DEVELOPER_DIR:-}" != "$XCODE_DEV_DIR" ]]; then
    export DEVELOPER_DIR="$XCODE_DEV_DIR"
    METAL_BIN="$(xcrun -sdk macosx --find metal 2>/dev/null || printf '%s' "$METAL_BIN")"
    METALLIB_BIN="$(xcrun -sdk macosx --find metallib 2>/dev/null || printf '%s' "$METALLIB_BIN")"
  fi
  if ! "$METAL_BIN" --version >/dev/null 2>&1; then
    cat >&2 <<'EOF'
error: Metal toolchain is not installed or failed to run (`metal --version`).
Run:
  DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild -downloadComponent MetalToolchain
EOF
    exit 1
  fi
fi

if [[ ! -d "$METAL_DIR" ]]; then
  cat >&2 <<EOF
error: mlx-swift Metal source directory not found: $METAL_DIR
Run \`swift package resolve\` first or pass the metal source directory as the first argument.
EOF
  exit 1
fi

METAL_FLAGS=(
  -x metal
  -O2
  -fno-fast-math
  -Wno-c++17-extensions
  -Wno-c++20-extensions
  -mmacosx-version-min=26.0
)

METAL_VERSION="$("$METAL_BIN" --version 2>&1 | tr '\n' ' ')"

# Deterministic cache key over all .metal and .h files + compiler flags + compiler version + pinned mlx-swift version.
CACHE_KEY="$({
  printf 'mlx-swift=%s\n' "$PINNED_MLX_SWIFT_VERSION"
  printf 'metal-version=%s\n' "$METAL_VERSION"
  printf 'flags=%s\n' "${METAL_FLAGS[*]}"
  (
    cd "$METAL_DIR"
    find . -type f \( -name '*.metal' -o -name '*.h' \) -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256
  )
} | shasum -a 256 | awk '{print $1}')"

CACHE_DIR="$CACHE_ROOT/$CACHE_KEY"
OUT_METALLIB="$CACHE_DIR/default.metallib"

if [[ -f "$OUT_METALLIB" ]]; then
  printf '%s\n' "$OUT_METALLIB"
  exit 0
fi

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/saytype-mlx-metallib.XXXXXX")"
STAGED_METALLIB=""
trap 'rm -rf "$TMP_DIR"; if [[ -n "$STAGED_METALLIB" ]]; then rm -f "$STAGED_METALLIB"; fi' EXIT

METAL_FILES=()
while IFS= read -r file; do
  METAL_FILES+=("$file")
done < <(find "$METAL_DIR" -type f -name '*.metal' | LC_ALL=C sort)

if [[ "${#METAL_FILES[@]}" -eq 0 ]]; then
  echo "error: no .metal files found under $METAL_DIR" >&2
  exit 1
fi

PIDS=()
AIR_FILES=()
IDX=0
for src in "${METAL_FILES[@]}"; do
  rel="${src#"$METAL_DIR"/}"
  safe_name="$(printf '%s' "$rel" | tr '/.' '__')"
  air="$TMP_DIR/${IDX}_${safe_name}.air"
  AIR_FILES+=("$air")
  "$METAL_BIN" "${METAL_FLAGS[@]}" -I "$METAL_DIR" -c "$src" -o "$air" &
  PIDS+=("$!")
  IDX=$((IDX + 1))
done

FAILED=0
for pid in "${PIDS[@]}"; do
  if ! wait "$pid"; then
    FAILED=1
  fi
done

if [[ "$FAILED" -ne 0 ]]; then
  echo "error: one or more Metal shader compilations failed" >&2
  exit 1
fi

mkdir -p "$CACHE_DIR"
STAGED_METALLIB="$(mktemp "$CACHE_DIR/.default.metallib.XXXXXX")"
"$METALLIB_BIN" "${AIR_FILES[@]}" -o "$STAGED_METALLIB"
chmod 644 "$STAGED_METALLIB"
mv -f "$STAGED_METALLIB" "$OUT_METALLIB"
STAGED_METALLIB=""

printf '%s\n' "$OUT_METALLIB"
