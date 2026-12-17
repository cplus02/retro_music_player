# Third-Party Licenses (S01)

>  Native dependency inventory for MIDI Player. Versions + checksums are pinned in
> `Scripts/deps.lock`; everything is built from source by `Scripts/fetch-deps.sh`
> (no Homebrew binaries). **The app itself is GPL-3.0-or-later** (user decision
> 2026-12-12, see `/LICENSE`) because it links libADLMIDI's GPL-3.0+ core.
> Copyright (C) 2026 Retro Music Player contributors. Source code:
> https://github.com/cplus02/retro_music_player
> The U12 bundle step copies the applicable license texts into `MIDIPlayer.app`
> and must include the GPL source-availability notice.

## Pinned components

| Component | Version | License | Role |
| :--- | :--- | :--- | :--- |
| FluidSynth | 2.6.4 | LGPL-2.1-or-later | Main SoundFont (SF2/SF3/DLS) synth, dynamic `.dylib` |
| libsndfile | 1.2.2 | LGPL-2.1-or-later | Sample I/O for FluidSynth (static, PIC) |
| libogg | 1.3.6 | BSD-3-Clause | Ogg container for SF3 (static) |
| libvorbis | 1.3.7 | BSD-3-Clause | Vorbis codec for SF3 (static) |
| FLAC (libraries only) | 1.5.0 | BSD-3-Clause | Required by libsndfile's build gate (static) |
| Opus | 1.6.1 | BSD-3-Clause | Required by libsndfile's build gate (static) |
| libmt32emu (munt) | 2.8.6 | LGPL-2.1-or-later | MT-32/CM-32L emulator (BYOR), dynamic `.dylib` |
| libsoxr | 0.1.3 | LGPL-2.1-or-later | Resampler for mt32emu 32kHz → 48kHz (static) |
| libADLMIDI | 1.6.2.1 | GPL-3.0-or-later (core) | OPL3 FM synth (Nuked), dynamic `.dylib` |
| GeneralUser GS | 2.0.3 rev.6 | Custom permissive (see below) | Default bundled SoundFont |
| ymfm | commit 7c14828 (2026-12) | BSD-3-Clause | YM2203 emulation for PLAY5 (OPNA backend), static |

## License notes

### LGPL-2.1 components (FluidSynth, libsndfile, libmt32emu, libsoxr)

- `libfluidsynth` and `libmt32emu` ship as **dynamic libraries** inside the app's
  `Contents/Frameworks/` (LGPL-2.1 §6 compliant: replaceable at runtime).
- Transitive static libs (`libsndfile`, `libsoxr`, …) are rebuilt from pinned
  source by `Scripts/fetch-deps.sh`; the script + `Scripts/deps.lock` serve as
  the relink/source-availability mechanism. Upstream sources:
  - https://github.com/FluidSynth/fluidsynth (LICENSE = LGPL-2.1)
  - https://github.com/libsndfile/libsndfile (COPYING = LGPL-2.1; source headers: 2.1 or later)
  - https://github.com/munt/munt (`mt32emu/COPYING.LESSER.txt` = LGPL-2.1)
  - https://sourceforge.net/projects/soxr/ (LICENCE = LGPL-2.1-or-later)

### BSD-3-Clause components (libogg, libvorbis, FLAC libraries, Opus)

