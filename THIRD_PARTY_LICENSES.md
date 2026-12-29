# Retro Music Player — Third-Party Licenses

Copyright (C) 2026 Retro Music Player contributors. The app is licensed under
**GPL-3.0-or-later** (`LICENSE`); third-party code and assets retain their
own terms. `Scripts/bundle-app.sh` copies this file and `LICENSE.txt` into
`Retro Music Player.app/Contents/Resources/` for display in About & Licenses.
See **GPL/LGPL corresponding source** below for source downloads and rebuild steps.

## Components and provenance

| Component | Version | License | Role |
| :--- | :--- | :--- | :--- |
| RMP LCD CJK (GNU Unifont subset) | 16.0.04 | SIL OFL 1.1 | Native bitmap glyphs for the LCD |
| SpessaSynth Core | 4.4.16 | Apache-2.0 | Selected GS effects ported to native Swift and calibrated against the upstream DSP |
| FluidSynth | 2.6.4 | LGPL-2.1-or-later | Main SoundFont (SF2/SF3/DLS) synth, dynamic `.dylib` |
| libsndfile | 1.2.2 | LGPL-2.1-or-later (embeds GSM610 TU Berlin, ALAC Apache-2.0 and G72x Sun notices — see below) | Sample I/O for FluidSynth (static, PIC) |
| libogg | 1.3.6 | BSD-3-Clause | Ogg container for SF3 (static) |
| libvorbis | 1.3.7 | BSD-3-Clause (incl. TU Berlin preserved notice in `lpc.c` — see below) | Vorbis codec for SF3 (static) |
| FLAC (libraries only) | 1.5.0 | BSD-3-Clause | Required by libsndfile's build gate (static) |
| Opus | 1.6.1 | BSD-3-Clause (incl. Koen Vos and Arm Limited 2024 copyright lines — see below) | Required by libsndfile's build gate (static) |
| 88emu (Gearmulator) | 2.2.30 | GPL-3.0 (see below for derived components) | Roland GS and LA board emulation, static, no ROMs |
| ymfm | commit 7c14828 (2026-12) | BSD-3-Clause | YMF262 (OPL3) chip emulation — the sole FM engine's chip — and YM2203 emulation for PLAY5 (OPNA backend), static |
| ymfmidi | 0.6.0, commit 94b0ab1 | BSD-3-Clause | 32-step volume table, panning, voice-allocation and controller rules transcribed in the in-house Swift original-mode driver for the bundled DMXOPL3 bank (algorithms/data only; no ymfmidi C++ linked — see below) |
| DMXOPL3 timbre bank (`dmxopl.wopl`) | DMXOPL master e83c144; byte-identical to ymfmidi 0.6.0 `GENMIDI.wopl` | MIT (see below) | Bundled default OPL3 timbre bank for the ymfm engine |
| libADLMIDI (algorithm provenance only) | upstream master (reference, 2026-12-20) | MIT for `src/models/model_ail.c` & `src/wopl/wopl_file.h`; GPL-3.0-or-later for `src/adlmidi_opl3.cpp` (`do_ops`, rhythm map) | AIL volume model, scale flags & rhythm assignment followed by the Swift driver for user WOPL banks; no libADLMIDI code linked (see below) |
| GeneralUser GS | 2.0.3 rev.6 | Custom permissive (see below) | Default bundled SoundFont |
| S-MU2000 (including MAME device code) | `Sources/CMU` | BSD-3-Clause | XG emulation; no Yamaha ROMs included |
| SharedMixer | 1.4.0 (C API v1), `Packages/SharedMixer` | MIT | Playback and offline audio processing |
| Signalsmith Basics / Signalsmith DSP | Revisions below | MIT | Reverb and limiter, with DSP headers |
| STFX | Header included with Basics | BSL-1.0 (Boost Software License) | Effect framework |
| libbs2b | 3.1.0 | MIT | Headphone crossfeed |
| libebur128 | 1.2.6 | MIT | EBU R128 loudness and true-peak measurement for offline analysis inside SharedMixer (static, unmodified) |

The app uses macOS libarchive and the `rmp` CLI uses macOS ncurses; neither
system library is bundled. The Fat Man bank (`Tests/Fixtures/fatman.wopl`,
MIT, notice below) and `TestData/Licensed/` (see `docs/TEST_DATA_LICENSES.md`
for individual credits and terms) are test inputs, not app resources.

## RMP LCD CJK — GNU Unifont 16.0.04

