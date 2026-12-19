#!/usr/bin/env bash
# ============================================================================
# S01 — Fetch, verify, and build all native dependencies from source.
#
# Produces (arm64, macOS 27+, no Homebrew linkage):
#   Vendor/Frameworks/FluidSynth.xcframework
#   Vendor/Frameworks/MT32Emu.xcframework
#   Vendor/Frameworks/ADLMIDI.xcframework
#   Vendor/SoundFonts/GeneralUser-GS.sf2 (+ LICENSE)
#
# LICENSE POSTURE (user decision 2026-12-12): the app is GPL-3.0-or-later
# (see /LICENSE), so libADLMIDI's GPL-3.0+ core is permitted. The GPL
# tripwire below therefore exempts ADLMIDI sources explicitly and loudly,
# while still guarding every other dep. Emulator set stays minimal
# (Nuked/Opal/Java/ESFMu/YMFM) for binary size; E22 uses Nuked OPL3 only.
#
# Usage:
#   bash Scripts/fetch-deps.sh [--force] [--clean] [--jobs N]
#     --force   rebuild everything (ignore stamps)
#     --clean   wipe build outputs (keeps downloaded archives) and rebuild
#     --jobs N  parallel build jobs (default: hw.ncpu)
#
# Idempotent: per-dep stamps in Vendor/build/.stamps record the deps.lock
# hash; unchanged deps are skipped. Requires: curl, shasum, cmake,
# xcodebuild, patch, unzip, otool, file. macOS /bin/bash 3.2 compatible.
# ============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
LOCK="$SCRIPT_DIR/deps.lock"
# shellcheck source=deps.lock
. "$LOCK"

VENDOR="$ROOT/Vendor"
SOURCES="$VENDOR/sources"      # downloaded archives (cache)
SRCROOT="$VENDOR/src"          # extracted sources
BUILD="$VENDOR/build"          # per-dep build dirs
PREFIX="$VENDOR/prefix"        # transitive STATIC deps install here
FRAMEWORKS="$VENDOR/Frameworks"
SOUNDFONTS="$VENDOR/SoundFonts"
STAMPS="$BUILD/.stamps"

ARCH="arm64"
DEPLOYMENT_TARGET="27.0"
JOBS="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"
FORCE=0
CLEAN=0

while [ $# -gt 0 ]; do
  case "$1" in
    --force) FORCE=1; shift ;;
    --clean) CLEAN=1; shift ;;
    --jobs) JOBS="$2"; shift 2 ;;
    -h|--help) sed -n '2,/^# ===/p' "$0"; exit 0 ;;
    *) echo "unknown flag: $1" >&2; exit 2 ;;
  esac
done

# --- logging ----------------------------------------------------------------
info() { printf '[fetch-deps] %s\n' "$*"; }
err()  { printf '[fetch-deps] ERROR: %s\n' "$*" >&2; }
die()  { err "$*"; exit 1; }
need_tool() {
  command -v "$1" >/dev/null 2>&1 || die "required tool missing: $1"
}
need_tool curl; need_tool shasum; need_tool cmake; need_tool xcodebuild
need_tool patch; need_tool unzip; need_tool otool; need_tool file; need_tool nm
need_tool sysctl; need_tool find; need_tool tar; need_tool ar

# Hermetic builds: pkg-config must see ONLY our prefix (never /opt/homebrew).
export PKG_CONFIG_LIBDIR="$PREFIX/lib/pkgconfig"

if [ "$CLEAN" = 1 ]; then
  info "cleaning build outputs (keeping $SOURCES)"
  rm -rf "$SRCROOT" "$BUILD" "$PREFIX" "$FRAMEWORKS" "$SOUNDFONTS"
  FORCE=1
fi
mkdir -p "$SOURCES" "$SRCROOT" "$BUILD" "$PREFIX" "$FRAMEWORKS" "$SOUNDFONTS" "$STAMPS"

# --- stamps -----------------------------------------------------------------
lock_hash() { shasum -a 256 "$LOCK" | cut -d' ' -f1; }
is_done() {
  [ "$FORCE" = 0 ] && [ -f "$STAMPS/$1" ] && [ "$(cat "$STAMPS/$1")" = "$(lock_hash)" ]
}
mark_done() { lock_hash > "$STAMPS/$1"; }