- Permissive; statically linked. Copyright/attribution:
  - libogg / libvorbis / Opus / FLAC libraries © Xiph.Org Foundation
    (https://xiph.org, https://opus-codec.org).
- NOTE on FLAC: only the BSD-licensed **libraries** are built
  (`-DBUILD_PROGRAMS=OFF`). The GPL-licensed `flac`/`metaflac` CLI tools are
  present in the upstream tarball but never compiled; the GPL tripwire in
  `fetch-deps.sh` scans exactly the compiled translation units
  (`compile_commands.json`) to enforce this.

### GeneralUser GS v2.0.3 — License v2.0 (S. Christian Collins)

- Redistribution **allowed**: "feel free to use it in your software projects,
  and to modify the SoundFont bank or its packaging"; for redistribution the
  author asks to "provide your own local copy" (which this project does —
  no hotlinking). No mandatory attribution clause. Commercial music use allowed.
- **Author's provenance caveat** (quoted): some samples were taken from free
  banks on the Internet; the author "cannot be 100% sure where all of the
  samples originated", though none came from commercial packages, and no
  ownership complaint has ever been received since 2000. Kept on record here
  for the commercial-use decision.
- Official site: https://www.schristiancollins.com/generaluser
- Full license text (vendored copy: `Vendor/SoundFonts/LICENSE-GeneralUser-GS.txt`):

```text
*** GeneralUser GS v2.0.3 ***
***      License v2.0     ***

** License of the complete work **
You may use GeneralUser GS without restriction for your own music creation,
private or commercial. This SoundFont bank is provided to the community free of
charge. Please feel free to use it in your software projects, and to modify the
SoundFont bank or its packaging to suit your needs.

** License of contained samples **
GeneralUser GS inherits the usage rights of the samples contained within, all of
which allow full use in music production, including the ability to make profit
from musical recordings created with GeneralUser GS.

Many of the samples are original, but some were taken from other banks freely
(and legally) available on the Internet from various SoundFont websites. Because
GeneralUser GS originated as a personal project with no intention for
publication, I cannot be 100% sure where all of the samples originated, although
I do know that none of them came from commercially published SoundFont packages
or sample CDs. Regardless, many "free" SoundFonts available on the web may
indeed contain samples of questionable origin. My understanding of the
copyrights of all samples is only as good as the information provided by the
original sources. If you become aware of any restricted samples being used in
GeneralUser GS, please let me know so I can replace them.

This uncertainty may concern you if you intend to use GeneralUser GS in a
commercial software product. That being said, I have never received any
complaint regarding sample ownership since I published the original GeneralUser
GS back in 2000, and as far as I am aware, neither have any of the companies
creating commercial software products using GeneralUser GS.

** More info **
If you plan to feature GeneralUser GS on your own website, please do not link
directly to my download files. Either link to my website, or provide your own
local copy instead.

I hope you enjoy GeneralUser GS! This SoundFont bank is the product of many
years of hard work.

You can find updates to GeneralUser GS and more of my virtual instruments at:
http://www.schristiancollins.com

I can be reached via the contact page on my website here:
https://www.schristiancollins.com/contact

Thank you!
-~Chris
```

## libADLMIDI (GPL-3.0-or-later core) — included; app is GPL

- Version 1.6.2.1 (Wohlstand/libADLMIDI). Finding (verified 2026-12-11): the
  README license matrix ends with "**Other parts of library are licensed
  under GPLv3+**", and the unavoidable core file `src/adlmidi.cpp` carries a
  GPL-3.0+ header. Disabling the GPL emulator cores is therefore **not
  sufficient** to avoid GPL — any use pulls GPL-3.0 into the product.
- Decision (user, 2026-12-12): ship the whole app as **GPL-3.0-or-later**
  (see `/LICENSE`) instead of dropping OPL3. This file + `/LICENSE` + the
  pinned source builds (`Scripts/fetch-deps.sh`) are the compliance basis;
  the U12 bundle must convey the GPL notice and source availability.
- Build config: minimal emulator set (`USE_DOSBOX/MAME/NUKED_LLE=OFF`,
  keeping Nuked/Opal/Java/ESFMu/YMFM) for binary size, `WITH_MIDI_SEQUENCER=OFF`
  (own engine sequences), `WITH_EMBEDDED_BANKS=ON`. Dynamic `.dylib` in
  `ADLMIDI.xcframework`.

## In-house OPL3 (MIT) — optional second FM engine

- Engine code: MIT (`Engines/opl3/LICENSE`), written for this project, zero
  third-party crate dependencies. Full Rust source lives in this repository at
  `Engines/opl3/`. Linked as a static library from `Binaries/OPL3.xcframework`
  (arm64); `Scripts/build-opl3.sh` rebuilds it reproducibly from `Engines/opl3/`
  (rustc 1.97.1, `cargo build --offline --release`, opt-level 3, panic = unwind,
  no LTO; normal Swift builds do not require Rust unless regenerating the
  framework).
- The bundled timbre file `fatman.wopl` is the AIL Fat Man bank already
  embedded in libADLMIDI (GPL-3.0-or-later). It is not part of the MIT
  engine. Shipping it does not change the app's GPL-3.0-or-later license.
- Default FM engine remains libADLMIDI. The in-house engine is opt-in.

## ymfm (BSD-3-Clause) — OPNA backend for PLAY5 / DK4

- Aaron Giles' Yamaha FM/SSG emulation (https://github.com/aaronsgiles/ymfm),
  the MAME chip cores. Only the YM2203 (3 FM + 3 SSG) is linked, through the
  C facade in `Scripts/ymfm/` (GPL-3.0-or-later, this project).
- Pinned by commit and SHA-256 in `Scripts/build-ymfm.sh`; built as a static
  archive into `Vendor/Frameworks/YMFM.xcframework`. No ROMs, no tables
  beyond ymfm's own BSD-licensed source.
- Runtime parsers and chip drivers live in `Sources/MidiEngineCore/Parser/{Play5,DK4}.swift`
  and `Sources/MidiBackends/OPNA/`; standalone PLAY5/DK4 specs and tooling live
  in `Tools/play5/` (GPL-3.0-or-later, this project). Nothing from the original
  games ships with the app.

ymfm license text (BSD 3-Clause), reproduced as its terms require:

```
BSD 3-Clause License

Copyright (c) 2021, Aaron Giles
All rights reserved.

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are met:

1. Redistributions of source code must retain the above copyright notice, this
   list of conditions and the following disclaimer.

2. Redistributions in binary form must reproduce the above copyright notice,
   this list of conditions and the following disclaimer in the documentation
   and/or other materials provided with the distribution.

3. Neither the name of the copyright holder nor the names of its
   contributors may be used to endorse or promote products derived from
   this software without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE
FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER
CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY,
OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
```

## PLAY5 `.M` format and driver behavior (specification credit)

- The PLAY5 `.M` format and the sounding behavior of its driver are the work
  of the original authors: the PLAY5 music driver for the NEC PC-98
  (`PLAY5.COM`, INT F2h, "(C)TAM") and the games published by elf that use
  it. All rights to the driver, the games and their music remain with their
  respective owners.
- This project's PLAY5 support (`Play5.swift`, `OPNABackend`,
  `Play5ChipDriver`) is an independent implementation, written from a
  specification the project derived itself: by analyzing the driver's
  behavior (disassembly for interoperability) and by measuring real `.M`
  files. It is licensed GPL-3.0-or-later with the rest of the app.