`RMPLCD.bin` is a subset repacked by `Scripts/lcd-reference/main.swift` from [GNU Unifont](https://unifoundry.com/pub/unifont/unifont-16.0.04/font-builds/unifont-16.0.04.hex.gz). The font data, separate from the application code and original ASCII glyphs, is distributed under SIL OFL 1.1.

Copyright (C) 1998-2025 Roman Czyborra, Paul Hardy, Qianqian Fang, Andrew Miller, Johnnie Weaver, David Corbett, Nils Moskopp, Rebecca Bettencourt, Minseo Lee, Ho-Seok Ee, et al.

```text
The SIL Open Font License version 1.1 is copied below, and is also
available with a FAQ at http://scripts.sil.org/OFL.


-----------------------------------------------------------
SIL OPEN FONT LICENSE Version 1.1 - 26 February 2007
-----------------------------------------------------------

PREAMBLE
The goals of the Open Font License (OFL) are to stimulate worldwide
development of collaborative font projects, to support the font creation
efforts of academic and linguistic communities, and to provide a free and
open framework in which fonts may be shared and improved in partnership
with others.

The OFL allows the licensed fonts to be used, studied, modified and
redistributed freely as long as they are not sold by themselves. The
fonts, including any derivative works, can be bundled, embedded,
redistributed and/or sold with any software provided that any reserved
names are not used by derivative works. The fonts and derivatives,
however, cannot be released under any other type of license. The
requirement for fonts to remain under this license does not apply
to any document created using the fonts or their derivatives.

DEFINITIONS
"Font Software" refers to the set of files released by the Copyright
Holder(s) under this license and clearly marked as such. This may
include source files, build scripts and documentation.

"Reserved Font Name" refers to any names specified as such after the
copyright statement(s).

"Original Version" refers to the collection of Font Software components as
distributed by the Copyright Holder(s).

"Modified Version" refers to any derivative made by adding to, deleting,
or substituting -- in part or in whole -- any of the components of the
Original Version, by changing formats or by porting the Font Software to a
new environment.

"Author" refers to any designer, engineer, programmer, technical
writer or other person who contributed to the Font Software.

PERMISSION & CONDITIONS
Permission is hereby granted, free of charge, to any person obtaining
a copy of the Font Software, to use, study, copy, merge, embed, modify,
redistribute, and sell modified and unmodified copies of the Font
Software, subject to the following conditions:

1) Neither the Font Software nor any of its individual components,
in Original or Modified Versions, may be sold by itself.

2) Original or Modified Versions of the Font Software may be bundled,
redistributed and/or sold with any software, provided that each copy
contains the above copyright notice and this license. These can be
included either as stand-alone text files, human-readable headers or
in the appropriate machine-readable metadata fields within text or
binary files as long as those fields can be easily viewed by the user.

3) No Modified Version of the Font Software may use the Reserved Font
Name(s) unless explicit written permission is granted by the corresponding
Copyright Holder. This restriction only applies to the primary font name as
presented to the users.

4) The name(s) of the Copyright Holder(s) or the Author(s) of the Font
Software shall not be used to promote, endorse or advertise any
Modified Version, except to acknowledge the contribution(s) of the
Copyright Holder(s) and the Author(s) or with their explicit written
permission.

5) The Font Software, modified or unmodified, in part or in whole,
must be distributed entirely under this license, and must not be
distributed under any other license. The requirement for fonts to
remain under this license does not apply to any document created
using the Font Software.

TERMINATION
This license becomes null and void if any of the above conditions are
not met.

DISCLAIMER
THE FONT SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO ANY WARRANTIES OF
MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT
OF COPYRIGHT, PATENT, TRADEMARK, OR OTHER RIGHT. IN NO EVENT SHALL THE
COPYRIGHT HOLDER BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY,
INCLUDING ANY GENERAL, SPECIAL, INDIRECT, INCIDENTAL, OR CONSEQUENTIAL
DAMAGES, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
FROM, OUT OF THE USE OR INABILITY TO USE THE FONT SOFTWARE OR FROM
OTHER DEALINGS IN THE FONT SOFTWARE.
```

## License notes

### SpessaSynth Core (Apache-2.0)

Copyright © 2026 Spessasus. [Upstream GS effects and implementation notes](https://github.com/spessasus/spessasynth_core/tree/4a6935c3fedc48eb47b378d462e4bd26529c7779/src/synthesizer/audio_engine/effects/gs/implementation).
RMP contributors adapted the 64 SC-88Pro insertion programs, shared filters,
delay lines and conversion tables, system EQ and selected GS send effects to Swift
in `Sources/MidiBackends/Effects/`, changing buffer management, effect sends
and real-time state handling. The reference runner is for offline comparisons;
no JavaScript runtime or Roland binary is distributed. The complete Apache
License 2.0 text reproduced under libsndfile/ALAC below also applies here.

### LGPL-2.1 components (FluidSynth, libsndfile)

Versions, source URLs and SHA-256 checksums for these libraries are
pinned in `Scripts/deps.lock` (the single source of truth, sourced by
`Scripts/fetch-deps.sh`); the extracted pinned sources live under
`Vendor/src/`. The complete, unmodified GNU Lesser General Public License
version 2.1 text is reproduced **once** after the per-component notes below;
each component's applicable copyright/grant lines and special terms are
recorded here individually, because the grant ("2.1 only" vs "2.1-or-later")
comes from each component's own headers, not from the licence text alone.

#### FluidSynth 2.6.4 (LGPL-2.1-or-later, dynamic `.dylib`)

- Pinned: tag `v2.6.4`, commit
  `38a823746e55b19aa703efaecd5933e214bc2d6f` (`Scripts/deps.lock`); shipped as
  `libfluidsynth.3.6.4.dylib` inside `Contents/Frameworks/` via
  `Vendor/Frameworks/FluidSynth.xcframework`.
- Applicable copyright/grant lines (upstream headers, e.g.
  `include/fluidsynth/synth.h` and `src/synth/fluid_synth.c` in the pinned
  source): "Copyright (C) 2003 Peter Hanappe and others." Individual source
  files carry their own holder/year lines in the pinned source, which govern
  those files; `AUTHORS` in the pinned tarball lists contributors. The
  headers grant the library under the GNU Lesser General Public License as
  published by the Free Software Foundation, either version 2.1 of the
  License, or (at your option) any later version.
- Special terms for this build: it is built with `-Denable-libsndfile=ON`,
  so the statically built libsndfile (and its static Ogg/Vorbis/FLAC/Opus
  dependencies, below) is linked into `libfluidsynth`. Six **local
  modifications** are applied by
  `Scripts/fetch-deps.sh` (`build_fluidsynth()`):
  `Scripts/patches/fluidsynth-sfloader-accessor.patch` adds
  `fluid_synth_get_sfloader()` for memory-DLS loading;
  `Scripts/patches/fluidsynth-port-effects.patch` adds optional contiguous
  MIDI channel grouping and per-group reset for native effects. A zero CC91
  gates new reverb input per channel, including SoundFont generator sends.
  `Scripts/patches/fluidsynth-reverb-lpf.patch` filters the input to each
  native reverb group; `Scripts/patches/fluidsynth-voice-drums.patch` adds
  per-key voice controls including a GS drum level curve, and `Scripts/patches/fluidsynth-drum-buses.patch`
  routes key-weighted signals to the supplemental effects.
  `Scripts/patches/fluidsynth-gu-recipes.patch` registers optional virtual
  presets and per-voice synthesis for GeneralUser. The parameter table in
  `Sources/MidiBackends/FluidSynth/GeneralUser.json` contains no sample data.
  All six patches are part of the corresponding
  source for the shipped dylib (see "GPL/LGPL corresponding source" below).

#### libsndfile 1.2.2 (LGPL-2.1-or-later, static, PIC)

- Pinned release tarball (`Scripts/deps.lock`); built static-only into
  `Vendor/prefix/lib/libsndfile.a` and linked into `libfluidsynth`.
- Applicable copyright/grant lines: `include/sndfile.h` carries
  "Copyright (C) 1999-2016 Erik de Castro Lopo <erikd@mega-nerd.com>" and
  `src/sndfile.c` carries "Copyright (C) 1999-2018 Erik de Castro Lopo
  <erikd@mega-nerd.com>"; both state the library is free software under the
  GNU Lesser General Public License as published by the Free Software
  Foundation, either version 2.1 of the License, or (at your option) any
  later version. The tarball's `COPYING` file itself is the LGPL-2.1 text.
- Special terms for this build: statically linked into `libfluidsynth`
  (with the external Xiph codecs below); MPEG support is OFF. No source
  modification.
- libsndfile itself embeds three components under separate notices, all
  linked into the shipped `libfluidsynth` and reproduced here because their
  terms so require (or, for G72x, as attribution):

  **GSM610 (TU Berlin) — notice to be preserved.** `src/GSM610/COPYRIGHT`
  in the pinned tarball; use is permitted provided this notice is not
  removed:

```text
Copyright 1992, 1993, 1994 by Jutta Degener and Carsten Bormann,
Technische Universitaet Berlin

Any use of this software is permitted provided that this notice is not
removed and that neither the authors nor the Technische Universitaet Berlin
are deemed to have made any representations as to the suitability of this
software for any purpose nor are held responsible for any defects of
this software.  THERE IS ABSOLUTELY NO WARRANTY FOR THIS SOFTWARE.

As a matter of courtesy, the authors request to be informed about uses
this software has found, about bugs in this software, and about any
improvements that may be of general interest.

Berlin, 28.11.1994
Jutta Degener
Carsten Bormann
```

  **ALAC (Apple) — Apache License 2.0.** Copyright lines from
  `src/ALAC/alac_decoder.c` (identical in the other ALAC files):
  "Copyright (c) 2011 Apple Inc. All rights reserved." and
  "Copyright (C) 2012-2015 Erik de Castro Lopo
  <erikd@mega-nerd.com>". No NOTICE file is included in the ALAC directory
  of the pinned tarball, so Apache-2.0 section 4(d) NOTICE delivery is not
  triggered; the full official Apache-2.0 text
  (https://www.apache.org/licenses/LICENSE-2.0.txt) is reproduced here:

```text

                                 Apache License
                           Version 2.0, January 2004
                        http://www.apache.org/licenses/

   TERMS AND CONDITIONS FOR USE, REPRODUCTION, AND DISTRIBUTION

   1. Definitions.

      "License" shall mean the terms and conditions for use, reproduction,
      and distribution as defined by Sections 1 through 9 of this document.

      "Licensor" shall mean the copyright owner or entity authorized by
      the copyright owner that is granting the License.

      "Legal Entity" shall mean the union of the acting entity and all
      other entities that control, are controlled by, or are under common
      control with that entity. For the purposes of this definition,
      "control" means (i) the power, direct or indirect, to cause the
      direction or management of such entity, whether by contract or
      otherwise, or (ii) ownership of fifty percent (50%) or more of the
      outstanding shares, or (iii) beneficial ownership of such entity.

      "You" (or "Your") shall mean an individual or Legal Entity
      exercising permissions granted by this License.

      "Source" form shall mean the preferred form for making modifications,
      including but not limited to software source code, documentation
      source, and configuration files.

      "Object" form shall mean any form resulting from mechanical
      transformation or translation of a Source form, including but
      not limited to compiled object code, generated documentation,
      and conversions to other media types.

      "Work" shall mean the work of authorship, whether in Source or
      Object form, made available under the License, as indicated by a
      copyright notice that is included in or attached to the work
      (an example is provided in the Appendix below).

      "Derivative Works" shall mean any work, whether in Source or Object
      form, that is based on (or derived from) the Work and for which the
      editorial revisions, annotations, elaborations, or other modifications
      represent, as a whole, an original work of authorship. For the purposes
      of this License, Derivative Works shall not include works that remain
      separable from, or merely link (or bind by name) to the interfaces of,
      the Work and Derivative Works thereof.

      "Contribution" shall mean any work of authorship, including
      the original version of the Work and any modifications or additions
      to that Work or Derivative Works thereof, that is intentionally
      submitted to Licensor for inclusion in the Work by the copyright owner
      or by an individual or Legal Entity authorized to submit on behalf of
      the copyright owner. For the purposes of this definition, "submitted"
      means any form of electronic, verbal, or written communication sent
      to the Licensor or its representatives, including but not limited to
      communication on electronic mailing lists, source code control systems,
      and issue tracking systems that are managed by, or on behalf of, the
      Licensor for the purpose of discussing and improving the Work, but
      excluding communication that is conspicuously marked or otherwise
      designated in writing by the copyright owner as "Not a Contribution."

      "Contributor" shall mean Licensor and any individual or Legal Entity
      on behalf of whom a Contribution has been received by Licensor and
      subsequently incorporated within the Work.

   2. Grant of Copyright License. Subject to the terms and conditions of
      this License, each Contributor hereby grants to You a perpetual,
      worldwide, non-exclusive, no-charge, royalty-free, irrevocable
      copyright license to reproduce, prepare Derivative Works of,
      publicly display, publicly perform, sublicense, and distribute the
      Work and such Derivative Works in Source or Object form.

   3. Grant of Patent License. Subject to the terms and conditions of
      this License, each Contributor hereby grants to You a perpetual,
      worldwide, non-exclusive, no-charge, royalty-free, irrevocable
      (except as stated in this section) patent license to make, have made,
      use, offer to sell, sell, import, and otherwise transfer the Work,
      where such license applies only to those patent claims licensable
      by such Contributor that are necessarily infringed by their
      Contribution(s) alone or by combination of their Contribution(s)
      with the Work to which such Contribution(s) was submitted. If You
      institute patent litigation against any entity (including a
      cross-claim or counterclaim in a lawsuit) alleging that the Work
      or a Contribution incorporated within the Work constitutes direct
      or contributory patent infringement, then any patent licenses
      granted to You under this License for that Work shall terminate
      as of the date such litigation is filed.

   4. Redistribution. You may reproduce and distribute copies of the
      Work or Derivative Works thereof in any medium, with or without
      modifications, and in Source or Object form, provided that You
      meet the following conditions:

      (a) You must give any other recipients of the Work or
          Derivative Works a copy of this License; and

      (b) You must cause any modified files to carry prominent notices
          stating that You changed the files; and

      (c) You must retain, in the Source form of any Derivative Works
          that You distribute, all copyright, patent, trademark, and
          attribution notices from the Source form of the Work,
          excluding those notices that do not pertain to any part of
          the Derivative Works; and

      (d) If the Work includes a "NOTICE" text file as part of its
          distribution, then any Derivative Works that You distribute must
          include a readable copy of the attribution notices contained
          within such NOTICE file, excluding those notices that do not
          pertain to any part of the Derivative Works, in at least one
          of the following places: within a NOTICE text file distributed
          as part of the Derivative Works; within the Source form or
          documentation, if provided along with the Derivative Works; or,
          within a display generated by the Derivative Works, if and
          wherever such third-party notices normally appear. The contents
          of the NOTICE file are for informational purposes only and
          do not modify the License. You may add Your own attribution
          notices within Derivative Works that You distribute, alongside
          or as an addendum to the NOTICE text from the Work, provided
          that such additional attribution notices cannot be construed
          as modifying the License.

      You may add Your own copyright statement to Your modifications and
      may provide additional or different license terms and conditions
      for use, reproduction, or distribution of Your modifications, or
      for any such Derivative Works as a whole, provided Your use,
      reproduction, and distribution of the Work otherwise complies with
      the conditions stated in this License.

   5. Submission of Contributions. Unless You explicitly state otherwise,
      any Contribution intentionally submitted for inclusion in the Work
      by You to the Licensor shall be under the terms and conditions of
      this License, without any additional terms or conditions.
      Notwithstanding the above, nothing herein shall supersede or modify
      the terms of any separate license agreement you may have executed
      with Licensor regarding such Contributions.

   6. Trademarks. This License does not grant permission to use the trade
      names, trademarks, service marks, or product names of the Licensor,
      except as required for reasonable and customary use in describing the
      origin of the Work and reproducing the content of the NOTICE file.

   7. Disclaimer of Warranty. Unless required by applicable law or
      agreed to in writing, Licensor provides the Work (and each
      Contributor provides its Contributions) on an "AS IS" BASIS,
      WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or
      implied, including, without limitation, any warranties or conditions
      of TITLE, NON-INFRINGEMENT, MERCHANTABILITY, or FITNESS FOR A
      PARTICULAR PURPOSE. You are solely responsible for determining the
      appropriateness of using or redistributing the Work and assume any
      risks associated with Your exercise of permissions under this License.

   8. Limitation of Liability. In no event and under no legal theory,
      whether in tort (including negligence), contract, or otherwise,
      unless required by applicable law (such as deliberate and grossly
      negligent acts) or agreed to in writing, shall any Contributor be
      liable to You for damages, including any direct, indirect, special,
      incidental, or consequential damages of any character arising as a
      result of this License or out of the use or inability to use the
      Work (including but not limited to damages for loss of goodwill,
      work stoppage, computer failure or malfunction, or any and all
      other commercial damages or losses), even if such Contributor
      has been advised of the possibility of such damages.

   9. Accepting Warranty or Additional Liability. While redistributing
      the Work or Derivative Works thereof, You may choose to offer,
      and charge a fee for, acceptance of support, warranty, indemnity,
      or other liability obligations and/or rights consistent with this
      License. However, in accepting such obligations, You may act only
      on Your own behalf and on Your sole responsibility, not on behalf
      of any other Contributor, and only if You agree to indemnify,
      defend, and hold each Contributor harmless for any liability
      incurred by, or claims asserted against, such Contributor by reason
      of your accepting any such warranty or additional liability.

   END OF TERMS AND CONDITIONS

   APPENDIX: How to apply the Apache License to your work.

      To apply the Apache License to your work, attach the following
      boilerplate notice, with the fields enclosed by brackets "[]"
      replaced with your own identifying information. (Don't include
      the brackets!)  The text should be enclosed in the appropriate
      comment syntax for the file format. We also recommend that a
      file or class name and description of purpose be included on the
      same "printed page" as the copyright notice for easier
      identification within third-party archives.

   Copyright [yyyy] [name of copyright owner]

   Licensed under the Apache License, Version 2.0 (the "License");
   you may not use this file except in compliance with the License.
   You may obtain a copy of the License at

       http://www.apache.org/licenses/LICENSE-2.0

   Unless required by applicable law or agreed to in writing, software
   distributed under the License is distributed on an "AS IS" BASIS,
   WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
   See the License for the specific language governing permissions and
   limitations under the License.
```

  **G72x (Sun Microsystems) — header notice.** From `src/G72x/g721.c`
  (identical in `g723_16/24/40.c` in the pinned tarball):

```text
/*
 * This source code is a product of Sun Microsystems, Inc. and is provided
 * for unrestricted use.  Users may copy or modify this source code without
 * charge.
 *
 * SUN SOURCE CODE IS PROVIDED AS IS WITH NO WARRANTIES OF ANY KIND INCLUDING
 * THE WARRANTIES OF DESIGN, MERCHANTIBILITY AND FITNESS FOR A PARTICULAR
 * PURPOSE, OR ARISING FROM A COURSE OF DEALING, USAGE OR TRADE PRACTICE.
 *
 * Sun source code is provided with no support and without any obligation on
 * the part of Sun Microsystems, Inc. to assist in its use, correction,
 * modification or enhancement.
 *
 * SUN MICROSYSTEMS, INC. SHALL HAVE NO LIABILITY WITH RESPECT TO THE
 * INFRINGEMENT OF COPYRIGHTS, TRADE SECRETS OR ANY PATENTS BY THIS SOFTWARE
 * OR ANY PART THEREOF.
 *
 * In no event will Sun Microsystems, Inc. be liable for any lost revenue
 * or profits or other special, indirect and consequential damages, even if
 * Sun has been advised of the possibility of such damages.
 *
 * Sun Microsystems, Inc.
 * 2550 Garcia Avenue
 * Mountain View, California  94043
```

### 88emu / Gearmulator 2.2.30 — GPL version 3

RMP links the native 88emu_bundle from [Gearmulator](https://github.com/dsp56300/gearmulator/tree/451e71abb1bd4c7edb35d7fc7d514456270c7218), with the CPU dependencies pinned in `Scripts/deps.lock`. The combined executable is distributed under GPL version 3; see `LICENSE`. The app's own source remains GPL-3.0-or-later. See `Scripts/emu88`, `Scripts/patches` and `Scripts/fetch-deps.sh` for the headless build and local real-time audio changes. The local `emu88-clean-dac.patch` adds an opt-in boot flag to saturate new-type LA bus overdrive before the reverb and DAC instead of reproducing hardware foldback. No ROMs or device firmware are distributed. Roland, Sound Canvas and GS are trademarks of Roland Corporation; there is no affiliation or endorsement.

Derived components credited by upstream in `doc/88emu_readme.md`:

- Nuked-SC55, Copyright (C) 2021, 2024 nukeykt, GPL-2.0-or-later.
- Nuked-MT32, Copyright (C) 2024, 2025 nukeykt, GPL-2.0-or-later.
- HG61H20R36F emulator in munt, Copyright (C) 2013, 2014 Sergey V. Mikayev, LGPL-2.1-or-later (text below). The standalone libmt32emu library is not linked.

Gearmulator’s RCP decoder (`source/framework/synthLib/midi/rcp*.cpp`) includes code adapted from shingo45endo/rcm2smf, commit `30e744559e554f5aa25fb7c97cdcc5ed994708e8`:
```text
MIT License

Copyright (c) 2019-2026 shingo45endo

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

Gearmulator framework components adapted from MAME (BSD-3-Clause):

- `source/framework/synthLib/mameResamplers.cpp` — Copyright (c) Olivier Galibert.
- `source/framework/hardwareLib/sed1200.h` — Copyright (c) Olivier Galibert, Gearmulator contributors.

```text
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
```

Gearmulator libresample (`source/3rdparty/libresample/LICENSE-BSD.txt`, BSD option):

```text
Copyright (c) 2003, Dominic Mazzoni
All rights reserved.

Redistribution and use in source and binary forms, with or without modification,
are permitted provided that the following conditions are met:

* Redistributions of source code must retain the above copyright notice, this
  list of conditions and the following disclaimer.

* Redistributions in binary form must reproduce the above copyright notice, this
  list of conditions and the following disclaimer in the documentation and/or
  other materials provided with the distribution.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND
ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED
WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE FOR
ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES
(INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES;
LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON
ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
(INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS
SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
```

AsmJit notice (`source/cpu/dsp56300/source/asmjit/LICENSE.md`):

```text
Copyright (c) 2008-2020 The AsmJit Authors

This software is provided 'as-is', without any express or implied
warranty. In no event will the authors be held liable for any damages
arising from the use of this software.

Permission is granted to anyone to use this software for any purpose,
including commercial applications, and to alter it and redistribute it
freely, subject to the following restrictions:

1. The origin of this software must not be misrepresented; you must not
   claim that you wrote the original software. If you use this software
   in a product, an acknowledgment in the product documentation would be
   appreciated but is not required.
2. Altered source versions must be plainly marked as such, and must not be
   misrepresented as being the original software.
3. This notice may not be removed or altered from any source distribution.
```

#### GNU Lesser General Public License version 2.1 (complete text, reproduced once)

The following is the complete, unmodified LGPL-2.1 text as shipped in the
pinned FluidSynth 2.6.4 tarball at `Vendor/src/fluidsynth/LICENSE`. The
other LGPL components ship the same licence version in their own pinned
files (`Vendor/src/sndfile/COPYING` and the component notices above).

```text
                  GNU LESSER GENERAL PUBLIC LICENSE
                       Version 2.1, February 1999

 Copyright (C) 1991, 1999 Free Software Foundation, Inc.
 <https://fsf.org/>
 Everyone is permitted to copy and distribute verbatim copies
 of this license document, but changing it is not allowed.

[This is the first released version of the Lesser GPL.  It also counts
 as the successor of the GNU Library Public License, version 2, hence
 the version number 2.1.]

                            Preamble

  The licenses for most software are designed to take away your
freedom to share and change it.  By contrast, the GNU General Public
Licenses are intended to guarantee your freedom to share and change
free software--to make sure the software is free for all its users.

  This license, the Lesser General Public License, applies to some
specially designated software packages--typically libraries--of the
Free Software Foundation and other authors who decide to use it.  You
can use it too, but we suggest you first think carefully about whether
this license or the ordinary General Public License is the better
strategy to use in any particular case, based on the explanations below.

  When we speak of free software, we are referring to freedom of use,
not price.  Our General Public Licenses are designed to make sure that
you have the freedom to distribute copies of free software (and charge
for this service if you wish); that you receive source code or can get
it if you want it; that you can change the software and use pieces of
it in new free programs; and that you are informed that you can do
these things.

  To protect your rights, we need to make restrictions that forbid
distributors to deny you these rights or to ask you to surrender these
rights.  These restrictions translate to certain responsibilities for
you if you distribute copies of the library or if you modify it.

  For example, if you distribute copies of the library, whether gratis
or for a fee, you must give the recipients all the rights that we gave
you.  You must make sure that they, too, receive or can get the source
code.  If you link other code with the library, you must provide
complete object files to the recipients, so that they can relink them
with the library after making changes to the library and recompiling
it.  And you must show them these terms so they know their rights.

  We protect your rights with a two-step method: (1) we copyright the
library, and (2) we offer you this license, which gives you legal
permission to copy, distribute and/or modify the library.

  To protect each distributor, we want to make it very clear that
there is no warranty for the free library.  Also, if the library is
modified by someone else and passed on, the recipients should know
that what they have is not the original version, so that the original
author's reputation will not be affected by problems that might be
introduced by others.

  Finally, software patents pose a constant threat to the existence of
any free program.  We wish to make sure that a company cannot
effectively restrict the users of a free program by obtaining a
restrictive license from a patent holder.  Therefore, we insist that
any patent license obtained for a version of the library must be
consistent with the full freedom of use specified in this license.

  Most GNU software, including some libraries, is covered by the
ordinary GNU General Public License.  This license, the GNU Lesser
General Public License, applies to certain designated libraries, and
is quite different from the ordinary General Public License.  We use
this license for certain libraries in order to permit linking those
libraries into non-free programs.

  When a program is linked with a library, whether statically or using
a shared library, the combination of the two is legally speaking a
combined work, a derivative of the original library.  The ordinary
General Public License therefore permits such linking only if the
entire combination fits its criteria of freedom.  The Lesser General
Public License permits more lax criteria for linking other code with
the library.

  We call this license the "Lesser" General Public License because it
does Less to protect the user's freedom than the ordinary General
Public License.  It also provides other free software developers Less
of an advantage over competing non-free programs.  These disadvantages
are the reason we use the ordinary General Public License for many
libraries.  However, the Lesser license provides advantages in certain
special circumstances.

  For example, on rare occasions, there may be a special need to
encourage the widest possible use of a certain library, so that it becomes
a de-facto standard.  To achieve this, non-free programs must be
allowed to use the library.  A more frequent case is that a free
library does the same job as widely used non-free libraries.  In this
case, there is little to gain by limiting the free library to free
software only, so we use the Lesser General Public License.

  In other cases, permission to use a particular library in non-free
programs enables a greater number of people to use a large body of
free software.  For example, permission to use the GNU C Library in
non-free programs enables many more people to use the whole GNU
operating system, as well as its variant, the GNU/Linux operating
system.

  Although the Lesser General Public License is Less protective of the
users' freedom, it does ensure that the user of a program that is
linked with the Library has the freedom and the wherewithal to run
that program using a modified version of the Library.

  The precise terms and conditions for copying, distribution and
modification follow.  Pay close attention to the difference between a
"work based on the library" and a "work that uses the library".  The
former contains code derived from the library, whereas the latter must
be combined with the library in order to run.

                  GNU LESSER GENERAL PUBLIC LICENSE
   TERMS AND CONDITIONS FOR COPYING, DISTRIBUTION AND MODIFICATION

  0. This License Agreement applies to any software library or other
program which contains a notice placed by the copyright holder or
other authorized party saying it may be distributed under the terms of
this Lesser General Public License (also called "this License").
Each licensee is addressed as "you".

  A "library" means a collection of software functions and/or data
prepared so as to be conveniently linked with application programs
(which use some of those functions and data) to form executables.

  The "Library", below, refers to any such software library or work
which has been distributed under these terms.  A "work based on the
Library" means either the Library or any derivative work under
copyright law: that is to say, a work containing the Library or a
portion of it, either verbatim or with modifications and/or translated
straightforwardly into another language.  (Hereinafter, translation is
included without limitation in the term "modification".)

  "Source code" for a work means the preferred form of the work for
making modifications to it.  For a library, complete source code means
all the source code for all modules it contains, plus any associated
interface definition files, plus the scripts used to control compilation
and installation of the library.

  Activities other than copying, distribution and modification are not
covered by this License; they are outside its scope.  The act of
running a program using the Library is not restricted, and output from
such a program is covered only if its contents constitute a work based
on the Library (independent of the use of the Library in a tool for
writing it).  Whether that is true depends on what the Library does
and what the program that uses the Library does.

  1. You may copy and distribute verbatim copies of the Library's
complete source code as you receive it, in any medium, provided that
you conspicuously and appropriately publish on each copy an
appropriate copyright notice and disclaimer of warranty; keep intact
all the notices that refer to this License and to the absence of any
warranty; and distribute a copy of this License along with the
Library.

  You may charge a fee for the physical act of transferring a copy,
and you may at your option offer warranty protection in exchange for a
fee.

  2. You may modify your copy or copies of the Library or any portion
of it, thus forming a work based on the Library, and copy and
distribute such modifications or work under the terms of Section 1
above, provided that you also meet all of these conditions:

    a) The modified work must itself be a software library.

    b) You must cause the files modified to carry prominent notices
    stating that you changed the files and the date of any change.

    c) You must cause the whole of the work to be licensed at no
    charge to all third parties under the terms of this License.

    d) If a facility in the modified Library refers to a function or a
    table of data to be supplied by an application program that uses
    the facility, other than as an argument passed when the facility
    is invoked, then you must make a good faith effort to ensure that,
    in the event an application does not supply such function or
    table, the facility still operates, and performs whatever part of
    its purpose remains meaningful.

    (For example, a function in a library to compute square roots has
    a purpose that is entirely well-defined independent of the
    application.  Therefore, Subsection 2d requires that any
    application-supplied function or table used by this function must
    be optional: if the application does not supply it, the square
    root function must still compute square roots.)

These requirements apply to the modified work as a whole.  If
identifiable sections of that work are not derived from the Library,
and can be reasonably considered independent and separate works in
themselves, then this License, and its terms, do not apply to those
sections when you distribute them as separate works.  But when you
distribute the same sections as part of a whole which is a work based
on the Library, the distribution of the whole must be on the terms of
this License, whose permissions for other licensees extend to the
entire whole, and thus to each and every part regardless of who wrote
it.

Thus, it is not the intent of this section to claim rights or contest
your rights to work written entirely by you; rather, the intent is to
exercise the right to control the distribution of derivative or
collective works based on the Library.

In addition, mere aggregation of another work not based on the Library
with the Library (or with a work based on the Library) on a volume of
a storage or distribution medium does not bring the other work under
the scope of this License.

  3. You may opt to apply the terms of the ordinary GNU General Public
License instead of this License to a given copy of the Library.  To do
this, you must alter all the notices that refer to this License, so
that they refer to the ordinary GNU General Public License, version 2,
instead of to this License.  (If a newer version than version 2 of the
ordinary GNU General Public License has appeared, then you can specify
that version instead if you wish.)  Do not make any other change in
these notices.

  Once this change is made in a given copy, it is irreversible for
that copy, so the ordinary GNU General Public License applies to all
subsequent copies and derivative works made from that copy.

  This option is useful when you wish to copy part of the code of
the Library into a program that is not a library.

  4. You may copy and distribute the Library (or a portion or
derivative of it, under Section 2) in object code or executable form
under the terms of Sections 1 and 2 above provided that you accompany
it with the complete corresponding machine-readable source code, which
must be distributed under the terms of Sections 1 and 2 above on a
medium customarily used for software interchange.

  If distribution of object code is made by offering access to copy
from a designated place, then offering equivalent access to copy the
source code from the same place satisfies the requirement to
distribute the source code, even though third parties are not
compelled to copy the source along with the object code.

  5. A program that contains no derivative of any portion of the
Library, but is designed to work with the Library by being compiled or
linked with it, is called a "work that uses the Library".  Such a
work, in isolation, is not a derivative work of the Library, and
therefore falls outside the scope of this License.

  However, linking a "work that uses the Library" with the Library
creates an executable that is a derivative of the Library (because it
contains portions of the Library), rather than a "work that uses the
library".  The executable is therefore covered by this License.
Section 6 states terms for distribution of such executables.

  When a "work that uses the Library" uses material from a header file
that is part of the Library, the object code for the work may be a
derivative work of the Library even though the source code is not.
Whether this is true is especially significant if the work can be
linked without the Library, or if the work is itself a library.  The
threshold for this to be true is not precisely defined by law.

  If such an object file uses only numerical parameters, data
structure layouts and accessors, and small macros and small inline
functions (ten lines or less in length), then the use of the object
file is unrestricted, regardless of whether it is legally a derivative
work.  (Executables containing this object code plus portions of the
Library will still fall under Section 6.)

  Otherwise, if the work is a derivative of the Library, you may
distribute the object code for the work under the terms of Section 6.
Any executables containing that work also fall under Section 6,
whether or not they are linked directly with the Library itself.

  6. As an exception to the Sections above, you may also combine or
link a "work that uses the Library" with the Library to produce a
work containing portions of the Library, and distribute that work
under terms of your choice, provided that the terms permit
modification of the work for the customer's own use and reverse
engineering for debugging such modifications.

  You must give prominent notice with each copy of the work that the
Library is used in it and that the Library and its use are covered by
this License.  You must supply a copy of this License.  If the work
during execution displays copyright notices, you must include the
copyright notice for the Library among them, as well as a reference
directing the user to the copy of this License.  Also, you must do one
of these things:

    a) Accompany the work with the complete corresponding
    machine-readable source code for the Library including whatever
    changes were used in the work (which must be distributed under
    Sections 1 and 2 above); and, if the work is an executable linked
    with the Library, with the complete machine-readable "work that
    uses the Library", as object code and/or source code, so that the
    user can modify the Library and then relink to produce a modified
    executable containing the modified Library.  (It is understood
    that the user who changes the contents of definitions files in the
    Library will not necessarily be able to recompile the application
    to use the modified definitions.)

    b) Use a suitable shared library mechanism for linking with the
    Library.  A suitable mechanism is one that (1) uses at run time a
    copy of the library already present on the user's computer system,
    rather than copying library functions into the executable, and (2)
    will operate properly with a modified version of the library, if
    the user installs one, as long as the modified version is
    interface-compatible with the version that the work was made with.

    c) Accompany the work with a written offer, valid for at
    least three years, to give the same user the materials
    specified in Subsection 6a, above, for a charge no more
    than the cost of performing this distribution.

    d) If distribution of the work is made by offering access to copy
    from a designated place, offer equivalent access to copy the above
    specified materials from the same place.

    e) Verify that the user has already received a copy of these
    materials or that you have already sent this user a copy.

  For an executable, the required form of the "work that uses the