# --- fetch + verify ----------------------------------------------------------
fetch() { # name url sha256 filename
  local name="$1" url="$2" sha="$3" out="$SOURCES/$4"
  if [ ! -f "$out" ]; then
    info "[$name] downloading $url"
    curl -fsSL --retry 3 --retry-delay 2 -o "$out.tmp" "$url"
    mv "$out.tmp" "$out"
  else
    info "[$name] using cached $out"
  fi
  info "[$name] verifying sha256"
  local actual
  actual="$(shasum -a 256 "$out" | cut -d' ' -f1)"
  if [ "$actual" != "$sha" ]; then
    err "[$name] SHA256 MISMATCH"
    err "  expected: $sha"
    err "  actual:   $actual"
    err "If upstream re-packed the archive, verify the new hash out-of-band,"
    err "then update Scripts/deps.lock."
    return 1
  fi
}

extract() { # archive srcdir
  rm -rf "$2"; mkdir -p "$2"
  tar -xf "$1" -C "$2" --strip-components=1
}

cmake_common() {
  echo "-DCMAKE_BUILD_TYPE=Release"
  echo "-DCMAKE_INSTALL_PREFIX=$PREFIX"
  echo "-DCMAKE_OSX_ARCHITECTURES=$ARCH"
  echo "-DCMAKE_OSX_DEPLOYMENT_TARGET=$DEPLOYMENT_TARGET"
  echo "-DCMAKE_PREFIX_PATH=$PREFIX"
  echo "-DCMAKE_IGNORE_PATH=/opt/homebrew"
  echo "-DCMAKE_POLICY_VERSION_MINIMUM=3.5"
  echo "-DCMAKE_EXPORT_COMPILE_COMMANDS=ON"
  echo "-DCMAKE_POSITION_INDEPENDENT_CODE=ON"
}

# Transitive deps must be static-only: fail if any .dylib appears in $PREFIX.
assert_prefix_static() { # name
  if find "$PREFIX/lib" -name '*.dylib' -o -name '*.so' 2>/dev/null | grep -q .; then
    err "[$1] built a SHARED lib into the static prefix:"
    find "$PREFIX/lib" -name '*.dylib' -o -name '*.so' >&2
    return 1
  fi
}

# --- transitive static deps (order matters) ----------------------------------
build_ogg() {
  is_done ogg && { info "[ogg] up to date"; return 0; }
  fetch ogg "$OGG_URL" "$OGG_SHA256" "libogg-$OGG_VERSION.tar.gz"
  extract "$SOURCES/libogg-$OGG_VERSION.tar.gz" "$SRCROOT/ogg"
  cmake -S "$SRCROOT/ogg" -B "$BUILD/ogg" $(cmake_common) \
    -DBUILD_SHARED_LIBS=OFF -DINSTALL_DOCS=OFF
  cmake --build "$BUILD/ogg" -j "$JOBS"
  cmake --install "$BUILD/ogg" --prefix "$PREFIX"
  assert_prefix_static ogg
  mark_done ogg
}

build_vorbis() {
  is_done vorbis && { info "[vorbis] up to date"; return 0; }
  fetch vorbis "$VORBIS_URL" "$VORBIS_SHA256" "libvorbis-$VORBIS_VERSION.tar.xz"
  extract "$SOURCES/libvorbis-$VORBIS_VERSION.tar.xz" "$SRCROOT/vorbis"
  cmake -S "$SRCROOT/vorbis" -B "$BUILD/vorbis" $(cmake_common) \
    -DBUILD_SHARED_LIBS=OFF
  cmake --build "$BUILD/vorbis" -j "$JOBS"
  cmake --install "$BUILD/vorbis" --prefix "$PREFIX"
  assert_prefix_static vorbis
  mark_done vorbis
}

build_flac() {
  is_done flac && { info "[flac] up to date"; return 0; }
  fetch flac "$FLAC_URL" "$FLAC_SHA256" "flac-$FLAC_VERSION.tar.xz"
  extract "$SOURCES/flac-$FLAC_VERSION.tar.xz" "$SRCROOT/flac"
  # Libraries only (BSD); the GPL'd flac/metaflac CLI tools are never built.
  cmake -S "$SRCROOT/flac" -B "$BUILD/flac" $(cmake_common) \
    -DBUILD_SHARED_LIBS=OFF -DBUILD_TESTING=OFF \
    -DBUILD_PROGRAMS=OFF -DBUILD_EXAMPLES=OFF -DWITH_OGG=ON
  cmake --build "$BUILD/flac" -j "$JOBS"
  cmake --install "$BUILD/flac" --prefix "$PREFIX"
  assert_prefix_static flac
  mark_done flac
}

