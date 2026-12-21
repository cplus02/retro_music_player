#!/bin/bash
# Build Vendor/Frameworks/YMFM.xcframework: ymfm's YM2203 and YMF262 behind
# the C facades in Scripts/ymfm/, as an arm64 static library. The OPNA
# backend (PLAY5 .M playback) links the YM2203 (cym2203). The single-FM
# (OPL3) engine links the YMF262 through the register-level cymf262 facade
# (Scripts/ymfm/cymf262.*); Swift-side WOPL parsing / register planning /
# voice allocation live in Sources/MidiBackends/YMFM262/. A stale framework
# built from the retired cymfmidi/ymfmidi facade fails to link (missing
# cymf262_* symbols) and this script additionally refuses to ship one
# (see the symbol check below).
#
# ymfm is BSD-3-Clause, (c) 2021 Aaron Giles. Source is pinned by commit and
# verified by SHA-256. Day-to-day swift build does not need network: run this
# only when the pin changes or Vendor/ was cleaned (fetch-deps.sh --clean).
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$(cd "$REPO/Scripts/ymfm" && pwd)"
OUT="$REPO/Vendor/Frameworks/YMFM.xcframework"

# ^ official (https://github.com/aaronsgiles/ymfm, branch main)
YMFM_COMMIT="7c14828549bcfc0fde5347aa32518eb25386d68b"
YMFM_URL="https://github.com/aaronsgiles/ymfm/archive/$YMFM_COMMIT.tar.gz"
# ^ measured-20261215 (GitHub publishes no source hash; commit-anchored)
YMFM_SHA256="d7d4d005bbf0b26ee00eae20609db08b5775e9071e1f47e79e1f1d0d53e10460"

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT

if [[ -n "${YMFM_TARBALL:-}" ]]; then
    # Offline rebuilds: a pre-downloaded archive at the pinned commit.
    cp "$YMFM_TARBALL" "$STAGE/ymfm.tar.gz"
else
    curl -fsSL --retry 3 --retry-delay 2 -o "$STAGE/ymfm.tar.gz" "$YMFM_URL"
fi
echo "$YMFM_SHA256  $STAGE/ymfm.tar.gz" | shasum -a 256 --check --quiet -
tar -xzf "$STAGE/ymfm.tar.gz" -C "$STAGE"
YSRC="$STAGE/ymfm-$YMFM_COMMIT/src"
if [[ ! -f "$YSRC/ymfm_opn.cpp" ]]; then
    echo "build-ymfm: archive layout changed (no src/ymfm_opn.cpp)" >&2
    exit 1
fi
# Every non-upstream translation unit is committed under Scripts/ymfm/;
# fail loudly (not silently skip) if a clean checkout is missing one.
for required in "$SRC/cym2203.cpp" "$SRC/cym2203.h" "$SRC/cymf262.cpp" "$SRC/cymf262.h"; do
    if [[ ! -f "$required" ]]; then
        echo "build-ymfm: required vendored file missing: $required" >&2
        exit 1
    fi
done
if [[ -e "$SRC/cymfmidi.cpp" || -e "$SRC/cymfmidi.h" || -d "$SRC/ymfmidi" ]]; then
    echo "build-ymfm: retired cymfmidi/ymfmidi facade still present under Scripts/ymfm/; remove it (cymf262 is the shipped facade)" >&2
    exit 1
fi

echo "==> clang++ $(clang++ --version | head -1)"
BUILD="$STAGE/build"
mkdir -p "$BUILD"
# ymfm_opn.cpp instantiates the OPNA/OPNB classes too, which need the ADPCM
# engine; the linker never reaches that code from ym2203.
for tu in "$SRC/cym2203.cpp" "$SRC/cymf262.cpp" "$YSRC/ymfm_opn.cpp" "$YSRC/ymfm_opl.cpp" "$YSRC/ymfm_pcm.cpp" "$YSRC/ymfm_ssg.cpp" \
    "$YSRC/ymfm_misc.cpp" "$YSRC/ymfm_adpcm.cpp"; do
    clang++ -std=c++17 -O2 -arch arm64 -mmacosx-version-min=27.0 -ffunction-sections -fdata-sections \
        -isystem "$YSRC" -I "$SRC" -c "$tu" -o "$BUILD/$(basename "${tu%.cpp}").o"
done
libtool -static -no_warning_for_no_symbols -o "$BUILD/libymfm.a" "$BUILD"/*.o

# Refuse a stale/wrong archive: it must expose the register-level cymf262
# facade, and must not resurrect the removed cymfmidi/OPLPlayer driver. (A
# stale prebuilt framework additionally fails Swift linking on the missing
# cymf262_* symbols; this check keeps build-ymfm itself honest.)
symbols="$(nm -g "$BUILD/libymfm.a" 2>/dev/null || true)"
if ! grep -q "cymf262_" <<<"$symbols"; then
    echo "build-ymfm: libymfm.a does not expose cymf262_* symbols (stale/wrong build)" >&2
    exit 1
fi
if ! grep -q "cymf262_silent_mask" <<<"$symbols"; then
    echo "build-ymfm: libymfm.a does not expose cymf262_silent_mask (stale framework missing the read-only carrier query)" >&2
    exit 1
fi
if grep -q "cymfmidi_" <<<"$symbols" || grep -q "OPLPlayer" <<<"$symbols"; then
    echo "build-ymfm: libymfm.a still exposes the retired cymfmidi/OPLPlayer driver" >&2
    exit 1
fi

mkdir -p "$STAGE/headers"
cp "$SRC/cym2203.h" "$SRC/cymf262.h" "$STAGE/headers/"

rm -rf "$OUT"
mkdir -p "$REPO/Vendor/Frameworks"
xcodebuild -create-xcframework \
    -library "$BUILD/libymfm.a" \
    -headers "$STAGE/headers" \
    -output "$OUT"

if find "$OUT" -name 'cymfmidi.h' -o -name 'player.h' -o -name 'patches.h' | grep -q .; then
    echo "build-ymfm: $OUT ships retired cymfmidi/ymfmidi headers" >&2
    exit 1
fi
if ! find "$OUT" -name 'cymf262.h' | grep -q . || ! find "$OUT" -name 'cym2203.h' | grep -q .; then
    echo "build-ymfm: $OUT missing cymf262.h/cym2203.h headers" >&2
    exit 1
fi
if ! grep -q "cymf262_silent_mask" "$(find "$OUT" -name 'cymf262.h' | head -1)"; then
    echo "build-ymfm: shipped cymf262.h does not declare cymf262_silent_mask (stale header)" >&2
    exit 1
fi

echo "==> $OUT"
file "$BUILD/libymfm.a"