Library" must include any data and utility programs needed for
reproducing the executable from it.  However, as a special exception,
the materials to be distributed need not include anything that is
normally distributed (in either source or binary form) with the major
components (compiler, kernel, and so on) of the operating system on
which the executable runs, unless that component itself accompanies
the executable.

  It may happen that this requirement contradicts the license
restrictions of other proprietary libraries that do not normally
accompany the operating system.  Such a contradiction means you cannot
use both them and the Library together in an executable that you
distribute.

  7. You may place library facilities that are a work based on the
Library side-by-side in a single library together with other library
facilities not covered by this License, and distribute such a combined
library, provided that the separate distribution of the work based on
the Library and of the other library facilities is otherwise
permitted, and provided that you do these two things:

    a) Accompany the combined library with a copy of the same work
    based on the Library, uncombined with any other library
    facilities.  This must be distributed under the terms of the
    Sections above.

    b) Give prominent notice with the combined library of the fact
    that part of it is a work based on the Library, and explaining
    where to find the accompanying uncombined form of the same work.

  8. You may not copy, modify, sublicense, link with, or distribute
the Library except as expressly provided under this License.  Any
attempt otherwise to copy, modify, sublicense, link with, or
distribute the Library is void, and will automatically terminate your
rights under this License.  However, parties who have received copies,
or rights, from you under this License will not have their licenses
terminated so long as such parties remain in full compliance.

  9. You are not required to accept this License, since you have not