build_opus() {
  is_done opus && { info "[opus] up to date"; return 0; }
  fetch opus "$OPUS_URL" "$OPUS_SHA256" "opus-$OPUS_VERSION.tar.gz"
  extract "$SOURCES/opus-$OPUS_VERSION.tar.gz" "$SRCROOT/opus"
  cmake -S "$SRCROOT/opus" -B "$BUILD/opus" $(cmake_common) \
    -DBUILD_SHARED_LIBS=OFF -DOPUS_BUILD_TESTING=OFF -DOPUS_BUILD_PROGRAMS=OFF
  cmake --build "$BUILD/opus" -j "$JOBS"
  cmake --install "$BUILD/opus" --prefix "$PREFIX"
  assert_prefix_static opus
  mark_done opus
}

build_sndfile() {
  is_done sndfile && { info "[sndfile] up to date"; return 0; }
  fetch sndfile "$SNDFILE_URL" "$SNDFILE_SHA256" "libsndfile-$SNDFILE_VERSION.tar.xz"
  extract "$SOURCES/libsndfile-$SNDFILE_VERSION.tar.xz" "$SRCROOT/sndfile"
  cmake -S "$SRCROOT/sndfile" -B "$BUILD/sndfile" $(cmake_common) \
    -DBUILD_SHARED_LIBS=OFF \
    -DENABLE_EXTERNAL_LIBS=ON -DENABLE_MPEG=OFF -DENABLE_EXPERIMENTAL=OFF \
    -DBUILD_PROGRAMS=OFF -DBUILD_EXAMPLES=OFF -DBUILD_TESTING=OFF
  cmake --build "$BUILD/sndfile" -j "$JOBS"
  cmake --install "$BUILD/sndfile" --prefix "$PREFIX"
  assert_prefix_static sndfile
  # Tripwire: external-codec gate must be ON (SF3 needs Ogg/Vorbis).
  local cfg
  cfg="$(find "$BUILD/sndfile" -name 'config.h' | head -1)"
  [ -n "$cfg" ] || die "[sndfile] generated config.h not found"
  grep -q "HAVE_EXTERNAL_XIPH_LIBS" "$cfg" \
    || die "[sndfile] HAVE_EXTERNAL_XIPH_LIBS missing from $cfg (Vorbis support OFF?)"
  info "[sndfile] external Xiph codecs: ON ($cfg)"
  mark_done sndfile
}

build_soxr() {
  is_done soxr && { info "[soxr] up to date"; return 0; }
  fetch soxr "$SOXR_URL" "$SOXR_SHA256" "soxr-$SOXR_VERSION-Source.tar.xz"
  extract "$SOURCES/soxr-$SOXR_VERSION-Source.tar.xz" "$SRCROOT/soxr"
  info "[soxr] applying $SOXR_PATCH"
  (cd "$SRCROOT/soxr" && patch -p1 --forward < "$SCRIPT_DIR/$SOXR_PATCH") \
    || die "[soxr] arm64 patch failed to apply"
  cmake -S "$SRCROOT/soxr" -B "$BUILD/soxr" $(cmake_common) \
    -DBUILD_SHARED_LIBS=OFF -DBUILD_TESTS=OFF -DBUILD_EXAMPLES=OFF \
    -DWITH_OPENMP=OFF -DWITH_LSR_BINDINGS=OFF
  cmake --build "$BUILD/soxr" -j "$JOBS"
  cmake --install "$BUILD/soxr" --prefix "$PREFIX"
  assert_prefix_static soxr
  [ -f "$PREFIX/lib/pkgconfig/soxr.pc" ] \
    || die "[soxr] soxr.pc missing; mt32emu would not find soxr"
  mark_done soxr
}

