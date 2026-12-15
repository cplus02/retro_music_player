#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Architecture guardrails (pure grep; no build, no dependencies).
#
# Each rule prints its matches when violated. Exit status is 1 when any
# rule is violated and 0 when all pass, so the script can gate a wave.
#
# Rules:
#   1. App sources do not switch over a BackendID value directly
#      (backend descriptors own that mapping instead).
#   2. App views do not reach through the view model to the engine,
#      nor call MIDIPlayerEngine static APIs directly.
#   3. Sequencer and audio modules do not cast to concrete (or
#      backend-named) backend types; they depend on protocols only.
#   4. App sources do not import MidiEngineCore, MidiCompat, or
#      MidiSequencer directly (the facade module is the single door).
#   5. Public API in Sources declares no *ForTesting entry points.
#   6. MidiAudio does not import MidiBackends.
#
# Pure text matching has limits: rule 1 recognises the identifier
# shapes in use today (`backend`, `*.backend`, `id`); a BackendID
# held under an unrelated name would slip past it.
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2

failures=0

check() {
  local label="$1"
  local pattern="$2"
  shift 2
  local matches
  matches="$(grep -rnE --include='*.swift' "$pattern" "$@" 2>/dev/null || true)"
  if [ -n "$matches" ]; then
    local count
    count="$(printf '%s\n' "$matches" | wc -l | tr -d ' ')"
    echo "FAIL: $label ($count line(s))"
    printf '%s\n' "$matches" | sed 's/^/  /'
    failures=$((failures + 1))
  else
    echo "PASS: $label"
  fi
}

backend_types='MT32PacingBackend|OPL3Backend|FluidSynthBackend|ADLMIDIBackend|MT32Backend|AudioUnitBackend|OPNABackend'

check "App does not switch over BackendID" \
  'switch[[:space:]]+(backend([[:space:]]|\{)|[A-Za-z0-9_.]*backend([[:space:]]|\{)|id[[:space:]]*\{)' \
  Sources/MidiPlayerApp

check "Views do not call the engine directly" \
  '\.engine([.[:space:]]|$)|MIDIPlayerEngine\.' \
  Sources/MidiPlayerApp/Views

check "Sequencer/Audio do not cast to concrete backend types" \
  "(as\\?|is)[[:space:]]+($backend_types)" \
  Sources/MidiSequencer Sources/MidiAudio

check "App does not import lower modules directly" \
  'import[[:space:]]+(MidiEngineCore|MidiCompat|MidiSequencer)' \
  Sources/MidiPlayerApp

check "Public API declares no ForTesting entry points" \
  'public.*ForTesting' \
  Sources

check "MidiAudio does not import MidiBackends" \
  'import[[:space:]]+MidiBackends' \
  Sources/MidiAudio

if [ "$failures" -gt 0 ]; then
  echo "check-architecture: $failures rule(s) violated"
  exit 1
fi
echo "check-architecture: all rules pass"
exit 0
