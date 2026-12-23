#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# U12: bundle a standalone Retro Music Player.app + .dmg (zero Homebrew deps).
# Order (v1.8 B4): release build (app + rmp) -> render-icon -> optional actool Assets.car
# -> Info.plist -> copy resources/dylibs -> install_name_tool @rpath fix
# -> zero-external-dep + zero-ROM audit -> codesign -> plutil/codesign verify
# -> hdiutil .dmg. Idempotent; safe to re-run.
# The app and standalone ZIP share one installer and Skill.
set -e
REPO="$(cd "$(dirname "$0")/.." && pwd)"
DIST="${MIDI_PLAYER_DIST:-$REPO/dist}"
# Keep release bundles inside the signed distribution media only. A loose
# .app in every version directory becomes a new Finder Open With candidate.
mkdir -p "$DIST"
DIST="$(cd "$DIST" && pwd)"
WORK="$(mktemp -d "$DIST/.rmp-package.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
case "$(basename "$DIST")" in test-*) TEST_DEFAULT=1 ;; *) TEST_DEFAULT=0 ;; esac
case "${MIDI_PLAYER_KEEP_APP:-$TEST_DEFAULT}" in
    0) APP="$WORK/Retro Music Player.app" ;;
    1) APP="$DIST/Retro Music Player.app" ;;
    *) echo 'MIDI_PLAYER_KEEP_APP must be 0 or 1' >&2; exit 1 ;;
esac
CONTENTS="$APP/Contents"
MACOS="$CONTENTS/MacOS"
RES="$CONTENTS/Resources"
FW="$CONTENTS/Frameworks"
DMG="$DIST/Retro Music Player.dmg"
BUNDLE_ID="${MIDI_PLAYER_BUNDLE_ID:-org.midiplayer.app}"
VERSION="${MIDI_PLAYER_VERSION:-$(cat "$REPO/VERSION" 2>/dev/null || echo 1.0)}"

echo "==> U12 bundle: $APP (id=$BUNDLE_ID v=$VERSION)"
mkdir -p "$DIST" "$MACOS" "$RES" "$FW"

# 1. Release build (GUI app + rmp CLI control client, same release).
swift build -c release --product MidiPlayerApp
swift build -c release --product rmp
for lang in zh-Hant en ja; do
    rm -f "$RES/$lang.lproj/Localizable.strings" "$RES/$lang.lproj/Localizable.stringsdict"
done
python3 "$REPO/Scripts/check-i18n.py"
xcrun xcstringstool compile "$REPO/Sources/MidiPlayerApp/Resources/Localizable.xcstrings" --output-directory "$RES"
for lang in zh-Hant en ja; do
    test -s "$RES/$lang.lproj/Localizable.strings" || { echo "Missing localization: $lang" >&2; exit 1; }
done
test -s "$RES/en.lproj/Localizable.stringsdict" || { echo "Missing English plurals" >&2; exit 1; }
cat > "$RES/zh-Hant.lproj/InfoPlist.strings" <<'STRINGS'
"CFBundleDisplayName" = "Retro Music Player";
"CFBundleName" = "Retro Music Player";
"Standard MIDI File" = "標準 MIDI 檔案";
"Karaoke MIDI" = "卡拉 OK MIDI 檔案";
"RIFF MIDI" = "RIFF MIDI 檔案";
"PC-98 PLAY5 Music Sequence" = "PC-98 PLAY5 音樂序列";
STRINGS
cat > "$RES/en.lproj/InfoPlist.strings" <<'STRINGS'
"CFBundleDisplayName" = "Retro Music Player";
"CFBundleName" = "Retro Music Player";
"Standard MIDI File" = "Standard MIDI File";
"Karaoke MIDI" = "Karaoke MIDI";
"RIFF MIDI" = "RIFF MIDI";
"PC-98 PLAY5 Music Sequence" = "PC-98 PLAY5 Music Sequence";
STRINGS
cat > "$RES/ja.lproj/InfoPlist.strings" <<'STRINGS'
"CFBundleDisplayName" = "Retro Music Player";
"CFBundleName" = "Retro Music Player";
"Standard MIDI File" = "標準 MIDI ファイル";
"Karaoke MIDI" = "カラオケ MIDI ファイル";
"RIFF MIDI" = "RIFF MIDI ファイル";
"PC-98 PLAY5 Music Sequence" = "PC-98 PLAY5 音楽シーケンス";
STRINGS
BIN="$REPO/.build/release/MidiPlayerApp"
test -x "$BIN" || { echo "release binary missing: $BIN"; exit 1; }
RMP_BIN="$REPO/.build/release/rmp"
test -x "$RMP_BIN" || { echo "release rmp binary missing: $RMP_BIN"; exit 1; }