build_fluidsynth() {
  is_done fluidsynth && { info "[fluidsynth] up to date"; return 0; }
  fetch fluidsynth "$FLUIDSYNTH_URL" "$FLUIDSYNTH_SHA256" "fluidsynth-$FLUIDSYNTH_VERSION.tar.gz"
  extract "$SOURCES/fluidsynth-$FLUIDSYNTH_VERSION.tar.gz" "$SRCROOT/fluidsynth"
  # E16: sfloader accessor for memory-DLS callbacks (inline path on purpose:
  # deps.lock is content-hashed per whole file, and this leaf-only change must
  # not force a full rebuild; bump the fluidsynth stamp manually when editing).
  info "[fluidsynth] applying patches/fluidsynth-sfloader-accessor.patch"
  (cd "$SRCROOT/fluidsynth" && patch -p1 --forward < "$SCRIPT_DIR/patches/fluidsynth-sfloader-accessor.patch") \
    || die "[fluidsynth] sfloader-accessor patch failed to apply"
  local stage="$BUILD/stage-fluidsynth"
  rm -rf "$stage"; mkdir -p "$stage"
  # Pure synth library: every audio/MIDI driver OFF (2.6.x uses enable-sdl3).
  # NOTE: framework OFF (we ship a dylib xcframework); install prefix = stage
  # (fluidsynth snapshots absolute install paths at configure time).
  cmake -S "$SRCROOT/fluidsynth" -B "$BUILD/fluidsynth" $(cmake_common) \
    -DCMAKE_INSTALL_PREFIX="$stage" \
    -DBUILD_SHARED_LIBS=ON -DCMAKE_INSTALL_NAME_DIR="@rpath" \
    -DBUILD_TESTING=OFF \
    -Dosal=cpp11 \
    -Denable-framework=OFF \
    -Denable-libsndfile=ON -Denable-native-dls=ON -Denable-floats=ON \
    -Denable-libinstpatch=OFF \
    -Denable-alsa=OFF -Denable-jack=OFF -Denable-pulseaudio=OFF \
    -Denable-pipewire=OFF -Denable-sdl3=OFF -Denable-oss=OFF \
    -Denable-dbus=OFF -Denable-midishare=OFF -Denable-readline=OFF \
    -Denable-aufile=OFF -Denable-ladspa=OFF -Denable-network=OFF \
    -Denable-systemd=OFF -Denable-coreaudio=OFF -Denable-coremidi=OFF \
    -Denable-dsound=OFF -Denable-wasapi=OFF -Denable-waveout=OFF \
    -Denable-winmidi=OFF -Denable-dart=OFF -Denable-kai=OFF \
    -Denable-portaudio=OFF -Denable-opensles=OFF -Denable-oboe=OFF
  # Tripwire: our static libsndfile must be the one found (not Homebrew/absent).
  grep -i "sndfile" "$BUILD/fluidsynth/CMakeCache.txt" | grep -Fq "$PREFIX" \
    || die "[fluidsynth] CMake did not pick up our libsndfile under $PREFIX"
  info "[fluidsynth] libsndfile: $PREFIX"
  cmake --build "$BUILD/fluidsynth" -j "$JOBS"
  cmake --install "$BUILD/fluidsynth" --prefix "$stage"
  local dylib
  dylib="$(find "$stage/lib" -name 'libfluidsynth.*.dylib' -type f | head -1)"
  [ -n "$dylib" ] || die "[fluidsynth] built dylib not found under $stage/lib"
  # xcframework ships the real file only (no SONAME symlinks): point the
  # install_name at the actual filename so dependents load it.
  install_name_tool -id "@rpath/$(basename "$dylib")" "$dylib"
  rm -rf "$FRAMEWORKS/FluidSynth.xcframework"
  xcodebuild -create-xcframework -library "$dylib" -headers "$stage/include" \
    -output "$FRAMEWORKS/FluidSynth.xcframework"
  mark_done fluidsynth
}

build_mt32emu() {
  is_done mt32emu && { info "[mt32emu] up to date"; return 0; }
  fetch mt32emu "$MT32EMU_URL" "$MT32EMU_SHA256" "munt-$MT32EMU_VERSION.tar.gz"
  extract "$SOURCES/munt-$MT32EMU_VERSION.tar.gz" "$SRCROOT/munt"
  local stage="$BUILD/stage-mt32emu"
  rm -rf "$stage"; mkdir -p "$stage"
  # Configure the mt32emu/ subdir only (no smf2wav/Qt); resample via soxr.
  cmake -S "$SRCROOT/munt/mt32emu" -B "$BUILD/mt32emu" $(cmake_common) \
    -DCMAKE_INSTALL_PREFIX="$stage" \
    -Dlibmt32emu_SHARED=ON -DBUILD_TESTING=OFF \
    -Dlibmt32emu_WITH_INTERNAL_RESAMPLER=OFF \
    -DCMAKE_INSTALL_NAME_DIR="@rpath"
  # Tripwire: our static soxr must be the one found.
  grep -i "soxr" "$BUILD/mt32emu/CMakeCache.txt" | grep -Fq "$PREFIX" \
    || die "[mt32emu] CMake did not pick up our soxr under $PREFIX"
  info "[mt32emu] soxr: $PREFIX"
  cmake --build "$BUILD/mt32emu" -j "$JOBS"
  cmake --install "$BUILD/mt32emu" --prefix "$stage"
  local dylib
  dylib="$(find "$stage/lib" -name 'libmt32emu*.dylib' -type f | head -1)"
  [ -n "$dylib" ] || die "[mt32emu] built dylib not found under $stage/lib"
  # xcframework ships the real file only (no SONAME symlinks): point the
  # install_name at the actual filename so dependents load it.
  install_name_tool -id "@rpath/$(basename "$dylib")" "$dylib"
  rm -rf "$FRAMEWORKS/MT32Emu.xcframework"
  xcodebuild -create-xcframework -library "$dylib" -headers "$stage/include" \
    -output "$FRAMEWORKS/MT32Emu.xcframework"
  mark_done mt32emu
}