signed it.  However, nothing else grants you permission to modify or
distribute the Library or its derivative works.  These actions are
prohibited by law if you do not accept this License.  Therefore, by
modifying or distributing the Library (or any work based on the
Library), you indicate your acceptance of this License to do so, and
all its terms and conditions for copying, distributing or modifying
the Library or works based on it.

  10. Each time you redistribute the Library (or any work based on the
Library), the recipient automatically receives a license from the
original licensor to copy, distribute, link with or modify the Library
subject to these terms and conditions.  You may not impose any further
restrictions on the recipients' exercise of the rights granted herein.
You are not responsible for enforcing compliance by third parties with
this License.

  11. If, as a consequence of a court judgment or allegation of patent
infringement or for any other reason (not limited to patent issues),
conditions are imposed on you (whether by court order, agreement or
otherwise) that contradict the conditions of this License, they do not
excuse you from the conditions of this License.  If you cannot
distribute so as to satisfy simultaneously your obligations under this
License and any other pertinent obligations, then as a consequence you
may not distribute the Library at all.  For example, if a patent
license would not permit royalty-free redistribution of the Library by
all those who receive copies directly or indirectly through you, then
the only way you could satisfy both it and this License would be to
refrain entirely from distribution of the Library.

If any portion of this section is held invalid or unenforceable under any
particular circumstance, the balance of the section is intended to apply,
and the section as a whole is intended to apply in other circumstances.