# 2. Icons (always via iconutil; actool only if a .icon master exists).
sh "$REPO/Scripts/render-icon.sh" "$REPO/Design/AppIcon"
cp "$REPO/Design/AppIcon/AppIcon.icns" "$RES/AppIcon.icns"
cp "$REPO/Design/AppIcon/MidiDocument.icns" "$RES/MidiDocument.icns"
ACTOOL_NOTE="pure-.icns fallback (no Design/AppIcon/AppIcon.icon master)"
if [ -f "$REPO/Design/AppIcon/AppIcon.icon" ] && command -v actool >/dev/null 2>&1; then
    echo "==> actool: attempting Assets.car from AppIcon.icon"
    if xcrun actool --output-format human-readable --compile "$RES" \
        --platform macosx --minimum-deployment-target 27.0 \
        "$REPO/Design/AppIcon/AppIcon.icon" 2>&1 | tail -5; then
        ACTOOL_NOTE="Assets.car compiled from AppIcon.icon via actool"
    else
        echo "actool compile failed; continuing with pure .icns (spec allows fallback)"
    fi
else
    echo "==> actool: $ACTOOL_NOTE"
fi
echo "$ACTOOL_NOTE" > "$DIST/actool-note.txt"

# 3. Info.plist (CFBundleIconFile + CFBundleIconName + document types, no .m3u8).
cat > "$CONTENTS/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleLocalizations</key><array><string>zh-Hant</string><string>en</string><string>ja</string></array>
    <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
    <key>CFBundleName</key><string>Retro Music Player</string>
    <key>CFBundleDisplayName</key><string>Retro Music Player</string>
    <key>CFBundleExecutable</key><string>MIDIPlayer</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleSignature</key><string>????</string>
    <key>CFBundleVersion</key><string>$VERSION</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleIconName</key><string>AppIcon</string>
    <key>LSMinimumSystemVersion</key><string>27.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key><string>MIDI Audio</string>
            <key>CFBundleTypeRole</key><string>Viewer</string>
            <key>LSHandlerRank</key><string>Alternate</string>
            <key>LSItemContentTypes</key><array><string>public.midi-audio</string></array>
            <key>CFBundleTypeExtensions</key><array><string>mid</string><string>midi</string></array>
            <key>CFBundleTypeIconFile</key><string>MidiDocument</string>
        </dict>
        <dict>
            <key>CFBundleTypeName</key><string>Standard MIDI File</string>
            <key>CFBundleTypeRole</key><string>Viewer</string>
            <key>LSHandlerRank</key><string>Alternate</string>
            <key>LSItemContentTypes</key><array><string>org.midiplayer.smf</string></array>
            <key>CFBundleTypeExtensions</key><array><string>smf</string></array>
            <key>CFBundleTypeIconFile</key><string>MidiDocument</string>
        </dict>
        <dict>
            <key>CFBundleTypeName</key><string>RIFF MIDI</string>
            <key>CFBundleTypeRole</key><string>Viewer</string>
            <key>LSHandlerRank</key><string>Alternate</string>
            <key>LSItemContentTypes</key><array><string>org.midiplayer.rmi</string></array>
            <key>CFBundleTypeExtensions</key><array><string>rmi</string></array>
            <key>CFBundleTypeIconFile</key><string>MidiDocument</string>
        </dict>
        <dict>
            <key>CFBundleTypeName</key><string>Karaoke MIDI</string>
            <key>CFBundleTypeRole</key><string>Viewer</string>
            <key>LSHandlerRank</key><string>Alternate</string>
            <key>LSItemContentTypes</key><array><string>org.midiplayer.kar</string></array>
            <key>CFBundleTypeExtensions</key><array><string>kar</string></array>
            <key>CFBundleTypeIconFile</key><string>MidiDocument</string>
        </dict>
        <dict>
            <key>CFBundleTypeName</key><string>PLAY5 Music Sequence</string>
            <key>CFBundleTypeRole</key><string>Viewer</string>
            <key>LSHandlerRank</key><string>Alternate</string>
            <key>LSItemContentTypes</key><array><string>org.midiplayer.play5</string></array>
            <key>CFBundleTypeExtensions</key><array><string>m</string></array>
            <key>CFBundleTypeIconFile</key><string>MidiDocument</string>
        </dict>
    </array>
    <key>UTImportedTypeDeclarations</key>
    <array>
        <dict>
            <key>UTTypeIdentifier</key><string>org.midiplayer.smf</string>
            <key>UTTypeDescription</key><string>Standard MIDI File</string>
            <key>UTTypeConformsTo</key><array><string>public.midi-audio</string><string>public.data</string></array>
            <key>UTTypeTagSpecification</key>
            <dict><key>public.filename-extension</key><array><string>smf</string></array></dict>
        </dict>
        <dict>
            <key>UTTypeIdentifier</key><string>org.midiplayer.rmi</string>
            <key>UTTypeDescription</key><string>RIFF MIDI</string>
            <key>UTTypeConformsTo</key><array><string>public.midi-audio</string><string>public.data</string></array>
            <key>UTTypeTagSpecification</key>
            <dict><key>public.filename-extension</key><array><string>rmi</string></array></dict>
        </dict>
        <dict>
            <key>UTTypeIdentifier</key><string>org.midiplayer.kar</string>
            <key>UTTypeDescription</key><string>Karaoke MIDI</string>
            <key>UTTypeConformsTo</key><array><string>public.midi-audio</string><string>public.data</string></array>
            <key>UTTypeTagSpecification</key>
            <dict><key>public.filename-extension</key><array><string>kar</string></array></dict>
        </dict>
        <dict>
            <key>UTTypeIdentifier</key><string>org.midiplayer.play5</string>
            <key>UTTypeDescription</key><string>PLAY5 Music Sequence</string>
            <key>UTTypeConformsTo</key><array><string>public.data</string></array>
            <key>UTTypeTagSpecification</key>
            <dict><key>public.filename-extension</key><array><string>m</string></array></dict>
        </dict>
    </array>
