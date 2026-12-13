// SPDX-License-Identifier: GPL-3.0-or-later
// U12: project README (Gatekeeper first-open steps for the unsigned .dmg build).

# MIDIPlayer (Phase 1)

GPL-3.0-or-later original MIDI player for macOS 27+ (arm64, Swift 6 strict concurrency).
Four software backends (FluidSynth / OPL3 / MT-32 BYOR / AU), dot-matrix LCD, score view,
playlist queue with dirty-queue protection, WAV export. No Roland/Yamaha ROMs bundled.

## Run from source

```sh
swift run MidiPlayerApp
```

## Standalone build (U12)

```sh
sh Scripts/render-icon.sh        # AppIcon.icns + MidiDocument.icns (system iconutil only)
sh Scripts/bundle-app.sh         # dist/MIDIPlayer.app + dist/MIDIPlayer.dmg
```

The bundle is **ad-hoc signed** (`codesign --sign -`, no Apple Developer ID):
`plutil -lint`, `codesign --verify --deep --strict`, zero `/opt/homebrew` deps and
zero `.rom` payload are enforced inside `bundle-app.sh`.

## First open (Gatekeeper, ad-hoc build)

1. Open `dist/MIDIPlayer.dmg`, drag `MIDIPlayer.app` to `/Applications` (or Desktop).
2. **Do not double-click yet.** Right-click `MIDIPlayer.app` → **Open** → **Open**.
   (One-time approval for the ad-hoc signature; afterwards double-click works.)
3. If macOS says the app is damaged or unverifiable, run once in Terminal:
   `xattr -dr com.apple.quarantine /Applications/MIDIPlayer.app`
   then repeat step 2.
4. File associations (`.mid/.midi/.smf/.rmi/.kar`, Viewer/Alternate) activate on
   first launch; `.m3u8` is intentionally **not** claimed (in-app import only).