It is not the purpose of this section to induce you to infringe any
patents or other property right claims or to contest validity of any
such claims; this section has the sole purpose of protecting the
integrity of the free software distribution system which is
implemented by public license practices.  Many people have made
generous contributions to the wide range of software distributed
through that system in reliance on consistent application of that
system; it is up to the author/donor to decide if he or she is willing
to distribute software through any other system and a licensee cannot
impose that choice.

This section is intended to make thoroughly clear what is believed to
be a consequence of the rest of this License.

  12. If the distribution and/or use of the Library is restricted in
certain countries either by patents or by copyrighted interfaces, the
original copyright holder who places the Library under this License may add
an explicit geographical distribution limitation excluding those countries,
so that distribution is permitted only in or among countries not thus
excluded.  In such case, this License incorporates the limitation as if
written in the body of this License.

  13. The Free Software Foundation may publish revised and/or new
versions of the Lesser General Public License from time to time.
Such new versions will be similar in spirit to the present version,
but may differ in detail to address new problems or concerns.

Each version is given a distinguishing version number.  If the Library
specifies a version number of this License which applies to it and
"any later version", you have the option of following the terms and
conditions either of that version or of any later version published by
the Free Software Foundation.  If the Library does not specify a
license version number, you may choose any version ever published by
the Free Software Foundation.

  14. If you wish to incorporate parts of the Library into other free
programs whose distribution conditions are incompatible with these,
write to the author to ask for permission.  For software which is
copyrighted by the Free Software Foundation, write to the Free
Software Foundation; we sometimes make exceptions for this.  Our
decision will be guided by the two goals of preserving the free status
of all derivatives of our free software and of promoting the sharing
and reuse of software generally.

                            NO WARRANTY

  15. BECAUSE THE LIBRARY IS LICENSED FREE OF CHARGE, THERE IS NO
WARRANTY FOR THE LIBRARY, TO THE EXTENT PERMITTED BY APPLICABLE LAW.
EXCEPT WHEN OTHERWISE STATED IN WRITING THE COPYRIGHT HOLDERS AND/OR
OTHER PARTIES PROVIDE THE LIBRARY "AS IS" WITHOUT WARRANTY OF ANY
KIND, EITHER EXPRESSED OR IMPLIED, INCLUDING, BUT NOT LIMITED TO, THE
IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR
PURPOSE.  THE ENTIRE RISK AS TO THE QUALITY AND PERFORMANCE OF THE
LIBRARY IS WITH YOU.  SHOULD THE LIBRARY PROVE DEFECTIVE, YOU ASSUME
THE COST OF ALL NECESSARY SERVICING, REPAIR OR CORRECTION.

  16. IN NO EVENT UNLESS REQUIRED BY APPLICABLE LAW OR AGREED TO IN
WRITING WILL ANY COPYRIGHT HOLDER, OR ANY OTHER PARTY WHO MAY MODIFY
AND/OR REDISTRIBUTE THE LIBRARY AS PERMITTED ABOVE, BE LIABLE TO YOU
FOR DAMAGES, INCLUDING ANY GENERAL, SPECIAL, INCIDENTAL OR
CONSEQUENTIAL DAMAGES ARISING OUT OF THE USE OR INABILITY TO USE THE
LIBRARY (INCLUDING BUT NOT LIMITED TO LOSS OF DATA OR DATA BEING
RENDERED INACCURATE OR LOSSES SUSTAINED BY YOU OR THIRD PARTIES OR A
FAILURE OF THE LIBRARY TO OPERATE WITH ANY OTHER SOFTWARE), EVEN IF
SUCH HOLDER OR OTHER PARTY HAS BEEN ADVISED OF THE POSSIBILITY OF SUCH
DAMAGES.

                     END OF TERMS AND CONDITIONS

           How to Apply These Terms to Your New Libraries

  If you develop a new library, and you want it to be of the greatest