- No original driver code, driver binary, game data or song data is bundled
  or redistributed. The app only reads `.M` files the user supplies, and the
  FM/SSG voice parameters are read from inside those files at playback time.
- "PLAY5", "elf", "PC-98" and "YM2203/OPNA" are names of their respective
  owners, used here only to describe compatibility. This project is not
  affiliated with or endorsed by them.

## S-MU2000 core (BSD-3-Clause)

https://github.com/tarboh/S-MU2000 · Sources/CMU · ROMs excluded.

BSD 3-Clause License

Copyright (c) 2026, tarboh
Portions Copyright (c) MAME contributors (see doc/design.md for provenance)

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are met:

1. Redistributions of source code must retain the above copyright notice, this
   list of conditions and the following disclaimer.

2. Redistributions in binary form must reproduce the above copyright notice,
   this list of conditions and the following disclaimer in the documentation
   and/or other materials provided with the distribution.

3. Neither the name of the copyright holder nor the names of its contributors
   may be used to endorse or promote products derived from this software
   without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE
FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER
CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY,
OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
S-MU2000
Copyright (c) 2026, tarboh
https://github.com/tarboh/S-MU2000

BSD 3-Clause License. See LICENSE for the full text.

This product includes software from the projects listed below. Each is
distributed under its own license, reproduced or referenced here as those
licenses require. The per-file "license:" and "copyright-holders:" lines in
the source are authoritative.


