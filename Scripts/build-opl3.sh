#!/bin/bash
# Rebuild the in-house OPL3 static library and pack it as a SwiftPM xcframework.
#
# Day-to-day swift build / swift test / scripts/bundle-app.sh do not need Rust.
# Run this only after the engine sources change.
#
# Toolchain recorded for the vendored binary:
#   rustc 1.97.1
#   cargo build --offline --release
#   [profile.release] opt-level = 3, panic = "unwind"
#   (panic must stay unwind: the C ABI uses catch_unwind)
#   no LTO
#
# Output: Vendor/Frameworks/OPL3.xcframework (gitignored, same as the other
# frameworks). The static archive must not add dynamic dependencies.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
ENGINE="${OPL3_ENGINE_DIR:-$(cd "$REPO/../synth_engine_making" && pwd)}"
HEADER="$ENGINE/crates/opl3/include/opl3.h"
OUT="$REPO/Vendor/Frameworks/OPL3.xcframework"

if [[ ! -f "$ENGINE/Cargo.toml" ]]; then
    echo "build-opl3: engine not found at $ENGINE" >&2
    exit 1
fi
if [[ ! -f "$HEADER" ]]; then
    echo "build-opl3: missing $HEADER" >&2
    exit 1
fi

echo "==> rustc $(rustc --version)"
echo "==> cargo build --offline --release (opt-level 3, panic=unwind)"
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
mkdir -p "$REPO/Vendor/Frameworks"
xcodebuild -create-xcframework \
    -library "$LIB" \
    -headers "$STAGE/headers" \
    -output "$OUT"

echo "==> $OUT"
file "$LIB"