</dict>
</plist>
PLIST

# Local audition builds should not compete with the installed app in Finder.
# Override with MIDI_PLAYER_TEST_BUILD=0 to test real file associations.
case "${MIDI_PLAYER_TEST_BUILD:-$TEST_DEFAULT}" in
    1) plutil -remove CFBundleDocumentTypes "$CONTENTS/Info.plist"
       plutil -remove UTImportedTypeDeclarations "$CONTENTS/Info.plist" ;;
    0) ;;
    *) echo 'MIDI_PLAYER_TEST_BUILD must be 0 or 1' >&2; exit 1 ;;
esac

# 4. Executable + resources + frameworks.
cp "$BIN" "$MACOS/MIDIPlayer"
chmod +x "$MACOS/MIDIPlayer"
cp "$RMP_BIN" "$MACOS/rmp"
chmod +x "$MACOS/rmp"
INSTALLER="$RES/RMPInstaller"
mkdir -p "$INSTALLER/retro-music-player"
cp "$REPO/Scripts/install-rmp.sh" "$INSTALLER/install.sh"
cp "$REPO/Skills/retro-music-player/SKILL.md" "$INSTALLER/retro-music-player/"
if [ "${MIDI_PLAYER_GU4:-0}" = 1 ]; then
    python3 "$REPO/Scripts/gu-voices.py" "$RES/GeneralUser-GS.sf2"
    echo "155fa704e355e14622bb2507fa6f9d509ad8b2e4a0afc1e53a440a92e193ab95  $RES/GeneralUser-GS.sf2" | shasum -a 256 -c -
else
    cp "$REPO/Vendor/SoundFonts/GeneralUser-GS.sf2" "$RES/GeneralUser-GS.sf2"
