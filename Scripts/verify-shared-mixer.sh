#!/bin/bash
# Verify the source export without requiring the generator or a sibling checkout.
set -euo pipefail
cd "$(dirname "$0")"
source deps.lock
cd ../Packages/SharedMixer
export LC_ALL=C
actual=$(find . -name .build -prune -o -type f ! -name .DS_Store -print0 |
  sort -z | xargs -0 shasum -a 256 | shasum -a 256 | cut -d ' ' -f 1)
if [[ "$actual" != "$SHARED_MIXER_SHA256" ]]; then
  echo "SharedMixer checksum mismatch: expected $SHARED_MIXER_SHA256, got $actual" >&2
  exit 1
fi
echo 'SharedMixer: OK'