# --- ADLMIDI: OPL3 synth (GPL-3.0+ core, permitted: app is GPL) -----------------
build_adlmidi() {
  is_done adlmidi && { info "[adlmidi] up to date"; return 0; }
  if [ "$ADLMIDI_STATUS" != "GPL-ALLOWED" ]; then
    die "[adlmidi] unexpected deps.lock status: $ADLMIDI_STATUS"
  fi
  fetch adlmidi "$ADLMIDI_URL" "$ADLMIDI_SHA256" "libadlmidi-$ADLMIDI_VERSION.tar.gz"
  extract "$SOURCES/libadlmidi-$ADLMIDI_VERSION.tar.gz" "$SRCROOT/adlmidi"
  local stage="$BUILD/stage-adlmidi"
  rm -rf "$stage"; mkdir -p "$stage"
  # Minimal emulator set (binary size; E22 uses Nuked only) + realtime API
  # (our engine does its own sequencing) + embedded banks (E22 bank switching).
  # -exported_symbol,_adl*: export ONLY the adl_* C API from
  # libADLMIDI. Without it the dylib re-exports its embedded ymfm (200+
  # __ZN4ymfm symbols); at app link time OPNA's static libYMFM.a references
  # to ymfm::ssg_engine then bind to libADLMIDI's copy instead of the
  # static archive's — a cross-image type confusion. This is a linker-only
  # change: no code changes, only the export list shrinks. The pattern is a
  # wildcard ld accepts (verified against this toolchain's ld); if a future
  # ld drops wildcard support, switch to -exported_symbols_list with the
  # explicit _adl* names from `nm -gU` on the pre-fix dylib.
  cmake -S "$SRCROOT/adlmidi" -B "$BUILD/adlmidi" $(cmake_common) \
    -DCMAKE_INSTALL_PREFIX="$stage" \
    -DlibADLMIDI_SHARED=ON -DlibADLMIDI_STATIC=OFF \
    -DCMAKE_SHARED_LINKER_FLAGS="-Wl,-exported_symbol,_adl*" \
    -DCMAKE_INSTALL_NAME_DIR="@rpath" \
    -DBUILD_TESTING=OFF -DWITH_UNIT_TESTS=OFF \
    -DUSE_DOSBOX_EMULATOR=OFF -DUSE_MAME_EMULATOR=OFF \
    -DUSE_NUKED_OPL2_LLE_EMULATOR=OFF -DUSE_NUKED_OPL3_LLE_EMULATOR=OFF \
    -DWITH_MIDI_SEQUENCER=OFF -DWITH_EMBEDDED_BANKS=ON -DWITH_HQ_RESAMPLER=OFF \
    -DBUILD_NO_GREY_BANKS=ON
  # BUILD_NO_GREY_BANKS=ON: upstream "greyzone" banks (fm_banks_new/greyzone/README.txt:
  # picked up without explicit author permission, legal status unclear) are replaced
  # by upstream's MIT-licensed placeholders (same bank slots/indices). Do not remove.
  cmake --build "$BUILD/adlmidi" -j "$JOBS"
  cmake --install "$BUILD/adlmidi" --prefix "$stage"
  local dylib
  dylib="$(find "$stage/lib" -name 'libADLMIDI*.dylib' -type f | head -1)"
  [ -n "$dylib" ] || die "[adlmidi] built dylib not found under $stage/lib"
  # xcframework ships the real file only (no SONAME symlinks): point the
  # install_name at the actual filename so dependents load it.
  install_name_tool -id "@rpath/$(basename "$dylib")" "$dylib"
  rm -rf "$FRAMEWORKS/ADLMIDI.xcframework"
  xcodebuild -create-xcframework -library "$dylib" -headers "$stage/include" \
    -output "$FRAMEWORKS/ADLMIDI.xcframework"
  mark_done adlmidi
}