fi
cp "$REPO/THIRD_PARTY_LICENSES.md" "$RES/THIRD_PARTY_LICENSES.md"
cp "$REPO/LICENSE" "$RES/LICENSE.txt"
# SwiftPM resource bundles (Bundle.module), e.g. YMFM262 dmxopl.wopl.
for b in "$REPO"/.build/release/*.bundle; do
    [ -d "$b" ] || continue
    rm -rf "$RES/$(basename "$b")"
    cp -R "$b" "$RES/"
done
# Copy ONLY the dylibs the app links (explicit allowlist — never glob
# Vendor/Frameworks, or stale cached dependencies would be bundled by
# accident). Clear $FW first so dylibs from a previous bundle cannot linger.
rm -rf "$FW"; mkdir -p "$FW"
for f in "$REPO"/Vendor/Frameworks/FluidSynth.xcframework/macos-arm64/*.dylib; do
    test -f "$f" || { echo "missing FluidSynth dylib: $f" >&2; exit 1; }
    cp "$f" "$FW/"
done
# install_name_tool: point the executable + dylibs at the bundled Frameworks.
for d in "$FW"/*.dylib; do
    name="$(basename "$d")"
    install_name_tool -id "@executable_path/../Frameworks/$name" "$d"
done
# Point @rpath deps at the bundled Frameworks (MIDIPlayer and rmp alike).
for exe in "$MACOS/MIDIPlayer" "$MACOS/rmp"; do
    for fwlib in "$FW"/*.dylib; do
        lib="$(basename "$fwlib")"
        install_name_tool -change "@rpath/$lib" "@executable_path/../Frameworks/$lib" "$exe" || true
    done
done
# Add an rpath fallback as well (harmless if already present).
install_name_tool -add_rpath "@executable_path/../Frameworks" "$MACOS/MIDIPlayer" 2>/dev/null || true
install_name_tool -add_rpath "@executable_path/../Frameworks" "$MACOS/rmp" 2>/dev/null || true

# 5. Audits (fail the bundle on violation).
echo "==> otool audit (must show zero /opt/homebrew, /usr/local, absolute repo paths)"
if otool -L "$MACOS/MIDIPlayer" | tail -n +2 | grep -E "/opt/homebrew|/usr/local|/Users/" ; then
    echo "FAIL: external/absolute dylib path in executable"; exit 1
fi
if otool -L "$MACOS/rmp" | tail -n +2 | grep -E "/opt/homebrew|/usr/local|/Users/" ; then
    echo "FAIL: external/absolute dylib path in rmp"; exit 1
fi
for d in "$FW"/*.dylib; do
    if otool -L "$d" | tail -n +2 | grep -E "/opt/homebrew|/usr/local|/Users/"; then
        echo "FAIL: external path in $d"; exit 1
    fi
done
echo "otool audit: clean"
echo "==> ROM audit (zero .rom/.ROM inside .app)"
if find "$APP" -iname "*.rom" -o -iname "*.ROM" | grep -q .; then
    find "$APP" -iname "*.rom" -o -iname "*.ROM"
    echo "FAIL: ROM file inside .app"; exit 1
fi
echo "ROM audit: clean"

# 5b. Scrub the builder's home directory from build-path strings (Swift #file,
# debug paths, vendored dylib __FILE__ strings). Same-length replacement, so no
# offsets or load commands move; runs before signing. Fails the bundle if any
# trace of $HOME remains.
echo "==> scrub build paths"
python3 - "$APP" "$HOME" <<'PY'
import os, sys
app, home = sys.argv[1], sys.argv[2].rstrip("/").encode()
if len(home) < 8:
    sys.exit(0)  # nothing meaningful to hide (e.g. HOME=/root)
repl = b"/Users/" + b"b" * (len(home) - len(b"/Users/")) if home.startswith(b"/Users/") \
    else b"/home/" + b"b" * (len(home) - len(b"/home/"))
changed = 0
for root, _, files in os.walk(app):
    for name in files:
        path = os.path.join(root, name)
        if os.path.islink(path) or name.endswith((".sf2", ".png", ".icns")):
            continue
        with open(path, "rb") as fh:
            data = fh.read()
        if home in data:
            with open(path, "wb") as fh:
                fh.write(data.replace(home, repl))
            changed += 1
print(f"scrubbed {changed} file(s)")
PY
if grep -rIl -F -- "$HOME" "$APP" >/dev/null 2>&1 || grep -rl -a -F -- "$HOME" "$APP" --exclude='*.sf2' 2>/dev/null | grep -q .; then
    echo "FAIL: home-directory path still present in $APP"; exit 1
fi
echo "path scrub: clean"

# 6. Ad-hoc sign inside-out, then verify.
find "$FW" -name "*.dylib" -exec codesign --force --sign - {} \;
codesign --force --sign - "$MACOS/rmp"
codesign --force --sign - "$APP"
plutil -lint "$CONTENTS/Info.plist"
codesign --verify --deep --strict "$APP"
echo "codesign verify: ok"

# 7. .dmg (drag-install layout via a temp folder).
STAGE="$WORK/dmg-stage"
rm -f "$DMG"
mkdir "$STAGE"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications" || true
hdiutil create -volname "Retro Music Player" -srcfolder "$STAGE" -ov -format UDZO "$DMG"
echo "==> done: $DMG"

# Keep the signed bundle intact, including executable permissions and symlinks.
ZIP="$DIST/RMP-CLI-Skill.zip"
KIT="$WORK/RMP-CLI-Skill"
ditto "$INSTALLER" "$KIT"
cp "$REPO/Skills/INSTALL.md" "$KIT/"
ditto "$APP" "$KIT/Retro Music Player.app"
(
    cd "$KIT"
    shasum -a 256 INSTALL.md install.sh retro-music-player/SKILL.md \
        "Retro Music Player.app/Contents/MacOS/rmp" \
        "Retro Music Player.app/Contents/MacOS/MIDIPlayer" > SHA256SUMS
)
ditto -c -k --keepParent --norsrc "$KIT" "$WORK/kit.zip"
mv -f "$WORK/kit.zip" "$ZIP"
echo "==> CLI + Skill installer: $ZIP"
