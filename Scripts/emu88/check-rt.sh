#!/usr/bin/env bash
# Usage after Scripts/fetch-deps.sh:
#   Scripts/emu88/check-rt.sh /path/to/sc /path/to/cm "$HOME/Library/Application Support/MIDIPlayer/MT32ROMs"
# Pass extracted ROM directories. Missing models are skipped; no usable model fails.
set -euo pipefail
if [ "$#" -eq 0 ]; then echo "usage: $0 ROM_DIRECTORY [ROM_DIRECTORY ...]" >&2; exit 2; fi
root="$(cd "$(dirname "$0")/../.." && pwd)"
lib="$root/Vendor/Frameworks/Emu88.xcframework/macos-arm64"
hook="$root/Sources/CRTAllocHook"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
clang -O2 -include mach/mach_vm.h -I"$hook/include" -c "$hook/alloc_hook.c" -o "$tmp/hook.o"
src="$root/Vendor/src/gearmulator/source"
clang++ -std=c++20 -O2 -I"$lib/Headers" -I"$hook/include" \
    -I"$src" -I"$src/cpu" -I"$src/framework" -I"$src/ronaldo" -I"$src/ronaldo/88emu" \
    "$root/Scripts/emu88/rt-probe.cpp" \
    "$tmp/hook.o" "$lib/lib88emu.a" -framework CoreAudio -o "$tmp/probe"
"$tmp/probe" "$@"