# --- GeneralUser GS (Google Drive 2-step download) -----------------------------
fetch_soundfont() {
  is_done soundfont && { info "[soundfont] up to date"; return 0; }
  local zip="$SOURCES/GeneralUser-GS-$GENERALUSER_GS_VERSION.zip"
  if [ ! -f "$zip" ]; then
    info "[soundfont] downloading GeneralUser GS $GENERALUSER_GS_VERSION from official Drive"
    local jar page uuid
    jar="$(mktemp)"; page="$(mktemp)"
    curl -fsSL -c "$jar" -o "$page" \
      "https://drive.google.com/uc?export=download&id=${GENERALUSER_GS_DRIVE_ID}"
    uuid="$(sed -n 's/.*name="uuid" value="\([^"]*\)".*/\1/p' "$page" | head -1)"
    if [ -n "$uuid" ]; then
      curl -fsSL --retry 3 --retry-delay 2 -b "$jar" -o "$zip.tmp" \
        "https://drive.usercontent.google.com/download?id=${GENERALUSER_GS_DRIVE_ID}&export=download&confirm=t&uuid=${uuid}"
    else
      cp "$page" "$zip.tmp"  # small-file path: first response IS the file
    fi
    rm -f "$jar" "$page"
    mv "$zip.tmp" "$zip"
  else
    info "[soundfont] using cached $zip"
  fi
  local actual
  actual="$(shasum -a 256 "$zip" | cut -d' ' -f1)"
  if [ "$actual" != "$GENERALUSER_GS_ZIP_SHA256" ]; then
    err "[soundfont] ZIP SHA256 MISMATCH (expected $GENERALUSER_GS_ZIP_SHA256, got $actual)"
    err "Manual fallback: download from https://www.schristiancollins.com/generaluser"
    err "and place it at: $zip"
    return 1
  fi
  info "[soundfont] extracting GeneralUser-GS.sf2 + LICENSE.txt"
  unzip -p "$zip" "GeneralUser-GS/GeneralUser-GS.sf2" > "$SOUNDFONTS/GeneralUser-GS.sf2"
  unzip -p "$zip" "GeneralUser-GS/documentation/LICENSE.txt" > "$SOUNDFONTS/LICENSE-GeneralUser-GS.txt"
  actual="$(shasum -a 256 "$SOUNDFONTS/GeneralUser-GS.sf2" | cut -d' ' -f1)"
  [ "$actual" = "$GENERALUSER_GS_SF2_SHA256" ] \
    || die "[soundfont] extracted .sf2 hash mismatch"
  actual="$(shasum -a 256 "$SOUNDFONTS/LICENSE-GeneralUser-GS.txt" | cut -d' ' -f1)"
  [ "$actual" = "$GENERALUSER_GS_LICENSE_SHA256" ] \
    || die "[soundfont] extracted LICENSE hash mismatch"
  echo "$GENERALUSER_GS_VERSION" > "$SOUNDFONTS/VERSION"
  mark_done soundfont
}

# --- GPL tripwire (link-aware): only SHIPPED objects are scanned ---------------
# A source file matters iff its object lands in a shipped .dylib, i.e.:
#   (a) it is compiled in a final-lib build dir (fluidsynth/mt32emu), or
#   (b) its object file is a member of a static archive named on a final
#       dylib link line (link.txt). Built-but-unlinked helpers (e.g. FLAC's
#       src/share utf8/grabbag/getopt convenience libs, which never enter
#       libFLAC.a) are verifiably excluded. LGPL is accepted under both its
#       modern ("Lesser") and historic ("Library General Public License") names.
gpl_tripwire() {
  info "running link-aware GPL tripwire..."
  local tmp linked_a members pairs scanned skipped suspects
  tmp="$(mktemp -d)"
  linked_a="$tmp/linked_a"; members="$tmp/members"; pairs="$tmp/pairs"
  scanned="$tmp/scanned"; skipped="$tmp/skipped"; suspects="$tmp/suspects"
  : > "$linked_a"; : > "$members"; : > "$pairs"
  : > "$scanned"; : > "$skipped"; : > "$suspects"

  # 1. static archives named on final dylib link lines (link.txt of the
  #    shared-lib targets; @response files expanded).
  local f tok rsp
  for f in $(find "$BUILD/fluidsynth" "$BUILD/mt32emu" "$BUILD/adlmidi" -name 'link.txt' 2>/dev/null); do
    if ! grep -q '\.dylib' "$f" 2>/dev/null; then continue; fi
    tr ' ' '\n' < "$f" | grep '\.a$' | sort -u >> "$linked_a" || true
    for tok in $(tr ' ' '\n' < "$f" | grep '^@' || true); do
      rsp="${tok#@}"
      case "$rsp" in /*) : ;; *) rsp="$(dirname "$f")/$rsp" ;; esac
      if [ -f "$rsp" ]; then tr ' ' '\n' < "$rsp" | grep '\.a$' | sort -u >> "$linked_a" || true; fi
    done
  done
  sort -u "$linked_a" -o "$linked_a"
  if [ ! -s "$linked_a" ]; then rm -rf "$tmp"; die "GPL tripwire: no linked static archives found"; fi
  info "  linked static archives:"
  sed 's/^/    /' "$linked_a"

  # 2. union of member object basenames across linked archives.
  local a
  while IFS= read -r a; do
    if [ ! -f "$a" ]; then rm -rf "$tmp"; die "GPL tripwire: linked archive missing: $a"; fi
    ar t "$a" 2>/dev/null | grep '\.o$' | sed 's|.*/||' >> "$members" || true
  done < "$linked_a"
  sort -u "$members" -o "$members"
  if [ ! -s "$members" ]; then rm -rf "$tmp"; die "GPL tripwire: no archive members found (ar failed?)"; fi

  # 3. classify every compiled TU: "output<TAB>file" pairs per build dir.
  local cc
  for cc in "$BUILD"/*/compile_commands.json; do
    if [ ! -f "$cc" ]; then continue; fi
    local dep final_only
    dep="$(basename "$(dirname "$cc")")"
    # ADLMIDI is GPL-3.0+ by design (app is GPL-3.0-or-later, user decision
    # 2026-12-12): exempt with a loud count, never silently.
    if [ "$dep" = "adlmidi" ]; then
      adlmidi_exempt="$(grep -c '"file": "' "$cc")"
      info "  ADLMIDI TUs exempt (GPL-permitted): $adlmidi_exempt"
      continue
    fi
    final_only=0
    if [ "$dep" = "fluidsynth" ] || [ "$dep" = "mt32emu" ]; then final_only=1; fi
    awk -v final="$final_only" '
      /^\{$/ { f=""; o="" }
      /"file": "/ { f=$0; sub(/.*"file": "/,"",f); sub(/".*/,"",f) }
      /"output": "/ { o=$0; sub(/.*"output": "/,"",o); sub(/".*/,"",o) }
      /^\},?$/ {
        if (f == "") next
        if (final == 1 || o == "") { print "S\t" f; next }
        n = split(o, parts, "/"); base = parts[n]
        print "M\t" base "\t" f
      }
    ' "$cc" >> "$pairs"
  done
  if [ ! -s "$pairs" ]; then rm -rf "$tmp"; die "GPL tripwire: no compile_commands.json found"; fi
  # resolve member-matched candidates against linked archive members.
  local kind base src
  while IFS="$(printf '\t')" read -r kind base src; do
    if [ "$kind" = "S" ]; then
      echo "$base" >> "$scanned"  # "S" lines: base field holds the source path
      continue
    fi
    if [ -z "$base" ]; then echo "$src" >> "$scanned"; continue; fi
    if grep -Fxq "$base" "$members" 2>/dev/null; then
      echo "$src" >> "$scanned"
    else
      echo "$src" >> "$skipped"
    fi
  done < "$pairs"
  info "  shipped TUs scanned: $(wc -l < "$scanned" | tr -d ' '), unlinked TUs skipped: $(wc -l < "$skipped" | tr -d ' ')"

  # 4. license scan over shipped TUs + their sibling headers.
  local d h
  while IFS= read -r src; do
    if [ ! -f "$src" ]; then continue; fi
    check_gpl_file "$src" "$suspects"
    d="$(dirname "$src")"
    for h in "$d"/*.h "$d"/*.hpp "$d"/*.hxx; do
      if [ -f "$h" ]; then check_gpl_file "$h" "$suspects"; fi
    done
  done < "$scanned"
  if [ -s "$suspects" ]; then
    err "GPL TRIPWIRE FAILED — suspected GPL files in shipped objects:"
    sort -u "$suspects" >&2
    rm -rf "$tmp"
    return 1
  fi
  rm -rf "$tmp"
  info "  GPL tripwire: clean"
}

# check_gpl_file <path> <suspects-file>: flag GPL-without-LGPL text or
# forbidden (ADLMIDI GPL-core) emulator filenames.
check_gpl_file() {
  local f="$1" suspects="$2" base
  if grep -qi "general public license" "$f" 2>/dev/null; then
    if ! grep -qi "lesser" "$f" 2>/dev/null \
       && ! grep -qi "library general public license" "$f" 2>/dev/null; then
      echo "$f" >> "$suspects"
    fi
  fi
  base="$(basename "$f" | tr 'A-Z' 'a-z')"
  case "$base" in
    *dosbox*|*dbopl*|*mame*|*fmopl*|*ym3812_lle*|*ymf262_lle*)
      echo "$f" >> "$suspects" ;;
  esac
}

# --- final artifact verification (S01 acceptance) -------------------------------
verify_artifacts() {
  info "verifying final artifacts..."
  local fail=0 fw dylib
  for fw in FluidSynth MT32Emu ADLMIDI; do
    dylib="$(find "$FRAMEWORKS/${fw}.xcframework" -name '*.dylib' -type f | head -1)"
    if [ -z "$dylib" ]; then err "missing dylib in ${fw}.xcframework"; fail=1; continue; fi
    info "  $dylib"
    if ! file "$dylib" | grep -q "arm64"; then err "not arm64: $dylib"; fail=1; fi
    if [ "$(basename "$(otool -D "$dylib" | tail -1)")" != "$(basename "$dylib")" ]; then err "install_name mismatch (unloadable): $dylib"; fail=1; fi
    if otool -L "$dylib" | grep -Eq "/opt/homebrew|libglib"; then
      err "contaminated linkage in $dylib:"
      otool -L "$dylib" >&2
      fail=1
    fi
  done
  [ -f "$SOUNDFONTS/GeneralUser-GS.sf2" ] \
    || { err "missing $SOUNDFONTS/GeneralUser-GS.sf2"; fail=1; }
  # ADLMIDI export gate: the dylib must export the adl_* C API only — no
  # ymfm symbols (they would satisfy OPNA's static libYMFM.a references at
  # app link time and bind OPNA to libADLMIDI's embedded ymfm copy).
  local adl_dylib adl_ymfm adl_api
  adl_dylib="$(find "$FRAMEWORKS/ADLMIDI.xcframework" -name '*.dylib' -type f | head -1)"
  if [ -n "$adl_dylib" ]; then
    adl_ymfm="$(nm -gU "$adl_dylib" | awk '$NF ~ /^__ZN4ymfm/ {n++} END{print n+0}')"
    adl_api="$(nm -gU "$adl_dylib" | awk '$NF ~ /^_adl/ {n++} END{print n+0}')"
    if [ "$adl_ymfm" != 0 ] || [ "$adl_api" = 0 ]; then
      err "[adlmidi] export gate failed: $adl_dylib exports $adl_ymfm ymfm symbol(s) and $adl_api adl_* symbol(s) (expect 0 ymfm, >0 adl_*)."
      err "  Cause: the dylib predates the -Wl,-exported_symbol,_adl* restriction in build_adlmidi (linker-level, no codegen change), or that flag stopped working."
      err "  Fix: rebuild only ADLMIDI — rm Vendor/build/.stamps/adlmidi && bash Scripts/fetch-deps.sh"
      err "  (stamps key on the deps.lock hash only, so a flag change alone does NOT rebuild the stamp; do NOT use --clean/--force — they rebuild and re-download everything.)"
      fail=1
    fi
  fi
  [ "$fail" = 0 ] || return 1
  info "artifacts verified."
  info "linkage:"
  for fw in FluidSynth MT32Emu ADLMIDI; do
    dylib="$(find "$FRAMEWORKS/${fw}.xcframework" -name '*.dylib' -type f | head -1)"
    otool -L "$dylib" | sed 's/^/    /'
  done
}

# --- main ---------------------------------------------------------------------
main() {
  build_ogg
  build_vorbis
  build_flac
  build_opus
  build_sndfile
  build_soxr
  build_fluidsynth
  build_mt32emu
  build_adlmidi
  fetch_soundfont
  gpl_tripwire
  verify_artifacts
  info "S01 fetch-deps OK"
  info "  frameworks: $FRAMEWORKS/FluidSynth.xcframework $FRAMEWORKS/MT32Emu.xcframework $FRAMEWORKS/ADLMIDI.xcframework"
  info "  soundfont:  $SOUNDFONTS/GeneralUser-GS.sf2"
  info "  license:    app is GPL-3.0-or-later (see /LICENSE); ADLMIDI included"
}

main
