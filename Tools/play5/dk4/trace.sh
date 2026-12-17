#!/bin/bash
# Emit per-tick YM register writes from the sibling MIDI Player build.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
player=${PLAYER:-"$here/../../.."}
build=${BUILD:-"$player/.build"}
r="$build/out/Products/Release"
ym="$player/Vendor/Frameworks/YMFM.xcframework/macos-arm64"
if [ "$#" -lt 1 ]; then echo 'usage: bash trace.sh FILE.M ...' >&2; exit 2; fi
swift build --package-path "$player" --scratch-path "$build" -c release --product midi-cli >&2
work=$(mktemp -d)
trap 'rm -f "$work/trace"; rmdir "$work"' EXIT
swiftc -O -I "$r" -I "$player/Sources/CYMFM" -I "$ym/Headers" \
 "$here/main.swift" "$player/Sources/MidiBackends/OPNA/DK4ChipDriver.swift" \
 "$r/MidiEngineCore.o" "$ym/libymfm.a" -lc++ -o "$work/trace"
"$work/trace" "$@"