possible use to the public, we recommend making it free software that
everyone can redistribute and change.  You can do so by permitting
redistribution under these terms (or, alternatively, under the terms of the
ordinary General Public License).

  To apply these terms, attach the following notices to the library.  It is
safest to attach them to the start of each source file to most effectively
convey the exclusion of warranty; and each file should have at least the
"copyright" line and a pointer to where the full notice is found.

    <one line to give the library's name and a brief idea of what it does.>
    Copyright (C) <year>  <name of author>

    This library is free software; you can redistribute it and/or
    modify it under the terms of the GNU Lesser General Public
    License as published by the Free Software Foundation; either
    version 2.1 of the License, or (at your option) any later version.

    This library is distributed in the hope that it will be useful,
    but WITHOUT ANY WARRANTY; without even the implied warranty of
    MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
    Lesser General Public License for more details.

    You should have received a copy of the GNU Lesser General Public
    License along with this library; if not, see <https://www.gnu.org/licenses/>.

Also add information on how to contact you by electronic and paper mail.

You should also get your employer (if you work as a programmer) or your
school, if any, to sign a "copyright disclaimer" for the library, if
necessary.  Here is a sample; alter the names:

  Yoyodyne, Inc., hereby disclaims all copyright interest in the
  library `Frob' (a library for tweaking knobs) written by James Random Hacker.

  <signature of Moe Ghoul>, 1 April 1990
  Moe Ghoul, President of Vice

That's all there is to it!
```

### BSD-3-Clause components (libogg, libvorbis, FLAC libraries, Opus)

All four are Xiph.Org components, statically linked (PIC) into the prefix
build and into `libfluidsynth` via libsndfile; none is built shared
(`fetch-deps.sh` fails if any `.dylib` appears in `Vendor/prefix`). Each
component's original `COPYING` file from its pinned tarball is reproduced
verbatim below. Copyright/attribution in brief: libogg / libvorbis /
Opus / FLAC (codec libraries) — Xiph.Org Foundation and the individual
holders named in each text.

#### libogg 1.3.6 — copyright and full licence text (`Vendor/src/ogg/COPYING`)

```text
Copyright (c) 2002, Xiph.org Foundation

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions
are met:

- Redistributions of source code must retain the above copyright
notice, this list of conditions and the following disclaimer.

- Redistributions in binary form must reproduce the above copyright
notice, this list of conditions and the following disclaimer in the
documentation and/or other materials provided with the distribution.

- Neither the name of the Xiph.org Foundation nor the names of its
contributors may be used to endorse or promote products derived from
this software without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
``AS IS'' AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
A PARTICULAR PURPOSE ARE DISCLAIMED.  IN NO EVENT SHALL THE FOUNDATION
OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
(INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
```

#### libvorbis 1.3.7 — copyright and full licence text (`Vendor/src/vorbis/COPYING`)

```text
Copyright (c) 2002-2020 Xiph.org Foundation

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions
are met:

- Redistributions of source code must retain the above copyright
notice, this list of conditions and the following disclaimer.

- Redistributions in binary form must reproduce the above copyright
notice, this list of conditions and the following disclaimer in the
documentation and/or other materials provided with the distribution.

- Neither the name of the Xiph.org Foundation nor the names of its
contributors may be used to endorse or promote products derived from
this software without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
``AS IS'' AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
A PARTICULAR PURPOSE ARE DISCLAIMED.  IN NO EVENT SHALL THE FOUNDATION
OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
(INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
```

Additional preserved notice in libvorbis: `lib/lpc.c` in the pinned
tarball states that the entirety of that file is freely redistributable
on the condition that both copyright notices therein are preserved
without modification, and embeds the following Degener/Bormann notice.
It is not part of the libvorbis `COPYING` text above, so it is reproduced
here verbatim from `lib/lpc.c` lines 23-43:

```text
/* Preserved Copyright: *********************************************/

/* Copyright 1992, 1993, 1994 by Jutta Degener and Carsten Bormann,
Technische Universita"t Berlin

Any use of this software is permitted provided that this notice is not
removed and that neither the authors nor the Technische Universita"t
Berlin are deemed to have made any representations as to the
suitability of this software for any purpose nor are held responsible
for any defects of this software. THERE IS ABSOLUTELY NO WARRANTY FOR
THIS SOFTWARE.

As a matter of courtesy, the authors request to be informed about uses
this software has found, about bugs in this software, and about any
improvements that may be of general interest.

Berlin, 28.11.1994
Jutta Degener
Carsten Bormann

*********************************************************************/
```

#### FLAC 1.5.0 libraries only — copyright and full licence text (`Vendor/src/flac/COPYING.Xiph`)

Only the BSD-licensed FLAC **codec libraries** are built
(`-DBUILD_PROGRAMS=OFF -DBUILD_EXAMPLES=OFF -DBUILD_TESTING=OFF` in
`build_flac()`); the GPL-licensed `flac`/`metaflac` CLI tools present in the
upstream tarball are never compiled, and the GPL tripwire in
`fetch-deps.sh` scans exactly the compiled translation units
(`compile_commands.json`) to enforce this. Accordingly the applicable text
reproduced here is upstream `COPYING.Xiph` **only** — the tarball's
`COPYING.GPL`, `COPYING.LGPL` and `COPYING.FDL` files govern other upstream
components (the CLI programs, other programs/libraries/plugins, and the
documentation, per `README.md` in the pinned tarball) and are intentionally
**not** reproduced as terms of this build; do not substitute the GPL text
for the libraries.

```text
Copyright (C) 2000-2009  Josh Coalson
Copyright (C) 2011-2025  Xiph.Org Foundation

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions
are met:

- Redistributions of source code must retain the above copyright
notice, this list of conditions and the following disclaimer.

- Redistributions in binary form must reproduce the above copyright
notice, this list of conditions and the following disclaimer in the
documentation and/or other materials provided with the distribution.

- Neither the name of the Xiph.Org Foundation nor the names of its
contributors may be used to endorse or promote products derived from
this software without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
``AS IS'' AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
A PARTICULAR PURPOSE ARE DISCLAIMED.  IN NO EVENT SHALL THE FOUNDATION OR
CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL,
EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO,
PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR
PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF
LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING
NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS
SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
```

#### Opus 1.6.1 — copyright and full licence text, including patent notice (`Vendor/src/opus/COPYING`)

The text below is reproduced complete, including the closing paragraph of
the original `COPYING` file stating that Opus is subject to the
royalty-free patent licenses specified at the listed IETF datatracker
disclosures (Xiph.Org Foundation, Microsoft Corporation and Broadcom
Corporation); that paragraph is part of the upstream file, not an addition.
Note also that Opus's third clause, as written upstream, names the Internet
Society, IETF and IETF Trust rather than Xiph.Org.

```text
Copyright 2001-2023 Xiph.Org, Skype Limited, Octasic,
                    Jean-Marc Valin, Timothy B. Terriberry,
                    CSIRO, Gregory Maxwell, Mark Borgerding,
                    Erik de Castro Lopo, Mozilla, Amazon

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions
are met:

- Redistributions of source code must retain the above copyright
notice, this list of conditions and the following disclaimer.

- Redistributions in binary form must reproduce the above copyright
notice, this list of conditions and the following disclaimer in the
documentation and/or other materials provided with the distribution.

- Neither the name of Internet Society, IETF or IETF Trust, nor the
names of specific contributors, may be used to endorse or promote
products derived from this software without specific prior written
permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
``AS IS'' AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT OWNER
OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL,
EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO,
PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR
PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF
LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING
NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS
SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

Opus is subject to the royalty-free patent licenses which are
specified at:

Xiph.Org Foundation:
https://datatracker.ietf.org/ipr/1524/

Microsoft Corporation:
https://datatracker.ietf.org/ipr/1914/

Broadcom Corporation:
https://datatracker.ietf.org/ipr/1526/
```

Additional copyright lines in Opus, not in the collective list in
`COPYING` above: "Copyright (c) 2013, Koen Vos" (`silk/LPC_fit.c`, with
Jean-Marc Valin and Koen Vos also credited as "Written by" in
`src/opus.c` and `src/opus_decoder.c`), and "Copyright (c) 2024 Arm
Limited" (`src/opus.c`, `src/opus_decoder.c`, `celt/mathops.c`).

### GPL/LGPL corresponding source, modifications, and relinking/replacement

Use the application source at the exact build commit together with the pinned upstream sources. For releases, use the matching **Source & License** links and verify the supplied source manifest. SharedMixer and CMU are in the application tree. The 88emu build requires the Gearmulator, dsp56300 and AsmJit sources, not ROMs.

GeneralUser GS is bundled in the app but fetched separately when building
(`Scripts/fetch-deps.sh`, version and hashes in `Scripts/deps.lock`). Neither
Roland nor Yamaha ROMs are supplied. Build recipes alone are not source:
redistributors must make the corresponding source for their exact binaries
available under the applicable licenses and verify access before distribution.

The corresponding source for a distributed build comprises:

- this app's own GPL-3.0-or-later source at the version/commit
  corresponding to the distributed binary (see `LICENSE` and the application source above);
