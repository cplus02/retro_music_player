#!/bin/bash
# Rebuild the in-house OPL3 static library and pack it as a SwiftPM xcframework.
#
# The prebuilt result is TRACKED in this repository (Binaries/OPL3.xcframework),
# so swift build / swift test / Scripts/bundle-app.sh and Scripts/fetch-deps.sh
# never need Rust or the engine sources. Run this script only when you have the
# engine source tree and want to replace the committed binary:
#   OPL3_ENGINE_DIR=/path/to/engine bash Scripts/build-opl3.sh
#
# Toolchain recorded for the vendored binary:
#   rustc 1.97.1
#   cargo build --offline --release
#   [profile.release] opt-level = 3, panic = "unwind"
#   (panic must stay unwind: the C ABI uses catch_unwind)
#   no LTO
#
# Output: Binaries/OPL3.xcframework (committed, unlike the Vendor/ frameworks).
# The static archive must not add dynamic dependencies. Build paths are remapped
# so the committed binary carries no local user or home-directory paths.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
ENGINE_DEFAULT="$REPO/../synth_engine_making"
ENGINE="${OPL3_ENGINE_DIR:-$ENGINE_DEFAULT}"
HEADER="$ENGINE/crates/opl3/include/opl3.h"
OUT="$REPO/Binaries/OPL3.xcframework"

if [[ ! -f "$ENGINE/Cargo.toml" ]]; then
    echo "build-opl3: engine source not found at $ENGINE" >&2
    echo "build-opl3: not needed for normal builds; the prebuilt binary is" >&2
    echo "build-opl3: committed at Binaries/OPL3.xcframework." >&2
    echo "build-opl3: to rebuild it, set OPL3_ENGINE_DIR to the engine source tree." >&2
    exit 1
fi
ENGINE="$(cd "$ENGINE" && pwd)"
if [[ ! -f "$HEADER" ]]; then
    echo "build-opl3: missing $HEADER" >&2
    exit 1
fi

echo "==> rustc $(rustc --version)"
echo "==> cargo build --offline --release (opt-level 3, panic=unwind)"
RUSTFLAGS="${RUSTFLAGS:-} --remap-path-prefix=$ENGINE=/opl3-src --remap-path-prefix=$HOME/.cargo=/cargo --remap-path-prefix=$HOME/.rustup=/rustup" \
    cargo build --offline --release --manifest-path "$ENGINE/Cargo.toml"

LIB="$ENGINE/target/release/libopl3.a"
if [[ ! -f "$LIB" ]]; then
    echo "build-opl3: missing $LIB" >&2
    exit 1
fi

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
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
