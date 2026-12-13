#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# U12: render AppIcon.icns + MidiDocument.icns from the canonical master.
# Zero Homebrew deps: uses only macOS built-ins (swift, iconutil, sips).
# Idempotent: preserves curated Design/AppIcon/AppIcon.iconset PNGs by default;
# pass --regenerate-app-icon to re-render AppIcon via generate-icon.swift.
set -eu
REGEN_APP=0
if [ "${1:-}" = "--regenerate-app-icon" ]; then
    REGEN_APP=1
    shift
fi
REPO="$(cd "$(dirname "$0")/.." && pwd)"
MASTER="$REPO/Design/AppIcon"
OUT="${1:-$REPO/Design/AppIcon}"
mkdir -p "$OUT"

# 1. Rasterize document icon (and AppIcon only when missing or explicitly requested).
if [ "$REGEN_APP" -eq 1 ] || [ ! -f "$MASTER/AppIcon.iconset/icon_512x512@2x.png" ]; then
    swift "$REPO/Scripts/generate-icon.swift" "$MASTER"
else
    swift "$REPO/Scripts/generate-icon.swift" --document-only "$MASTER"
    if [ ! -f "$MASTER/AppIcon-1024.png" ] || ! cmp -s "$MASTER/AppIcon.iconset/icon_512x512@2x.png" "$MASTER/AppIcon-1024.png"; then
        cp "$MASTER/AppIcon.iconset/icon_512x512@2x.png" "$MASTER/AppIcon-1024.png"
    fi
fi

# 2. Build .icns files with the system iconutil (no actool needed here).
iconutil -c icns "$MASTER/AppIcon.iconset" -o "$OUT/AppIcon.icns"
iconutil -c icns "$MASTER/MidiDocument.iconset" -o "$OUT/MidiDocument.icns"

# 3. Report (sizes + transparency check).
echo "render-icon: wrote $OUT/AppIcon.icns + $OUT/MidiDocument.icns"
ls -lh "$OUT/AppIcon.icns" "$OUT/MidiDocument.icns"
sips -g pixelWidth -g pixelHeight "$MASTER/AppIcon-1024.png" | head -4