- the complete pinned upstream sources of FluidSynth, libsndfile,
  Gearmulator and its dependencies, and the static Xiph libraries (URLs and
  SHA-256 checksums in `Scripts/deps.lock`), **as modified by this
  project** — namely with `Scripts/patches/fluidsynth-sfloader-accessor.patch`
  followed by `fluidsynth-port-effects.patch`, `fluidsynth-reverb-lpf.patch`,
  `fluidsynth-voice-drums.patch`, `fluidsynth-drum-buses.patch` and
  `fluidsynth-gu-recipes.patch` from
  the same directory applied to FluidSynth, and the 88emu patches,
  applied by `Scripts/fetch-deps.sh` — together with `Scripts/fetch-deps.sh`
  and `Scripts/deps.lock` themselves, so the libraries can be rebuilt from
  that source exactly as shipped;
- the copyright and licence notices in this file (bundled into the app at
  `Contents/Resources/THIRD_PARTY_LICENSES.md`, with `/LICENSE` copied to
  `Contents/Resources/LICENSE.txt`, by `Scripts/bundle-app.sh`).

Modifications must not strip or alter the upstream copyright/licence
notices, and modified library source must be provided as modified so
recipients can see and reuse it under the same licence terms; changes to
the GPL-licensed app code itself are conveyed under GPL-3.0-or-later.

**Rebuilding the libraries.** FluidSynth ships as a replaceable dylib under
`Contents/Frameworks/`. The 88emu library is static; rebuild and relink
the application for changes to it.

1. Rebuild from pinned source (including the static dependencies) from the repository root:

   ```sh
   bash Scripts/fetch-deps.sh --force
   ```

   This downloads the archives pinned in `Scripts/deps.lock` (verifying
   each SHA-256), builds the static prefix under `Vendor/prefix/`, and
   recreates `Vendor/Frameworks/FluidSynth.xcframework` and `Vendor/Frameworks/Emu88.xcframework`.

   **Warning — `--force`/`--clean` wipe local edits under `Vendor/src/`.**
   Whenever a dependency is (re)built, `fetch-deps.sh` re-extracts its
   pinned tarball over `Vendor/src/<dep>` (`rm -rf` first) and only then
   applies the patches from `Scripts/patches/`; any hand edits made inside `Vendor/src/` are destroyed,
   and `--clean` additionally deletes `Vendor/src/`, `Vendor/build/`,
   `Vendor/prefix/` and `Vendor/Frameworks/`. The per-dependency stamps
   in `Vendor/build/.stamps` track `Scripts/deps.lock` (and, for FluidSynth,
   its patch files). Edits under `Vendor/src/` alone may therefore be skipped
   on a plain re-run. Therefore, to relink a **modified** LGPL
   library: first save your changes outside `Vendor/src/` (as a patch
   file, or a copied source tree); a change stored as a patch under
   `Scripts/patches/` and wired into the corresponding `build_<dep>()`
   in `fetch-deps.sh` survives `--force`, whereas an in-place edit under
   `Vendor/src/` does not — re-apply your saved patch after extraction
   (or build that one dependency manually from your copied tree using
   the CMake options in `fetch-deps.sh`) before re-running this step, so
   the modified code is actually linked into the rebuilt dylib.
2. Re-bundle (or replace in place). Re-running `Scripts/bundle-app.sh`
   rebuilds the app and copies the rebuilt FluidSynth dylib into
   `Contents/Frameworks/` with the install-name rewrite and signing
   described above. To replace a dylib in an existing bundle by hand
   instead: keep the same file name (`libfluidsynth.3.6.4.dylib`), copy it into `Contents/Frameworks/`, reset
   its install name with
   `install_name_tool -id "@executable_path/../Frameworks/<name>" <dylib>`,
   and re-sign the dylib and the app (`codesign --force --sign -`) — the
   bundle's ad-hoc signatures no longer cover a replaced binary. A
   replacement under a different file name will not be loaded unless the
   executable's load commands are updated to match.

### GeneralUser GS v2.0.3 — License v2.0 (S. Christian Collins)

The optional RMP GU4 test build uses a modified bank with additional presets and offline renders derived from this SoundFont by `Scripts/gu-voices.py`. No ROM samples are included.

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

## ymfm YMF262 (OPL3) (BSD-3-Clause) — the sole FM engine

- The app's only FM (OPL3) engine is the YMF262 chip emulation from Aaron
  Giles' ymfm (BSD-3-Clause, commit
  `7c14828549bcfc0fde5347aa32518eb25386d68b`,
  https://github.com/aaronsgiles/ymfm; full license text in the ymfm
  section below, which covers both chips). Chip-level synthesis
  (register-level YMF262 rendering) is ymfm's.
- The Swift driver in `Sources/MidiBackends/YMFM262/`
  (GPL-3.0-or-later, like the rest of the app) is **not wholly original**:
  its voice-level algorithm tables and formulas follow upstream sources,
  including [libADLMIDI](https://github.com/Wohlstand/libADLMIDI):
  - The `do_ops` table (which operators of a 2-op/4-op voice pair get the
    channel-volume/expression scaling, per FM/AM connection) follows
    `OPL3::touchNote` in libADLMIDI's `src/adlmidi_opl3.cpp`. That file is
    GPL-3.0-or-later: "Original ADLMIDI code: Copyright (c) 2010-2014
    Joel Yliluoma <bisqwit@iki.fi>; ADLMIDI Library API: Copyright (c)
    2015-2026 Vitaly Novichkov <admin@wohlnet.ru>".
  - The AIL volume model (`oplModel_ailVolume` and its 16-entry velocity
    graph `s_ail_vel_graph`) follows libADLMIDI's `src/models/model_ail.c`.
    Copyright (c) 2025-2026 Vitaly Novichkov <admin@wohlnet.ru>, MIT License
    (full text below).
  - The rhythm-mode operator assignment (which physical operator(s) each
    drum kind uses) follows `g_operatorsMap` in `src/adlmidi_opl3.cpp`
    (GPL-3.0-or-later header above), and the WOPL rhythm-mode flag bits
    (`WOPL_RhythmModeMask`, 0x38) follow `src/wopl/wopl_file.h`:
    "Wohlstand's OPL3 Bank File, Copyright (c) 2015-2026 Vitaly Novichkov
    <admin@wohlnet.ru>", MIT License.
  - For the bundled DMXOPL3 bank only, the 32-step volume table and the
    panning rules follow ymfmidi (BSD-3-Clause; see the ymfmidi section
    below). The CC11 expression synthesis feeding that table is the AIL
    CC7*CC11 stage above, not upstream ymfmidi behavior.
- Difference from linking upstream drivers: no libADLMIDI or ymfmidi code,
  library, or binary is linked into, shipped with, or called by the app,
  and there is no vendored OPLPlayer in the build; sound is rendered by
  the in-house Swift driver over ymfm's YMF262 master. Only the
  tables/formulas listed above were ported into this project's Swift
  driver, under their respective licenses, and they are credited here as
  upstream sources. The WOPL bank parser/register planning in this
  project likewise implement Wohlstand's published WOPL layout under
  GPL-3.0-or-later.
- The app itself remains **GPL-3.0-or-later** (see `/LICENSE`); this file +
  `/LICENSE` + the pinned source builds are the compliance basis, and the
  bundle step must convey the GPL notice and source availability.

MIT License notice for `model_ail.c` (Copyright (c) 2025-2026 Vitaly
Novichkov) and `wopl_file.h` (Copyright (c) 2015-2026 Vitaly Novichkov),
reproduced as its terms require:

```text
MIT License

Copyright (c) 2025-2026 Vitaly Novichkov <admin@wohlnet.ru> (model_ail.c)
Copyright (c) 2015-2026 Vitaly Novichkov <admin@wohlnet.ru> (wopl_file.h)

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## DMXOPL3 timbre bank (MIT) — bundled default OPL3 bank

- The bundled `dmxopl.wopl` (SHA-256
  `f2e7fb4b644f26f0650b41b8f7d324dedd86c420d14d156f4bae9a1e58be9161`,
  212069 bytes) is byte-identical to both `GENMIDI(GS).wopl` in
  sneakernets/DMXOPL (master commit
  `e83c144a2e6d3c283e20f9d16d011126931892f5`, 2018-07-13) and
  `GENMIDI.wopl` in devinacker/ymfmidi (master commit
  `94b0ab10f901c2208ffe8c28f7373e56a782dde7`, version 0.6.0, 2024-08-24).
  Verified by SHA-256 comparison against both upstream files.
- WOPL v3 header: 22 melodic banks + 3 percussion banks; bank flags
  `0x00` (deep tremolo off, deep vibrato off, MT-32 defaults off);
  volume-model byte 0. Bank 0 is the GM bank (MSB 0 / LSB 0); the
  remaining banks are GS/XG banks. Not bundled: DMXOPL's repository-root
  `GENMIDI.wopl` (SHA-256
  `87bc5cf20e49a37e15557c52d95d25ffd153728ff8dcfb8166f92469cfe39862`,
  16983 bytes, 1 melodic + 1 percussion bank, volume-model byte 1) is a
  different GM-only file and is not byte-identical to ymfmidi's bank.
- Credit, per the DMXOPL README ("I'd like to use this in my project.
  Go ahead, just give credit"): "DMXOPL3 by Sneakernets". Upstream:
  https://github.com/sneakernets/DMXOPL . Users may select their own
  WOPL bank in Settings; the bundled bank is only the default, and
  user-selected external banks keep the AIL volume model credited in
  the ymfm section above.
- Full MIT license text, as its terms require (the upstream `LICENSE`
  file leaves the copyright holder's name blank after
  `Copyright (c) 2017`; reproduced verbatim):

```text
MIT License

Copyright (c) 2017

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## ymfmidi (BSD-3-Clause) — algorithms transcribed for original mode (no ymfmidi C++ linked)

- Devin Acker's ymfmidi (https://github.com/devinacker/ymfmidi, master
  commit `94b0ab10f901c2208ffe8c28f7373e56a782dde7`, version 0.6.0,
  2024-08-24), BSD-3-Clause (full text below). The bundled bank file is
  adopted from DMXOPL under MIT above; ymfmidi's BSD license does not
  relicense that bank, and the two are credited separately.
