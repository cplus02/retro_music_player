#!/bin/bash
# Build Binaries/OPL3.xcframework: the in-house OPL3 FM engine (MIT), as an
# arm64 static library with its C header.
#
# Reproducible release profile (declared in Engines/opl3/Cargo.toml):
#   rustc 1.97.1, cargo build --offline --release
#   opt-level 3
#   panic = unwind (must stay unwind: the C ABI uses catch_unwind)
#   no LTO
#
# Output: Binaries/OPL3.xcframework (committed, unlike the Vendor/ frameworks).
# The static archive must not add dynamic dependencies. Build paths are remapped
# so the committed binary carries no local user or home-directory paths.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
ENGINE_DEFAULT="$REPO/Engines/opl3"
ENGINE="${OPL3_ENGINE_DIR:-$ENGINE_DEFAULT}"
HEADER="$ENGINE/crates/opl3/include/opl3.h"
OUT="$REPO/Binaries/OPL3.xcframework"

if [[ ! -f "$ENGINE/Cargo.toml" ]]; then
    echo "build-opl3: engine source not found at $ENGINE" >&2
    echo "build-opl3: set OPL3_ENGINE_DIR to the engine source tree." >&2
    exit 1
fi
ENGINE="$(cd "$ENGINE" && pwd)"
if [[ ! -f "$HEADER" ]]; then
    echo "build-opl3: missing $HEADER" >&2
    exit 1
fi

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
TARGET_DIR="${OPL3_TARGET_DIR:-$STAGE/target}"

echo "==> rustc $(rustc --version)"
echo "==> source: $ENGINE"
echo "==> cargo build --offline --release (opt-level 3, panic=unwind)"
RUSTFLAGS="${RUSTFLAGS:-} --remap-path-prefix=$ENGINE=/opl3-src --remap-path-prefix=$HOME/.cargo=/cargo --remap-path-prefix=$HOME/.rustup=/rustup" \
    cargo build --offline --release --manifest-path "$ENGINE/Cargo.toml" --target-dir "$TARGET_DIR"

LIB="$TARGET_DIR/release/libopl3.a"
if [[ ! -f "$LIB" ]]; then
    echo "build-opl3: missing $LIB" >&2
    exit 1
fi

mkdir -p "$STAGE/headers"
cp "$HEADER" "$STAGE/headers/opl3.h"

rm -rf "$OUT"
mkdir -p "$REPO/Binaries"
xcodebuild -create-xcframework \
    -library "$LIB" \
    -headers "$STAGE/headers" \
    -output "$OUT"

echo "==> $OUT"
file "$LIB"