--------------------------------------------------------------------------
MAME  --  chip and machine implementations
--------------------------------------------------------------------------

BSD 3-Clause License

  src/mame/sound/swp30.*        Copyright (c) Olivier Galibert
  src/mame/cpu/sh7042*          Copyright (c) Olivier Galibert
  src/mame/cpu/sh_*             Copyright (c) Olivier Galibert
  src/mame/machine/sci4.*       Copyright (c) Olivier Galibert
  src/mame/ymmu2000.cpp         Copyright (c) Olivier Galibert
  src/mame/cpu/sh.*             Copyright (c) David Haywood
  src/mame/cpu/sh2.*            Copyright (c) David Haywood
  src/mame/cpu/sh_dasm.cpp      Copyright (c) David Haywood
  src/mame/video/hd44780.*      Copyright (c) Sandro Ronco

Taken from MAME (https://github.com/mamedev/mame) at 0.289, master
2026-09-06, commit 1fb001f9, and modified. Modifications are marked in the
source with "S-MU2000:".

MAME as a whole is distributed under the GNU General Public License, but
these individual device implementations carry BSD 3-Clause headers of their
own, which is what permits their use here. No part of MAME outside those
files is used, and MAME is not linked.

  Redistribution and use in source and binary forms, with or without
  modification, are permitted provided that the following conditions are
  met:

  1. Redistributions of source code must retain the above copyright notice,
     this list of conditions and the following disclaimer.
  2. Redistributions in binary form must reproduce the above copyright
     notice, this list of conditions and the following disclaimer in the
     documentation and/or other materials provided with the distribution.
  3. Neither the name of the copyright holder nor the names of its
     contributors may be used to endorse or promote products derived from
     this software without specific prior written permission.

  THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS
  IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO,
  THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR
  PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR
  CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL,
  EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO,
  PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR
  PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF
  LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING
  NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS
  SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.


--------------------------------------------------------------------------
VST 3 interface definitions  --  third_party/vst3
--------------------------------------------------------------------------

MIT License
Copyright (c) 2026, Steinberg Media Technologies GmbH
https://github.com/steinbergmedia/vst3_pluginterfaces

Only the interface definitions (pluginterfaces) are used. The VST 3 SDK
proper (public.sdk), which is offered under GPLv3 or a Steinberg
proprietary licence, is not used. Full text in
third_party/vst3/LICENSE.txt.

  Permission is hereby granted, free of charge, to any person obtaining a
  copy of this software and associated documentation files (the
  "Software"), to deal in the Software without restriction, including
  without limitation the rights to use, copy, modify, merge, publish,
  distribute, sublicense, and/or sell copies of the Software, and to permit
  persons to whom the Software is furnished to do so, subject to the
  following conditions:

  The above copyright notice and this permission notice shall be included
  in all copies or substantial portions of the Software.

  THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS
  OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
  MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN
  NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM,
  DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR
  OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE
  USE OR OTHER DEALINGS IN THE SOFTWARE.

VST is a trademark of Steinberg Media Technologies GmbH, registered in
Europe and other countries.


--------------------------------------------------------------------------
CLAP  --  third_party/clap
--------------------------------------------------------------------------

MIT License
Copyright (c) 2021 Alexandre BIQUE
https://github.com/free-audio/clap

Version 1.2.10 (commit 195b42a0). Only the headers are used, unmodified,
for the CLAP plug-in. Full text in third_party/clap/LICENSE.txt.

  Permission is hereby granted, free of charge, to any person obtaining a
  copy of this software and associated documentation files (the
  "Software"), to deal in the Software without restriction, including
  without limitation the rights to use, copy, modify, merge, publish,
  distribute, sublicense, and/or sell copies of the Software, and to permit
  persons to whom the Software is furnished to do so, subject to the
  following conditions:

  The above copyright notice and this permission notice shall be included
  in all copies or substantial portions of the Software.

  THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS
  OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
  MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN
  NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM,
  DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR
  OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE
  USE OR OTHER DEALINGS IN THE SOFTWARE.


--------------------------------------------------------------------------
Dear ImGui  --  third_party/imgui
--------------------------------------------------------------------------

MIT License
Copyright (c) 2014-2026 Omar Cornut
https://github.com/ocornut/imgui

Version 1.92.9b (commit f1cc2ae1). The core and the Win32 / Direct3D 11
backends are used, unmodified, for the PC editor window of gui.exe. Full
text in third_party/imgui/LICENSE.txt.

  Permission is hereby granted, free of charge, to any person obtaining a
  copy of this software and associated documentation files (the
  "Software"), to deal in the Software without restriction, including
  without limitation the rights to use, copy, modify, merge, publish,
  distribute, sublicense, and/or sell copies of the Software, and to permit
  persons to whom the Software is furnished to do so, subject to the
  following conditions:

  The above copyright notice and this permission notice shall be included
  in all copies or substantial portions of the Software.

  THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS
  OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
  MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN
  NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM,
  DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR
  OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE
  USE OR OTHER DEALINGS IN THE SOFTWARE.


--------------------------------------------------------------------------
earcut.hpp  --  third_party/earcut.hpp
--------------------------------------------------------------------------

ISC License
Copyright (c) 2015, Mapbox
https://github.com/mapbox/earcut.hpp

Header-only polygon triangulation with holes (commit 177bd66b53). Only
include/mapbox/earcut.hpp is used, unmodified, for SVG fills. Full text in
third_party/earcut.hpp/LICENSE.txt.

  Permission to use, copy, modify, and/or distribute this software for any purpose
  with or without fee is hereby granted, provided that the above copyright notice
  and this permission notice appear in all copies.

  THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL WARRANTIES WITH
  REGARD TO THIS SOFTWARE INCLUDING ALL IMPLIED WARRANTIES OF MERCHANTABILITY AND
  FITNESS. IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR ANY SPECIAL, DIRECT,
  INDIRECT, OR CONSEQUENTIAL DAMAGES OR ANY DAMAGES WHATSOEVER RESULTING FROM LOSS
  OF USE, DATA OR PROFITS, WHETHER IN AN ACTION OF CONTRACT, NEGLIGENCE OR OTHER
  TORTIOUS ACTION, ARISING OUT OF OR IN CONNECTION WITH THE USE OR PERFORMANCE OF
  THIS SOFTWARE.


--------------------------------------------------------------------------
Panel artwork  --  art/mame/
--------------------------------------------------------------------------

CC0 1.0 Universal (public domain dedication)
by hap and Felipe Sanches

Extracted from MAME's src/mame/layout/mu2000.lay. See art/mame/README.md.
The button, LED and knob artwork in art/parts/ is original to this project
and is BSD 3-Clause like the rest.


--------------------------------------------------------------------------
Adafruit GFX Library  --  tools/dump/ref/glcdfont.c
--------------------------------------------------------------------------

BSD 2-Clause License
Copyright (c) 2012 Adafruit Industries
https://github.com/adafruit/Adafruit-GFX-Library

The classic 5x7 fixed-width font. tools/dump/make_standins.py turns it into
a stand-in for the HD44780 character generator, for people who have not
dumped that ROM from their own hardware. It is not the real font.

  Redistribution and use in source and binary forms, with or without
  modification, are permitted provided that the following conditions are
  met:

  1. Redistributions of source code must retain the above copyright notice,
     this list of conditions and the following disclaimer.
  2. Redistributions in binary form must reproduce the above copyright
     notice, this list of conditions and the following disclaimer in the
     documentation and/or other materials provided with the distribution.

  THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS
  IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO,
  THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR
  PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR
  CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL,
  EXEMPLARY, OR CONSEQUENTIAL DAMAGES HOWEVER CAUSED AND ON ANY THEORY OF
  LIABILITY ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF
  ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.


--------------------------------------------------------------------------
Not included
--------------------------------------------------------------------------

No Yamaha ROM data is included: not the program ROM, not the wave ROMs, not
the LCD character generator. They must be dumped from your own hardware.

Yamaha, MU2000 and XG are trademarks of Yamaha Corporation. This project is
not affiliated with, endorsed by, or supported by Yamaha.


--------------------------------------------------------------------------
PortAudio -- Windows standalone DirectSound and ASIO adapters
--------------------------------------------------------------------------
https://github.com/PortAudio/portaudio
Commit d71746635dae088c5d7c808d5f29f0b939458739.
Portable header file to contain:
>>>>>
/*
 * PortAudio Portable Real-Time Audio Library
 * PortAudio API Header File
 * Latest version available at: http://www.portaudio.com
 *
 * Copyright (c) 1999-2006 Ross Bencina and Phil Burk
 *
 * Permission is hereby granted, free of charge, to any person obtaining
 * a copy of this software and associated documentation files
 * (the "Software"), to deal in the Software without restriction,
 * including without limitation the rights to use, copy, modify, merge,
 * publish, distribute, sublicense, and/or sell copies of the Software,
 * and to permit persons to whom the Software is furnished to do so,
 * subject to the following conditions:
 *
 * The above copyright notice and this permission notice shall be
 * included in all copies or substantial portions of the Software.
 *
 * THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
 * EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
 * MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.
 * IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR
 * ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF
 * CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION
 * WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
 */

/*
 * The text above constitutes the entire PortAudio license; however,
 * the PortAudio community also makes the following non-binding requests:
 *
 * Any person wishing to distribute modifications to the Software is
 * requested to send the modifications to the original developer so that
 * they can be incorporated into the canonical version. It is also
 * requested that these non-binding requests be included along with the
 * license above.
 */
<<<<<


Implementation files to contain:
>>>>>
/*
 * PortAudio Portable Real-Time Audio Library
 * Latest version at: http://www.portaudio.com
 * <platform> Implementation
 * Copyright (c) 1999-2000 <author(s)>
 *
 * Permission is hereby granted, free of charge, to any person obtaining
 * a copy of this software and associated documentation files
 * (the "Software"), to deal in the Software without restriction,
 * including without limitation the rights to use, copy, modify, merge,
 * publish, distribute, sublicense, and/or sell copies of the Software,
 * and to permit persons to whom the Software is furnished to do so,
 * subject to the following conditions:
 *
 * The above copyright notice and this permission notice shall be
 * included in all copies or substantial portions of the Software.
 *
 * THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
 * EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
 * MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.
 * IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR
 * ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF
 * CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION
 * WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
 */

/*
 * The text above constitutes the entire PortAudio license; however,
 * the PortAudio community also makes the following non-binding requests:
 *
 * Any person wishing to distribute modifications to the Software is
 * requested to send the modifications to the original developer so that
 * they can be incorporated into the canonical version. It is also
 * requested that these non-binding requests be included along with the
 * license above.
 */
<<<<<
Steinberg ASIO SDK -- downloaded at build time, not included in this source tree
Copyright (c) 2025 Steinberg Media Technologies GmbH.
https://www.steinberg.net/asiosdk

The ASIO SDK offers GPLv3 or a separately agreed proprietary license.
ASIO-enabled standalone binaries without that agreement are distributed under
GPLv3: https://www.gnu.org/licenses/gpl-3.0.html. This does not change the BSD
license of the original S-MU2000 source or the licenses of non-ASIO builds.