- No ymfmidi C++ code is linked, shipped, or called by the app. The
  professional-mode Swift driver follows ymfmidi's `updateVolume` and
  `updatePanning` algorithms, and the original-mode Swift driver
  (`YMF262Backend(original: true)`) transcribes `src/player.cpp` at
  commit `94b0ab1` (voice allocation/stealing, channel defaults,
  controller handling, pitch calculation) in Swift under this
  BSD-3-Clause license; only the pre-existing ymfm chip core
  (`cymf262`) is linked, as credited in the ymfm entry above.
- For the bundled DMXOPL3 bank the in-house Swift drivers follow ymfmidi's:
  - `updateVolume` uses the 32-entry `opl_volume_map`
    (80, 63, 40, 36, 32, 28, 23, 21, 19, 17, 15, 14, 13, 12, 11, 10, 9, 8,
    7, 6, 5, 5, 4, 4, 3, 3, 2, 2, 1, 1, 0, 0), indexed by
    `(velocity * channel volume) >> 9` and added to the active
    carriers' operator levels (capped at `0x3f`). ymfmidi's own comment
    on the table reads: "lookup table shamelessly stolen from
    Nuke.YKT" — the table's origin is credited to Nuke.YKT as upstream
    records it; no separate license terms for that table are stated
    upstream, and none are claimed here.
  - `updatePanning` (stereo only): channel pan `< 32` selects the left
    output only, pan `>= 96` selects the right output only, otherwise
    both outputs (the Swift driver maps these to the YMF262 stereo bits
    `0x10` / `0x20` / `0x30`).
  - Note ymfmidi's WOPL loader states global LFO flags and volume
    model options are "currently not supported"; the bundled bank's
    header flags/volume-model byte are therefore not misrepresented as
    ymfmidi behavior.
  - The channel volume fed to the table is this project's AIL CC7*CC11
    synthesis (libADLMIDI `model_ail.c`, MIT, above): ymfmidi has no
    CC11 case, so at CC11=127 the synthesis returns CC7 exactly and
    upstream TLs are reproduced exactly.
- User-selected external WOPL banks are unaffected by this adoption
  and keep the AIL volume model credited in the ymfm section above.
- Full BSD-3-Clause license text, as its terms require:

```text
BSD 3-Clause License

Copyright (c) 2021-2024, Devin Acker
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

## The Fat Man timbre bank (MIT) — test fixture only (not bundled)

- Tone libraries for OPL2 and OPL3 chips produced by The Fat Man, developed
  by K. Weston Phelan and George Alistair Sanger. Upstream timbres:
  https://github.com/Wohlstand/TheFatManOPL (MIT; notice below).
- The former bundled `fatman.wopl` (SHA-256
  `ef3bc6e8f7c7aa7d22233c7596293456703196fafe2d996cae89f028d7760f92`) now lives
  at `Tests/Fixtures/fatman.wopl` as test-fixture input only and is not
  shipped in the app; the bundled default bank is DMXOPL3 above. That file is
  a project-local **2-operator conversion derived from AIL Fat Man bank data**.
  It is not bit-identical to, and is not claimed to be, any specific upstream
  Fat Man file.
- Full MIT license text, as its terms require:

```text
Tone libraries for OPL2 and OPL3 chips produced by The Fat Man.

Developed by K. Weston Phelan and George Alistair Sanger

Copyright (c) 1993-2025 The Fat Man (TM)
----
MIT License

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## ymfm (BSD-3-Clause) — OPNA backend for PLAY5 / DK4

- Aaron Giles' Yamaha FM/SSG emulation (https://github.com/aaronsgiles/ymfm),
  the MAME chip cores. The linked chips are the YM2203 (3 FM + 3 SSG, through
  the C facade in `Scripts/ymfm/`, GPL-3.0-or-later, this project) and the
  YMF262 (OPL3, the sole FM engine — see the section above).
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

Retro Music Player builds the [S-MU2000](https://github.com/tarboh/S-MU2000)
core from `Sources/CMU`, including modified BSD-3-Clause MAME devices under
`src/mame/`. No Yamaha ROMs are supplied. The complete upstream `LICENSE` and
`NOTICE.txt` follow unchanged. Their references to plug-ins, Windows audio
adapters, editors, artwork and tools describe upstream distributions, not
additional components shipped in this macOS app.

**SH-2 attribution correction for this build:** The per-file BSD-3-Clause
headers take precedence over the upstream notice's `sh2.*` summary:

- `Sources/CMU/src/mame/cpu/sh2.cpp` — Copyright (c) Juergen Buchmueller, R. Belmont
- `Sources/CMU/src/mame/cpu/sh2.h` — Copyright (c) Juergen Buchmueller
- `Sources/CMU/src/mame/cpu/sh.cpp` and `sh.h` — Copyright (c) David Haywood

The MAME redistribution conditions and disclaimer below apply to these files.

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

## SharedMixer 1.4.0 (C API v1) — playback and offline audio processing

The SwiftPM source export in `Packages/SharedMixer` (SharedMixer 1.4.0,
C API v1) includes the following components and notices. Release 1.4.0 adds a
true-peak output ceiling (`sm_settings.output_ceiling_db`, settings version 2,
library version 0x010400); the app sets it to −1 dBFS. Version 1 settings
snapshots remain accepted. Signalsmith Basics is
patched to reset the fourth reverb delay and to cache the reverb decay and
input gains until the decay time or room size changes, so a fixed setting no
longer repeats the same exponentials and powers on every audio block; libbs2b
is patched to preserve floating-point peaks before limiting. libebur128 1.2.6
is compiled into the same target and left unmodified: SharedMixer serialises
its calls because `ebur128_init` rewrites shared gate tables. Its meter API
reports EBU R128 loudness and true peak for offline analysis; the app does not
enable track loudness levelling. Upstream: <https://github.com/jiixyj/libebur128> tag v1.2.6 (source tarball SHA-256 `baa7fc293a3d4651e244d8022ad03ab797ca3c2ad8442c43199afe8059faa613`); the three vendored files `ebur128.c`, `ebur128.h` and `COPYING` were byte-compared against that tag on 2026-12-24 and are covered by the SharedMixer tree hash in `Scripts/deps.lock`. The STFX header carries a separate Boost
license, not the Basics MIT license.

### shared_mixer (MIT)

```text
MIT License

Copyright (c) 2026 shared_mixer contributors

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

### Signalsmith Basics (MIT, 369e906e03760ec219d07b06fa06dc4fd099f377)

```text
Copyright 2022-2025 Signalsmith Audio / Geraint Luff

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the “Software”), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED “AS IS”, WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
```

### Signalsmith DSP (MIT, ca390d28c41ea5108a528e2e81faa4088f2f8ac8)

```text
MIT License

Copyright (c) 2021 Geraint Luff / Signalsmith Audio Ltd.

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

### libbs2b 3.1.0 (MIT)

```text
Copyright (c) 2005 Boris Mikhaylov

Permission is hereby granted, free of charge, to any person obtaining
a copy of this software and associated documentation files (the
"Software"), to deal in the Software without restriction, including
without limitation the rights to use, copy, modify, merge, publish,
distribute, sublicense, and/or sell copies of the Software, and to
permit persons to whom the Software is furnished to do so, subject to
the following conditions:

The above copyright notice and this permission notice shall be
included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.
IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY
CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT,
TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE
SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
```

### libebur128 1.2.6 (MIT)

`Core/deps/libebur128` in `Packages/SharedMixer`; the version comes from
`ebur128.h` (`EBUR128_VERSION_MAJOR`/`MINOR`/`PATCH`). The source copy is
unmodified; the upstream `COPYING` text is reproduced here.

```text
Copyright (c) 2011 Jan Kokemüller

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in
all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
THE SOFTWARE.
```

### STFX (Copyright 2021–2022 Geraint Luff / Signalsmith Audio Ltd)

```text
Boost Software License - Version 1.0 - August 17th, 2003

Permission is hereby granted, free of charge, to any person or organization
obtaining a copy of the software and accompanying documentation covered by
this license (the "Software") to use, reproduce, display, distribute,
execute, and transmit the Software, and to prepare derivative works of the
Software, and to permit third-parties to whom the Software is furnished to
do so, all subject to the following:

The copyright notices in the Software and this entire statement, including
the above license grant, this restriction and the following disclaimer,
must be included in all copies of the Software, in whole or in part, and
all derivative works of the Software, unless such copies or derivative
works are solely in the form of machine-executable object code generated by
a source language processor.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE, TITLE AND NON-INFRINGEMENT. IN NO EVENT
SHALL THE COPYRIGHT HOLDERS OR ANYONE DISTRIBUTING THE SOFTWARE BE LIABLE
FOR ANY DAMAGES OR OTHER LIABILITY, WHETHER IN CONTRACT, TORT OR OTHERWISE,
ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER
DEALINGS IN THE SOFTWARE.
```
