// SPDX-License-Identifier: GPL-3.0-or-later
// MU100 effect addresses pp. 5–10, parameters pp. 11–22, conversions pp. 25–27.
// Presets from Yamaha XG Effect Default Data v1.35. 52H follows the p.9 grid.
// Inline data only. No dictionary or lazily allocated collection on the audio thread.
public enum XGEffectTable {
    public struct Model: Sendable {
        public let page: Int
        public let control: Int?  // one-based, insertion connection only
        public let defaults: SIMD16<UInt16>
        public let blocks: Int  // reverb 1, chorus 2, variation 4, insertion 8
        fileprivate let layout: Int
    }

    public static func model(_ id: UInt16) -> Model? {
        switch id {
        case 0x0000:  // NO EFFECT
            Model(page: 6, control: nil, defaults: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0], blocks: 7, layout: 0)
        case 0x0100:  // HALL 1
            Model(page: 11, control: 10, defaults: [18, 10, 8, 13, 49, 0, 0, 0, 0, 40, 0, 4, 50, 8, 64, 0], blocks: 13, layout: 1)
        case 0x0101:  // HALL 2
            Model(page: 11, control: 10, defaults: [25, 10, 28, 6, 46, 0, 0, 0, 0, 40, 13, 3, 74, 7, 64, 0], blocks: 13, layout: 1)
        case 0x0200:  // ROOM 1
            Model(page: 11, control: 10, defaults: [5, 10, 16, 4, 49, 0, 0, 0, 0, 40, 5, 3, 64, 8, 64, 0], blocks: 13, layout: 1)
        case 0x0201:  // ROOM 2
            Model(page: 11, control: 10, defaults: [12, 10, 5, 4, 38, 0, 0, 0, 0, 40, 0, 4, 50, 8, 64, 0], blocks: 13, layout: 1)
        case 0x0202:  // ROOM 3
            Model(page: 11, control: 10, defaults: [9, 10, 47, 5, 36, 0, 0, 0, 0, 40, 0, 4, 60, 8, 64, 0], blocks: 13, layout: 1)
        case 0x0300:  // STAGE 1
            Model(page: 11, control: 10, defaults: [19, 10, 16, 7, 54, 0, 0, 0, 0, 40, 0, 3, 64, 6, 64, 0], blocks: 13, layout: 1)
        case 0x0301:  // STAGE 2
            Model(page: 11, control: 10, defaults: [11, 10, 16, 7, 51, 0, 0, 0, 0, 40, 2, 2, 64, 6, 64, 0], blocks: 13, layout: 1)
        case 0x0400:  // PLATE
            Model(page: 11, control: 10, defaults: [25, 10, 6, 8, 49, 0, 0, 0, 0, 40, 2, 3, 64, 5, 64, 0], blocks: 13, layout: 1)
        case 0x1000:  // WHITE ROOM
            Model(page: 11, control: 10, defaults: [9, 5, 11, 0, 46, 30, 50, 70, 7, 40, 34, 4, 64, 7, 64, 0], blocks: 5, layout: 2)
        case 0x1100:  // TUNNEL
            Model(page: 11, control: 10, defaults: [48, 6, 19, 0, 44, 33, 52, 70, 16, 40, 20, 4, 64, 7, 64, 0], blocks: 5, layout: 2)
        case 0x1200:  // CANYON
            Model(page: 11, control: 10, defaults: [59, 6, 63, 0, 45, 34, 62, 91, 13, 40, 25, 4, 64, 4, 64, 0], blocks: 5, layout: 2)
        case 0x1300:  // BASEMENT
            Model(page: 11, control: 10, defaults: [3, 6, 3, 0, 34, 26, 29, 59, 15, 40, 32, 4, 64, 8, 64, 0], blocks: 5, layout: 2)
        case 0x0500:  // DELAY L,C,R
            Model(page: 12, control: 10, defaults: [3333, 1667, 5000, 5000, 74, 100, 10, 0, 0, 32, 0, 60, 28, 64, 46, 64], blocks: 12, layout: 3)
        case 0x0600:  // DELAY L,R
            Model(page: 12, control: 10, defaults: [2500, 3750, 3752, 3750, 87, 10, 0, 0, 0, 32, 0, 60, 28, 64, 46, 64], blocks: 12, layout: 4)
        case 0x0700:  // ECHO
            Model(page: 12, control: 10, defaults: [1700, 80, 1780, 80, 10, 1700, 1780, 0, 0, 40, 0, 60, 28, 64, 46, 64], blocks: 12, layout: 5)
        case 0x0800:  // CROSS DELAY
            Model(page: 12, control: 10, defaults: [1700, 1750, 111, 1, 10, 0, 0, 0, 0, 32, 0, 60, 28, 64, 46, 64], blocks: 12, layout: 6)
        case 0x0900:  // ER 1
            Model(page: 13, control: 10, defaults: [0, 19, 5, 16, 64, 0, 46, 0, 0, 32, 5, 0, 10, 0, 0, 0], blocks: 4, layout: 7)
        case 0x0901:  // ER 2
            Model(page: 13, control: 10, defaults: [2, 7, 10, 16, 64, 3, 46, 0, 0, 32, 5, 2, 10, 0, 0, 0], blocks: 4, layout: 7)
        case 0x0A00:  // GATE REVERB
            Model(page: 13, control: 10, defaults: [0, 15, 6, 2, 64, 0, 44, 0, 0, 32, 4, 3, 10, 0, 0, 0], blocks: 4, layout: 8)
        case 0x0B00:  // REVERSE GATE
            Model(page: 13, control: 10, defaults: [1, 19, 8, 3, 64, 0, 47, 0, 0, 32, 6, 3, 10, 0, 0, 0], blocks: 4, layout: 8)
        case 0x1400:  // KARAOKE 1
            Model(page: 13, control: 10, defaults: [63, 97, 0, 48, 0, 0, 0, 0, 0, 64, 0, 0, 0, 0, 0, 0], blocks: 12, layout: 9)
        case 0x1401:  // KARAOKE 2
            Model(page: 13, control: 10, defaults: [55, 105, 0, 50, 0, 0, 0, 0, 0, 64, 0, 0, 0, 0, 0, 0], blocks: 12, layout: 9)
        case 0x1402:  // KARAOKE 3
            Model(page: 13, control: 10, defaults: [43, 110, 14, 53, 0, 0, 0, 0, 0, 64, 0, 0, 0, 0, 0, 0], blocks: 12, layout: 9)
        case 0x4100:  // CHORUS 1
            Model(page: 13, control: 10, defaults: [6, 54, 77, 106, 0, 28, 64, 46, 64, 64, 46, 64, 10, 0, 0, 0], blocks: 14, layout: 10)
        case 0x4101:  // CHORUS 2
            Model(page: 13, control: 10, defaults: [8, 63, 64, 30, 0, 28, 62, 42, 58, 64, 46, 64, 10, 0, 0, 0], blocks: 14, layout: 10)
        case 0x4102:  // CHORUS 3
            Model(page: 13, control: 10, defaults: [4, 44, 64, 110, 0, 28, 64, 46, 66, 64, 46, 64, 10, 0, 0, 0], blocks: 14, layout: 10)
        case 0x4108:  // CHORUS 4
            Model(page: 13, control: 10, defaults: [9, 32, 69, 104, 0, 28, 64, 46, 64, 64, 46, 64, 10, 0, 1, 0], blocks: 14, layout: 10)
        case 0x4200:  // CELESTE 1
            Model(page: 13, control: 10, defaults: [12, 32, 64, 0, 0, 28, 64, 46, 64, 127, 40, 68, 10, 0, 0, 0], blocks: 14, layout: 10)
        case 0x4201:  // CELESTE 2
            Model(page: 13, control: 10, defaults: [28, 18, 90, 2, 0, 28, 62, 42, 60, 84, 40, 68, 10, 0, 0, 0], blocks: 14, layout: 10)
        case 0x4202:  // CELESTE 3
            Model(page: 13, control: 10, defaults: [4, 63, 44, 2, 0, 28, 64, 46, 68, 127, 40, 68, 10, 0, 0, 0], blocks: 14, layout: 10)
        case 0x4208:  // CELESTE 4
            Model(page: 13, control: 10, defaults: [8, 29, 64, 0, 0, 28, 64, 51, 66, 127, 40, 68, 10, 0, 1, 0], blocks: 14, layout: 10)
        case 0x4300:  // FLANGER 1
            Model(page: 14, control: 10, defaults: [14, 14, 104, 2, 0, 28, 64, 46, 64, 96, 40, 64, 10, 4, 0, 0], blocks: 14, layout: 11)
        case 0x4301:  // FLANGER 2
            Model(page: 14, control: 10, defaults: [32, 17, 26, 2, 0, 28, 64, 46, 60, 96, 40, 64, 10, 4, 0, 0], blocks: 14, layout: 11)
        case 0x4308:  // FLANGER 3
            Model(page: 14, control: 10, defaults: [4, 109, 109, 2, 0, 28, 64, 46, 64, 127, 40, 64, 10, 4, 0, 0], blocks: 14, layout: 11)
        case 0x4400:  // SYMPHONIC
            Model(page: 14, control: 10, defaults: [12, 25, 16, 0, 0, 28, 64, 46, 64, 127, 46, 64, 10, 0, 0, 0], blocks: 14, layout: 12)
        case 0x5700:  // ENSEMBLE DETUNE
            Model(page: 14, control: 10, defaults: [54, 0, 0, 0, 0, 0, 0, 0, 0, 64, 28, 64, 46, 64, 0, 0], blocks: 14, layout: 13)
        case 0x5800:  // AMBIENCE
            Model(page: 14, control: 10, defaults: [114, 0, 0, 0, 0, 28, 64, 46, 64, 64, 0, 0, 0, 0, 0, 0], blocks: 4, layout: 14)
        case 0x4500:  // ROTARY SPEAKER
            Model(page: 15, control: 1, defaults: [81, 35, 0, 0, 0, 24, 60, 45, 54, 127, 33, 52, 30, 0, 0, 0], blocks: 12, layout: 15)
        case 0x5600:  // 2WAY ROTARY SPEAKER
            Model(page: 15, control: 1, defaults: [16, 26, 35, 70, 0, 24, 60, 45, 54, 127, 31, 45, 0, 0, 0, 0], blocks: 4, layout: 16)
        case 0x4600:  // TREMOLO
            Model(page: 15, control: 1, defaults: [83, 56, 0, 0, 0, 28, 64, 46, 64, 127, 40, 64, 10, 64, 0, 0], blocks: 12, layout: 17)
        case 0x4700:  // AUTO PAN
            Model(page: 15, control: 1, defaults: [76, 80, 32, 5, 0, 28, 64, 46, 64, 127, 40, 64, 10, 0, 0, 0], blocks: 12, layout: 18)
        case 0x4800:  // PHASER 1
            Model(page: 16, control: 10, defaults: [8, 111, 74, 104, 0, 28, 64, 46, 64, 64, 6, 1, 0, 0, 0, 0], blocks: 14, layout: 19)
        case 0x4808:  // PHASER 2
            Model(page: 16, control: 10, defaults: [8, 111, 74, 108, 0, 28, 64, 46, 64, 64, 5, 0, 4, 0, 0, 0], blocks: 4, layout: 20)
        case 0x4900:  // DISTORTION
            Model(page: 16, control: 1, defaults: [40, 20, 72, 53, 48, 0, 43, 74, 10, 127, 120, 0, 0, 0, 0, 0], blocks: 12, layout: 21)
        case 0x4901:  // COMP+DISTORTION
            Model(page: 17, control: 1, defaults: [40, 20, 72, 53, 48, 0, 43, 74, 10, 127, 120, 6, 2, 100, 4, 0], blocks: 4, layout: 22)
        case 0x4A00:  // OVER DRIVE
            Model(page: 16, control: 1, defaults: [29, 24, 68, 45, 55, 0, 41, 72, 10, 127, 104, 0, 0, 0, 0, 0], blocks: 12, layout: 21)
        case 0x4B00:  // AMP SIMULATOR
            Model(page: 16, control: 1, defaults: [39, 1, 48, 55, 0, 0, 0, 0, 0, 127, 112, 0, 0, 0, 0, 0], blocks: 12, layout: 23)
        case 0x4C00:  // 3BAND EQ(MONO)
            Model(page: 17, control: nil, defaults: [70, 34, 60, 10, 70, 28, 46, 0, 0, 127, 0, 0, 0, 0, 0, 0], blocks: 12, layout: 24)
        case 0x4D00:  // 2BAND EQ(STEREO)
            Model(page: 17, control: nil, defaults: [28, 70, 46, 70, 0, 0, 0, 0, 0, 127, 34, 64, 10, 0, 0, 0], blocks: 12, layout: 25)
        case 0x4E00:  // AUTO WAH(LFO)
            Model(page: 17, control: 3, defaults: [70, 56, 39, 25, 0, 28, 66, 46, 64, 127, 0, 0, 0, 0, 0, 0], blocks: 12, layout: 26)
        case 0x4E01:  // AUTO WAH+DIST
            Model(page: 18, control: 3, defaults: [40, 73, 26, 29, 0, 28, 66, 46, 64, 127, 30, 72, 74, 53, 48, 0], blocks: 4, layout: 27)
        case 0x4E02:  // AUTO WAH+ODRV
            Model(page: 18, control: 3, defaults: [48, 64, 32, 23, 0, 28, 66, 46, 64, 127, 29, 68, 72, 45, 55, 0], blocks: 4, layout: 27)
        case 0x5200:  // TOUCH WAH 1
            Model(page: 18, control: 2, defaults: [36, 0, 30, 0, 0, 28, 66, 46, 64, 127, 0, 0, 0, 0, 0, 0], blocks: 12, layout: 28)
        case 0x5201:  // TOUCH WAH+DIST
            Model(page: 18, control: 2, defaults: [36, 0, 30, 0, 0, 28, 66, 46, 64, 127, 30, 0, 0, 0, 0, 0], blocks: 4, layout: 28)
        case 0x5202:  // TOUCH WAH+ODRV
            Model(page: 19, control: 2, defaults: [45, 18, 28, 0, 0, 28, 66, 46, 64, 127, 29, 68, 72, 45, 55, 64], blocks: 4, layout: 29)
        case 0x5208:  // TOUCH WAH 2
            Model(page: 19, control: 2, defaults: [68, 18, 60, 0, 0, 28, 66, 46, 64, 127, 0, 72, 74, 53, 57, 64], blocks: 12, layout: 29)
        case 0x5000:  // PITCH CHANGE 1
            Model(page: 19, control: 10, defaults: [64, 0, 74, 54, 64, 0, 0, 0, 0, 64, 1, 127, 127, 127, 0, 0], blocks: 4, layout: 30)
        case 0x5001:  // PITCH CHANGE 2
            Model(page: 19, control: 10, defaults: [65, 50, 67, 61, 87, 0, 0, 0, 0, 32, 1, 127, 127, 127, 0, 0], blocks: 4, layout: 31)
        case 0x5100:  // AURAL EXCITER
            Model(page: 20, control: 1, defaults: [44, 30, 48, 0, 0, 0, 0, 0, 0, 127, 0, 0, 0, 0, 0, 0], blocks: 12, layout: 32)
        case 0x5300:  // COMPRESSOR
            Model(page: 20, control: nil, defaults: [6, 2, 100, 4, 96, 0, 0, 0, 0, 127, 0, 0, 0, 0, 0, 0], blocks: 12, layout: 33)
        case 0x5400:  // NOISE GATE
            Model(page: 21, control: nil, defaults: [0, 11, 82, 50, 0, 0, 0, 0, 0, 127, 3, 0, 0, 0, 0, 0], blocks: 12, layout: 34)
        case 0x5500:  // VOICE CANCEL
            Model(page: 21, control: nil, defaults: [0, 0, 0, 0, 0, 0, 0, 0, 0, 64, 8, 25, 0, 0, 0, 0], blocks: 4, layout: 35)
        case 0x5D00:  // TALKING MODULATOR
            Model(page: 21, control: nil, defaults: [0, 15, 31, 63, 0, 0, 0, 0, 0, 127, 0, 0, 0, 0, 0, 0], blocks: 4, layout: 36)
        case 0x5E00:  // LO-FI
            Model(page: 22, control: 10, defaults: [2, 60, 6, 54, 5, 10, 1, 1, 0, 127, 0, 0, 0, 0, 1, 0], blocks: 4, layout: 37)
        case 0x5F00:  // DIST+DELAY
            Model(page: 22, control: 10, defaults: [2500, 3000, 3750, 74, 70, 40, 48, 72, 74, 127, 0, 0, 0, 0, 0, 0], blocks: 4, layout: 38)
        case 0x5F01:  // OVERDRIVE+DELAY
            Model(page: 22, control: 10, defaults: [1900, 1400, 2500, 78, 60, 29, 55, 68, 72, 127, 0, 0, 0, 0, 0, 0], blocks: 4, layout: 38)
        case 0x6000:  // COMP+DIST+DELAY
            Model(page: 22, control: 10, defaults: [3000, 72, 66, 40, 48, 72, 74, 0, 0, 127, 6, 2, 100, 4, 0, 0], blocks: 4, layout: 39)
        case 0x6001:  // COMP+OVERDRIVE+DELAY
            Model(page: 22, control: 10, defaults: [3000, 72, 66, 29, 55, 68, 72, 0, 0, 127, 6, 2, 100, 4, 0, 0], blocks: 4, layout: 39)
        case 0x6100:  // WAH+DIST+DELAY
            Model(page: 22, control: 10, defaults: [1600, 84, 64, 30, 48, 69, 72, 0, 0, 127, 40, 0, 30, 64, 0, 0], blocks: 4, layout: 40)
        case 0x6101:  // WAH+OVERDRIVE+DELAY
            Model(page: 22, control: 10, defaults: [1600, 84, 64, 24, 55, 65, 70, 0, 0, 127, 40, 0, 30, 64, 0, 0], blocks: 4, layout: 40)
        case 0x4000:  // THRU
            Model(page: 6, control: nil, defaults: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0], blocks: 12, layout: 0)
        default: nil
        }
    }

    public struct Parameter: Sendable {
        public let name: StaticString
        public let display: StaticString
        public let range: ClosedRange<Int>
        public let table: Int
        public let dryWet: Bool
    }

    public static func parameter(_ id: UInt16, index: Int, block: Int) -> Parameter? {
        guard let m = model(id), m.blocks & block != 0, (0..<16).contains(index) else { return nil }
        switch m.layout * 16 + index {
        case 16: return Parameter(name: "Reverb Time", display: "0.3 – 30.0s", range: 0...69, table: 4, dryWet: false)
        case 17: return Parameter(name: "Diffusion", display: "0 – 10", range: 0...10, table: 0, dryWet: false)
        case 18: return Parameter(name: "Initial Delay", display: "0 – 63", range: 0...63, table: 5, dryWet: false)
        case 19: return Parameter(name: "HPF Cutoff", display: "Thru – 8.0kHz", range: 0...52, table: 3, dryWet: false)
        case 20: return Parameter(name: "LPF Cutoff", display: "1.0k – Thru", range: 34...60, table: 3, dryWet: false)
        case 25: return Parameter(name: "Dry/Wet", display: "D63>W – D=W – D<W63", range: 1...127, table: 0, dryWet: true)
        case 26: return Parameter(name: "Rev Delay", display: "0 – 63", range: 0...63, table: 5, dryWet: false)
        case 27: return Parameter(name: "Density", display: "0 – 4 (reverb, variation block) 0 – 2 (insertion1,2 block)", range: block == 8 ? 0...2 : 0...4, table: 0, dryWet: false)
        case 28: return Parameter(name: "Er/Rev Balance", display: "E63>R – E=R – E<R63", range: 1...127, table: 0, dryWet: false)
        case 29: return Parameter(name: "High Damp", display: "0.1 – 1.0", range: 1...10, table: 0, dryWet: false)
        case 30: return Parameter(name: "Feedback Level", display: "-63 – +63", range: 1...127, table: 0, dryWet: false)
        case 32: return Parameter(name: "Reverb Time", display: "0.3 – 30.0s", range: 0...69, table: 4, dryWet: false)
        case 33: return Parameter(name: "Diffusion", display: "0 – 10", range: 0...10, table: 0, dryWet: false)
        case 34: return Parameter(name: "Initial Delay", display: "0 – 63", range: 0...63, table: 5, dryWet: false)
        case 35: return Parameter(name: "HPF Cutoff", display: "Thru – 8.0kHz", range: 0...52, table: 3, dryWet: false)
        case 36: return Parameter(name: "LPF Cutoff", display: "1.0k – Thru", range: 34...60, table: 3, dryWet: false)
        case 37: return Parameter(name: "Width", display: "0.5 – 10.2m", range: 0...37, table: 11, dryWet: false)
        case 38: return Parameter(name: "Height", display: "0.5 – 20.2m", range: 0...73, table: 11, dryWet: false)
        case 39: return Parameter(name: "Depth", display: "0.5 – 30.2m", range: 0...104, table: 11, dryWet: false)
        case 40: return Parameter(name: "Wall Vary", display: "0 – 30", range: 0...30, table: 0, dryWet: false)
        case 41: return Parameter(name: "Dry/Wet", display: "D63>W – D=W  – D<W63", range: 1...127, table: 0, dryWet: true)
        case 42: return Parameter(name: "Rev Delay", display: "0 – 63", range: 0...63, table: 5, dryWet: false)
        case 43: return Parameter(name: "Density", display: "0 – 4", range: 0...4, table: 0, dryWet: false)
        case 44: return Parameter(name: "Er/Rev Balance", display: "E63>R – E=R – E<R63", range: 1...127, table: 0, dryWet: false)
        case 45: return Parameter(name: "High Damp", display: "0.1 – 1.0", range: 1...10, table: 0, dryWet: false)
        case 46: return Parameter(name: "Feedback Level", display: "-63 – +63", range: 1...127, table: 0, dryWet: false)
        case 48: return Parameter(name: "Lch Delay", display: "0.1 – 1486.0ms (variation block) 0.1 – 742.9ms (insertion1,2 block)", range: block == 8 ? 1...7429 : 1...14860, table: 0, dryWet: false)
        case 49: return Parameter(name: "Rch Delay", display: "0.1 – 1486.0ms (variation block) 0.1 – 742.9ms (insertion1,2 block)", range: block == 8 ? 1...7429 : 1...14860, table: 0, dryWet: false)
        case 50: return Parameter(name: "Cch Delay", display: "0.1 – 1486.0ms (variation block) 0.1 – 742.9ms (insertion1,2 block)", range: block == 8 ? 1...7429 : 1...14860, table: 0, dryWet: false)
        case 51: return Parameter(name: "Feedback Delay", display: "0.1 – 1486.0ms (variation block) 0.1 – 742.9ms (insertion1,2 block)", range: block == 8 ? 1...7429 : 1...14860, table: 0, dryWet: false)
        case 52: return Parameter(name: "Feedback Level", display: "-63 – +63", range: 1...127, table: 0, dryWet: false)
        case 53: return Parameter(name: "Cch Level", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 54: return Parameter(name: "High Damp", display: "0.1 – 1.0", range: 1...10, table: 0, dryWet: false)
        case 57: return Parameter(name: "Dry/Wet", display: "D63>W – D=W – D<W63", range: 1...127, table: 0, dryWet: true)
        case 60: return Parameter(name: "EQ Low Frequency", display: "32Hz – 2.0kHz", range: 4...40, table: 3, dryWet: false)
        case 61: return Parameter(name: "EQ Low Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 62: return Parameter(name: "EQ High Frequency", display: "500Hz – 16.0kHz", range: 28...58, table: 3, dryWet: false)
        case 63: return Parameter(name: "EQ High Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 64: return Parameter(name: "Lch Delay", display: "0.1 – 1486.0ms (variation block) 0.1 – 742.9ms (insertion1,2 block)", range: block == 8 ? 1...7429 : 1...14860, table: 0, dryWet: false)
        case 65: return Parameter(name: "Rch Delay", display: "0.1 – 1486.0ms (variation block) 0.1 – 742.9ms (insertion1,2 block)", range: block == 8 ? 1...7429 : 1...14860, table: 0, dryWet: false)
        case 66: return Parameter(name: "Feedback Delay 1", display: "0.1 – 1486.0ms (variation block) 0.1 – 742.9ms (insertion1,2 block)", range: block == 8 ? 1...7429 : 1...14860, table: 0, dryWet: false)
        case 67: return Parameter(name: "Feedback Delay 2", display: "0.1 – 1486.0ms (variation block) 0.1 – 742.9ms (insertion1,2 block)", range: block == 8 ? 1...7429 : 1...14860, table: 0, dryWet: false)
        case 68: return Parameter(name: "Feedback Level", display: "-63 – +63", range: 1...127, table: 0, dryWet: false)
        case 69: return Parameter(name: "High Damp", display: "0.1 – 1.0", range: 1...10, table: 0, dryWet: false)
        case 73: return Parameter(name: "Dry/Wet", display: "D63>W – D=W – D<W63", range: 1...127, table: 0, dryWet: true)
        case 76: return Parameter(name: "EQ Low Frequency", display: "32Hz – 2.0kHz", range: 4...40, table: 3, dryWet: false)
        case 77: return Parameter(name: "EQ Low Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 78: return Parameter(name: "EQ High Frequency", display: "500Hz – 16.0kHz", range: 28...58, table: 3, dryWet: false)
        case 79: return Parameter(name: "EQ High Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 80: return Parameter(name: "Lch Delay1", display: "0.1 – 743.0ms (variation block) 0.1 – 371.4ms (insertion1,2 block)", range: block == 8 ? 1...3714 : 1...7430, table: 0, dryWet: false)
        case 81: return Parameter(name: "Lch Feedback Level", display: "-63 – +63", range: 1...127, table: 0, dryWet: false)
        case 82: return Parameter(name: "Rch Delay1", display: "0.1 – 743.0ms (variation block) 0.1 – 371.4ms (insertion1,2 block)", range: block == 8 ? 1...3714 : 1...7430, table: 0, dryWet: false)
        case 83: return Parameter(name: "Rch Feedback Level", display: "-63 – +63", range: 1...127, table: 0, dryWet: false)
        case 84: return Parameter(name: "High Damp", display: "0.1 – 1.0", range: 1...10, table: 0, dryWet: false)
        case 85: return Parameter(name: "Lch Delay2", display: "0.1 – 743.0ms (variation block) 0.1 – 371.4ms (insertion1,2 block)", range: block == 8 ? 1...3714 : 1...7430, table: 0, dryWet: false)
        case 86: return Parameter(name: "Rch Delay2", display: "0.1 – 743.0ms (variation block) 0.1 – 371.4ms (insertion1,2 block)", range: block == 8 ? 1...3714 : 1...7430, table: 0, dryWet: false)
        case 87: return Parameter(name: "Delay2 Level", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 89: return Parameter(name: "Dry/Wet", display: "D63>W – D=W – D<W63", range: 1...127, table: 0, dryWet: true)
        case 92: return Parameter(name: "EQ Low Frequency", display: "32Hz – 2.0kHz", range: 4...40, table: 3, dryWet: false)
        case 93: return Parameter(name: "EQ Low Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 94: return Parameter(name: "EQ High Frequency", display: "500Hz – 16.0kHz", range: 28...58, table: 3, dryWet: false)
        case 95: return Parameter(name: "EQ High Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 96: return Parameter(name: "L->R Delay", display: "0.1 – 743.0ms (variation block) 0.1 – 371.4ms (insertion1,2 block)", range: block == 8 ? 1...3714 : 1...7430, table: 0, dryWet: false)
        case 97: return Parameter(name: "R->L Delay", display: "0.1 – 743.0ms (variation block) 0.1 – 371.4ms (insertion1,2 block)", range: block == 8 ? 1...3714 : 1...7430, table: 0, dryWet: false)
        case 98: return Parameter(name: "Feedback Level", display: "-63 – +63", range: 1...127, table: 0, dryWet: false)
        case 99: return Parameter(name: "Input Select", display: "L,R,L&R", range: 0...2, table: 0, dryWet: false)
        case 100: return Parameter(name: "High Damp", display: "0.1 – 1.0", range: 1...10, table: 0, dryWet: false)
        case 105: return Parameter(name: "Dry/Wet", display: "D63>W – D=W – D<W63", range: 1...127, table: 0, dryWet: true)
        case 108: return Parameter(name: "EQ Low Frequency", display: "32Hz – 2.0kHz", range: 4...40, table: 3, dryWet: false)
        case 109: return Parameter(name: "EQ Low Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 110: return Parameter(name: "EQ High Frequency", display: "500Hz – 16.0kHz", range: 28...58, table: 3, dryWet: false)
        case 111: return Parameter(name: "EQ High Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 112: return Parameter(name: "Type", display: "S-H, L-H, Rdm, Rvs, Plt, Spr", range: 0...5, table: 0, dryWet: false)
        case 113: return Parameter(name: "Room Size", display: "0.1 – 7.0", range: 0...44, table: 6, dryWet: false)
        case 114: return Parameter(name: "Diffusion", display: "0 – 10", range: 0...10, table: 0, dryWet: false)
        case 115: return Parameter(name: "Initial Delay", display: "0 – 63", range: 0...63, table: 5, dryWet: false)
        case 116: return Parameter(name: "Feedback Level", display: "-63 – +63", range: 1...127, table: 0, dryWet: false)
        case 117: return Parameter(name: "HPF Cutoff", display: "Thru – 8.0kHz", range: 0...52, table: 3, dryWet: false)
        case 118: return Parameter(name: "LPF Cutoff", display: "1.0k – Thru", range: 34...60, table: 3, dryWet: false)
        case 121: return Parameter(name: "Dry/Wet", display: "D63>W – D=W – D<W63", range: 1...127, table: 0, dryWet: true)
        case 122: return Parameter(name: "Liveness", display: "0 – 10", range: 0...10, table: 0, dryWet: false)
        case 123: return Parameter(name: "Density", display: "0 – 3", range: 0...3, table: 0, dryWet: false)
        case 124: return Parameter(name: "High Damp", display: "0.1 – 1.0", range: 1...10, table: 0, dryWet: false)
        case 128: return Parameter(name: "Type", display: "TypeA,TypeB", range: 0...1, table: 0, dryWet: false)
        case 129: return Parameter(name: "Room Size", display: "0.1 – 20.0", range: 0...44, table: 6, dryWet: false)
        case 130: return Parameter(name: "Diffusion", display: "0 – 10", range: 0...10, table: 0, dryWet: false)
        case 131: return Parameter(name: "Initial Delay", display: "0 – 127", range: 0...127, table: 5, dryWet: false)
        case 132: return Parameter(name: "Feedback Level", display: "-63 – +63", range: 1...127, table: 0, dryWet: false)
        case 133: return Parameter(name: "HPF Cutoff", display: "Thru – 8.0kHz", range: 0...52, table: 3, dryWet: false)
        case 134: return Parameter(name: "LPF Cutoff", display: "1.0k – Thru", range: 34...60, table: 3, dryWet: false)
        case 137: return Parameter(name: "Dry/Wet", display: "D63>W – D=W – D<W63", range: 1...127, table: 0, dryWet: true)
        case 138: return Parameter(name: "Liveness", display: "0 – 10", range: 0...10, table: 0, dryWet: false)
        case 139: return Parameter(name: "Density", display: "0 – 3", range: 0...3, table: 0, dryWet: false)
        case 140: return Parameter(name: "High Damp", display: "0.1 – 1.0", range: 1...10, table: 0, dryWet: false)
        case 144: return Parameter(name: "Delay Time", display: "0 – 127", range: 0...127, table: 7, dryWet: false)
        case 145: return Parameter(name: "Feedback Level", display: "-63 – +63", range: 1...127, table: 0, dryWet: false)
        case 146: return Parameter(name: "HPF Cutoff", display: "Thru – 8.0kHz", range: 0...52, table: 3, dryWet: false)
        case 147: return Parameter(name: "LPF Cutoff", display: "1.0k – Thru", range: 34...60, table: 3, dryWet: false)
        case 153: return Parameter(name: "Dry/Wet", display: "D63>W – D=W – D<W63", range: 1...127, table: 0, dryWet: true)
        case 160: return Parameter(name: "LFO Frequency", display: "0.00Hz – 39.7Hz", range: 0...127, table: 1, dryWet: false)
        case 161: return Parameter(name: "LFO Depth", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 162: return Parameter(name: "Feedback Level", display: "-63 – +63", range: 1...127, table: 0, dryWet: false)
        case 163: return Parameter(name: "Delay Offset", display: "0 – 127", range: 0...127, table: 2, dryWet: false)
        case 165: return Parameter(name: "EQ Low Frequency", display: "32Hz – 2.0kHz", range: 4...40, table: 3, dryWet: false)
        case 166: return Parameter(name: "EQ Low Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 167: return Parameter(name: "EQ High Frequency", display: "500Hz – 16.0kHz", range: 28...58, table: 3, dryWet: false)
        case 168: return Parameter(name: "EQ High Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 169: return Parameter(name: "Dry/Wet", display: "D63>W – D=W – D<W63", range: 1...127, table: 0, dryWet: true)
        case 170: return Parameter(name: "EQ Mid Frequency", display: "100Hz – 10.0kHz (variation block)", range: 14...54, table: 3, dryWet: false)
        case 171: return Parameter(name: "EQ Mid Gain", display: "-12 – +12dB (variation block)", range: 52...76, table: 0, dryWet: false)
        case 172: return Parameter(name: "EQ Mid Width", display: "1.0 – 12.0 (variation block)", range: 10...120, table: 0, dryWet: false)
        case 174: return Parameter(name: "Input Mode", display: "mono/stereo", range: 0...1, table: 0, dryWet: false)
        case 176: return Parameter(name: "LFO Frequency", display: "0.00Hz – 39.7Hz", range: 0...127, table: 1, dryWet: false)
        case 177: return Parameter(name: "LFO Depth", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 178: return Parameter(name: "Feedback Level", display: "-63 – +63", range: 1...127, table: 0, dryWet: false)
        case 179: return Parameter(name: "Delay Offset", display: "0 – 63", range: 0...63, table: 2, dryWet: false)
        case 181: return Parameter(name: "EQ Low Frequency", display: "32Hz – 2.0kHz", range: 4...40, table: 3, dryWet: false)
        case 182: return Parameter(name: "EQ Low Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 183: return Parameter(name: "EQ High Frequency", display: "500Hz – 16.0kHz", range: 28...58, table: 3, dryWet: false)
        case 184: return Parameter(name: "EQ High Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 185: return Parameter(name: "Dry/Wet", display: "D63>W – D=W – D<W63", range: 1...127, table: 0, dryWet: true)
        case 186: return Parameter(name: "EQ Mid Frequency", display: "100Hz – 10.0kHz (variation block)", range: 14...54, table: 3, dryWet: false)
        case 187: return Parameter(name: "EQ Mid Gain", display: "-12 – +12dB (variation block)", range: 52...76, table: 0, dryWet: false)
        case 188: return Parameter(name: "EQ Mid Width", display: "1.0 – 12.0 (variation block)", range: 10...120, table: 0, dryWet: false)
        case 189: return Parameter(name: "LFO Phase Difference", display: "-180 – +180deg", range: 4...124, table: 0, dryWet: false)
        case 192: return Parameter(name: "LFO Frequency", display: "0.00Hz – 39.7Hz", range: 0...127, table: 1, dryWet: false)
        case 193: return Parameter(name: "LFO Depth", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 194: return Parameter(name: "Delay Offset", display: "0 – 127", range: 0...127, table: 2, dryWet: false)
        case 197: return Parameter(name: "EQ Low Frequency", display: "32Hz – 2.0kHz", range: 4...40, table: 3, dryWet: false)
        case 198: return Parameter(name: "EQ Low Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 199: return Parameter(name: "EQ High Frequency", display: "500Hz – 16.0kHz", range: 28...58, table: 3, dryWet: false)
        case 200: return Parameter(name: "EQ High Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 201: return Parameter(name: "Dry/Wet", display: "D63>W – D=W – D<W63", range: 1...127, table: 0, dryWet: true)
        case 202: return Parameter(name: "EQ Mid Frequency", display: "100Hz – 10.0kHz (variation block)", range: 14...54, table: 3, dryWet: false)
        case 203: return Parameter(name: "EQ Mid Gain", display: "-12 – +12dB (variation block)", range: 52...76, table: 0, dryWet: false)
        case 204: return Parameter(name: "EQ Mid Width", display: "1.0 – 12.0 (variation block)", range: 10...120, table: 0, dryWet: false)
        case 208: return Parameter(name: "Detune", display: "-50 – +50cent", range: 14...114, table: 0, dryWet: false)
        case 209: return Parameter(name: "Lch Init Delay", display: "0 – 127", range: 0...127, table: 2, dryWet: false)
        case 210: return Parameter(name: "Rch Init Delay", display: "0 – 127", range: 0...127, table: 2, dryWet: false)
        case 217: return Parameter(name: "Dry/Wet", display: "D63>W – D=W – D<W63", range: 1...127, table: 0, dryWet: true)
        case 218: return Parameter(name: "EQ Low Frequency", display: "32Hz – 2.0kHz (variation, insertion1,2 block)", range: 4...40, table: 3, dryWet: false)
        case 219: return Parameter(name: "EQ Low Gain", display: "-12 – +12dB (variation, insertion1,2 block)", range: 52...76, table: 0, dryWet: false)
        case 220: return Parameter(name: "EQ High Frequency", display: "500Hz – 16.0kHz (variation, insertion1,2 block)", range: 28...58, table: 3, dryWet: false)
        case 221: return Parameter(name: "EQ High Gain", display: "-12 – +12dB (variation, insertion1,2 block)", range: 52...76, table: 0, dryWet: false)
        case 224: return Parameter(name: "Delay Time", display: "0 – 127", range: 0...127, table: 2, dryWet: false)
        case 225: return Parameter(name: "Output Phase", display: "normal/invers", range: 0...1, table: 0, dryWet: false)
        case 229: return Parameter(name: "EQ Low Frequency", display: "32Hz – 2.0kHz", range: 4...40, table: 3, dryWet: false)
        case 230: return Parameter(name: "EQ Low Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 231: return Parameter(name: "EQ High Frequency", display: "500Hz – 16.0kHz", range: 28...58, table: 3, dryWet: false)
        case 232: return Parameter(name: "EQ High Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 233: return Parameter(name: "Dry/Wet", display: "D63>W – D=W – D<W63", range: 1...127, table: 0, dryWet: true)
        case 240: return Parameter(name: "LFO Frequency", display: "0.00Hz – 39.7Hz", range: 0...127, table: 1, dryWet: false)
        case 241: return Parameter(name: "LFO Depth", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 245: return Parameter(name: "EQ Low Frequency", display: "32Hz – 2.0kHz", range: 4...40, table: 3, dryWet: false)
        case 246: return Parameter(name: "EQ Low Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 247: return Parameter(name: "EQ High Frequency", display: "500Hz – 16.0kHz", range: 28...58, table: 3, dryWet: false)
        case 248: return Parameter(name: "EQ High Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 249: return Parameter(name: "Dry/Wet", display: "D63>W – D=W – D<W63", range: 1...127, table: 0, dryWet: true)
        case 250: return Parameter(name: "EQ Mid Frequency", display: "100Hz – 10.0kHz (variation block)", range: 14...54, table: 3, dryWet: false)
        case 251: return Parameter(name: "EQ Mid Gain", display: "-12 – +12dB (variation block)", range: 52...76, table: 0, dryWet: false)
        case 252: return Parameter(name: "EQ Mid Width", display: "1.0 – 12.0 (variation block)", range: 10...120, table: 0, dryWet: false)
        case 256: return Parameter(name: "Rotor Speed", display: "0.0Hz – 39.7Hz", range: 0...127, table: 1, dryWet: false)
        case 257: return Parameter(name: "Drive Low", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 258: return Parameter(name: "Drive High", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 259: return Parameter(name: "Low/High", display: "L63>H – L=H – L<H63", range: 1...127, table: 0, dryWet: false)
        case 261: return Parameter(name: "EQ Low Frequency", display: "32Hz – 2.0kHz", range: 4...40, table: 3, dryWet: false)
        case 262: return Parameter(name: "EQ Low Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 263: return Parameter(name: "EQ High Frequency", display: "500Hz – 16.0kHz", range: 28...58, table: 3, dryWet: false)
        case 264: return Parameter(name: "EQ High Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 266: return Parameter(name: "Crossover Frequency", display: "100Hz – 10.0kHz", range: 14...54, table: 3, dryWet: false)
        case 267: return Parameter(name: "Mic L-R Angle", display: "0deg – 180deg", range: 0...60, table: 0, dryWet: false)
        case 272: return Parameter(name: "LFO Frequency", display: "0.00Hz – 39.7Hz", range: 0...127, table: 1, dryWet: false)
        case 273: return Parameter(name: "AM Depth", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 274: return Parameter(name: "PM Depth", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 277: return Parameter(name: "EQ Low Frequency", display: "32Hz – 2.0kHz", range: 4...40, table: 3, dryWet: false)
        case 278: return Parameter(name: "EQ Low Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 279: return Parameter(name: "EQ High Frequency", display: "500Hz – 16.0kHz", range: 28...58, table: 3, dryWet: false)
        case 280: return Parameter(name: "EQ High Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 282: return Parameter(name: "EQ Mid Frequency", display: "100Hz – 10.0kHz (variation block)", range: 14...54, table: 3, dryWet: false)
        case 283: return Parameter(name: "EQ Mid Gain", display: "-12 – +12dB (variation block)", range: 52...76, table: 0, dryWet: false)
        case 284: return Parameter(name: "EQ Mid Width", display: "1.0 – 12.0 (variation block)", range: 10...120, table: 0, dryWet: false)
        case 285: return Parameter(name: "LFO Phase Difference", display: "-180 – +180deg", range: 4...124, table: 0, dryWet: false)
        case 286: return Parameter(name: "Input Mode", display: "mono/stereo", range: 0...1, table: 0, dryWet: false)
        case 288: return Parameter(name: "LFO Frequency", display: "0.00Hz – 39.7Hz", range: 0...127, table: 1, dryWet: false)
        case 289: return Parameter(name: "L/R Depth", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 290: return Parameter(name: "F/R Depth", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 291: return Parameter(name: "PAN Direction", display: "L<->R,L->R,L<-R,Lturn,Rturn,L/R", range: 0...5, table: 0, dryWet: false)
        case 293: return Parameter(name: "EQ Low Frequency", display: "32Hz – 2.0kHz", range: 4...40, table: 3, dryWet: false)
        case 294: return Parameter(name: "EQ Low Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 295: return Parameter(name: "EQ High Frequency", display: "500Hz – 16.0kHz", range: 28...58, table: 3, dryWet: false)
        case 296: return Parameter(name: "EQ High Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 298: return Parameter(name: "EQ Mid Frequency", display: "100Hz – 10.0kHz (variation block)", range: 14...54, table: 3, dryWet: false)
        case 299: return Parameter(name: "EQ Mid Gain", display: "-12 – +12dB (variation block)", range: 52...76, table: 0, dryWet: false)
        case 300: return Parameter(name: "EQ Mid Width", display: "1.0 – 12.0 (variation block)", range: 10...120, table: 0, dryWet: false)
        case 304: return Parameter(name: "LFO Frequency", display: "0.00Hz – 39.7Hz", range: 0...127, table: 1, dryWet: false)
        case 305: return Parameter(name: "LFO Depth", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 306: return Parameter(name: "Phase Shift Offset", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 307: return Parameter(name: "Feedback Level", display: "-63 – +63", range: 1...127, table: 0, dryWet: false)
        case 309: return Parameter(name: "EQ Low Frequency", display: "32Hz – 2.0kHz", range: 4...40, table: 3, dryWet: false)
        case 310: return Parameter(name: "EQ Low Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 311: return Parameter(name: "EQ High Frequency", display: "500Hz – 16.0kHz", range: 28...58, table: 3, dryWet: false)
        case 312: return Parameter(name: "EQ High Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 313: return Parameter(name: "Dry/Wet", display: "D63>W – D=W – D<W63", range: 1...127, table: 0, dryWet: true)
        case 314: return Parameter(name: "Stage", display: "4,5,6 (chorus, insertion1,2 block) 4 – 12 (variation block)", range: block == 4 ? 4...12 : 4...6, table: 0, dryWet: false)
        case 315: return Parameter(name: "Diffusion", display: "mono/stereo", range: 0...1, table: 0, dryWet: false)
        case 320: return Parameter(name: "LFO Frequency", display: "0.00Hz – 39.7Hz", range: 0...127, table: 1, dryWet: false)
        case 321: return Parameter(name: "LFO Depth", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 322: return Parameter(name: "Phase Shift Offset", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 323: return Parameter(name: "Feedback Level", display: "-63 – +63", range: 1...127, table: 0, dryWet: false)
        case 325: return Parameter(name: "EQ Low Frequency", display: "32Hz – 2.0kHz", range: 4...40, table: 3, dryWet: false)
        case 326: return Parameter(name: "EQ Low Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 327: return Parameter(name: "EQ High Frequency", display: "500Hz – 16.0kHz", range: 28...58, table: 3, dryWet: false)
        case 328: return Parameter(name: "EQ High Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 329: return Parameter(name: "Dry/Wet", display: "D63>W – D=W – D<W63", range: 1...127, table: 0, dryWet: true)
        case 330: return Parameter(name: "Stage", display: "3,4,5,6", range: 3...6, table: 0, dryWet: false)
        case 332: return Parameter(name: "LFO Phase Difference", display: "-180deg – +180deg", range: 4...124, table: 0, dryWet: false)
        case 336: return Parameter(name: "Drive", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 337: return Parameter(name: "EQ Low Frequency", display: "32Hz – 2.0kHz", range: 4...40, table: 3, dryWet: false)
        case 338: return Parameter(name: "EQ Low Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 339: return Parameter(name: "LPF Cutoff", display: "1.0k – Thru", range: 34...60, table: 3, dryWet: false)
        case 340: return Parameter(name: "Output Level", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 342: return Parameter(name: "EQ Mid Frequency", display: "100Hz – 10.0kHz", range: 14...54, table: 3, dryWet: false)
        case 343: return Parameter(name: "EQ Mid Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 344: return Parameter(name: "EQ Mid Width", display: "1.0 – 12.0", range: 10...120, table: 0, dryWet: false)
        case 345: return Parameter(name: "Dry/Wet", display: "D63>W – D=W – D<W63", range: 1...127, table: 0, dryWet: true)
        case 346: return Parameter(name: "Edge(Clip Curve)", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 352: return Parameter(name: "Drive", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 353: return Parameter(name: "EQ Low Frequency", display: "32Hz – 2.0kHz", range: 4...40, table: 3, dryWet: false)
        case 354: return Parameter(name: "EQ Low Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 355: return Parameter(name: "LPF Cutoff", display: "1.0k – Thru", range: 34...60, table: 3, dryWet: false)
        case 356: return Parameter(name: "Output Level", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 358: return Parameter(name: "EQ Mid Frequency", display: "100Hz – 10.0kHz", range: 14...54, table: 3, dryWet: false)
        case 359: return Parameter(name: "EQ Mid Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 360: return Parameter(name: "EQ Mid Width", display: "1.0 – 12.0", range: 10...120, table: 0, dryWet: false)
        case 361: return Parameter(name: "Dry/Wet", display: "D63>W – D=W – D<W63", range: 1...127, table: 0, dryWet: true)
        case 362: return Parameter(name: "Edge(Clip Curve)", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 363: return Parameter(name: "Attack", display: "1ms – 40ms", range: 0...19, table: 8, dryWet: false)
        case 364: return Parameter(name: "Release", display: "10ms – 680ms", range: 0...15, table: 9, dryWet: false)
        case 365: return Parameter(name: "Threshold", display: "-48dB – -6dB", range: 79...121, table: 0, dryWet: false)
        case 366: return Parameter(name: "Ratio", display: "1.0 – 20.0", range: 0...7, table: 10, dryWet: false)
        case 368: return Parameter(name: "Drive", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 369: return Parameter(name: "AMP Type", display: "Off,Stack,Combo,Tube", range: 0...3, table: 0, dryWet: false)
        case 370: return Parameter(name: "LPF Cutoff", display: "1.0k – Thru", range: 34...60, table: 3, dryWet: false)
        case 371: return Parameter(name: "Output Level", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 377: return Parameter(name: "Dry/Wet", display: "D63>W – D=W  – D<W63", range: 1...127, table: 0, dryWet: true)
        case 378: return Parameter(name: "Edge(Clip Curve)", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 384: return Parameter(name: "EQ Low Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 385: return Parameter(name: "EQ Mid Frequency", display: "100Hz – 10.0kHz", range: 14...54, table: 3, dryWet: false)
        case 386: return Parameter(name: "EQ Mid Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 387: return Parameter(name: "EQ Mid Width", display: "1.0 – 12.0", range: 10...120, table: 0, dryWet: false)
        case 388: return Parameter(name: "EQ High Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 389: return Parameter(name: "EQ Low Frequency", display: "50Hz – 2.0kHz", range: 8...40, table: 3, dryWet: false)
        case 390: return Parameter(name: "EQ High Frequency", display: "500Hz – 16.0kHz", range: 28...58, table: 3, dryWet: false)
        case 398: return Parameter(name: "Input Mode", display: "mono/stereo", range: 0...1, table: 0, dryWet: false)
        case 400: return Parameter(name: "EQ Low Frequency", display: "32Hz – 2.0kHz", range: 4...40, table: 3, dryWet: false)
        case 401: return Parameter(name: "EQ Low Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 402: return Parameter(name: "EQ High Frequency", display: "500Hz – 16.0kHz", range: 28...58, table: 3, dryWet: false)
        case 403: return Parameter(name: "EQ High Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 416: return Parameter(name: "LFO Frequency", display: "0.00Hz – 39.7Hz", range: 0...127, table: 1, dryWet: false)
        case 417: return Parameter(name: "LFO Depth", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 418: return Parameter(name: "Cutoff Frequency Offset", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 419: return Parameter(name: "Resonance", display: "1.0 – 12.0", range: 10...120, table: 0, dryWet: false)
        case 421: return Parameter(name: "EQ Low Frequency", display: "32Hz – 2.0kHz", range: 4...40, table: 3, dryWet: false)
        case 422: return Parameter(name: "EQ Low Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 423: return Parameter(name: "EQ High Frequency", display: "500Hz – 16.0kHz", range: 28...58, table: 3, dryWet: false)
        case 424: return Parameter(name: "EQ High Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 425: return Parameter(name: "Dry/Wet", display: "D63>W – D=W – D<W63", range: 1...127, table: 0, dryWet: true)
        case 426: return Parameter(name: "Drive (Variation block)", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 432: return Parameter(name: "LFO Frequency", display: "0.00Hz – 39.7Hz", range: 0...127, table: 1, dryWet: false)
        case 433: return Parameter(name: "LFO Depth", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 434: return Parameter(name: "Cutoff Frequency Offset", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 435: return Parameter(name: "Resonance", display: "1.0 – 12.0", range: 10...120, table: 0, dryWet: false)
        case 437: return Parameter(name: "EQ Low Frequency", display: "32Hz – 2.0kHz", range: 4...40, table: 3, dryWet: false)
        case 438: return Parameter(name: "EQ Low Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 439: return Parameter(name: "EQ High Frequency", display: "500Hz – 16.0kHz", range: 28...58, table: 3, dryWet: false)
        case 440: return Parameter(name: "EQ High Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 441: return Parameter(name: "Dry/Wet", display: "D63>W – D=W  – D<W63", range: 1...127, table: 0, dryWet: true)
        case 442: return Parameter(name: "Drive", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 443: return Parameter(name: "EQ Low Gain(distortion)", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 444: return Parameter(name: "EQ Mid Gain(distortion)", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 445: return Parameter(name: "LPF Cutoff", display: "1.0kHz – thru", range: 34...60, table: 3, dryWet: false)
        case 446: return Parameter(name: "Output Level", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 448: return Parameter(name: "Sensitive", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 449: return Parameter(name: "Cutoff Frequency Offset", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 450: return Parameter(name: "Resonance", display: "1.0 – 12.0", range: 10...120, table: 0, dryWet: false)
        case 453: return Parameter(name: "EQ Low Frequency", display: "32Hz – 2.0kHz", range: 4...40, table: 3, dryWet: false)
        case 454: return Parameter(name: "EQ Low Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 455: return Parameter(name: "EQ High Frequency", display: "500Hz – 16.0kHz", range: 28...58, table: 3, dryWet: false)
        case 456: return Parameter(name: "EQ High Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 457: return Parameter(name: "Dry/Wet", display: "D63>W – D=W – D<W63", range: 1...127, table: 0, dryWet: true)
        case 458: return Parameter(name: "Drive (Variation block)", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 464: return Parameter(name: "Sensitive", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 465: return Parameter(name: "Cutoff Frequency Offset", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 466: return Parameter(name: "Resonance", display: "1.0 – 12.0", range: 10...120, table: 0, dryWet: false)
        case 469: return Parameter(name: "EQ Low Frequency", display: "32Hz – 2.0kHz", range: 4...40, table: 3, dryWet: false)
        case 470: return Parameter(name: "EQ Low Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 471: return Parameter(name: "EQ High Frequency", display: "500Hz – 16.0kHz", range: 28...58, table: 3, dryWet: false)
        case 472: return Parameter(name: "EQ High Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 473: return Parameter(name: "Dry/Wet", display: "D63>W – D=W – D<W63", range: 1...127, table: 0, dryWet: true)
        case 474: return Parameter(name: "Drive", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 475: return Parameter(name: "EQ Low Gain(distortion)", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 476: return Parameter(name: "EQ Mid Gain(distortion)", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 477: return Parameter(name: "LPF Cutoff", display: "1.0kHz – thru", range: 34...60, table: 3, dryWet: false)
        case 478: return Parameter(name: "Output Level", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 479: return Parameter(name: "Release", display: "10 – 680ms", range: 52...67, table: 0, dryWet: false)
        case 480: return Parameter(name: "Pitch", display: "-24 – +24", range: 40...88, table: 0, dryWet: false)
        case 481: return Parameter(name: "Initial Delay", display: "0 – 127", range: 0...127, table: 7, dryWet: false)
        case 482: return Parameter(name: "Fine 1", display: "-50 – +50", range: 14...114, table: 0, dryWet: false)
        case 483: return Parameter(name: "Fine 2", display: "-50 – +50", range: 14...114, table: 0, dryWet: false)
        case 484: return Parameter(name: "Feedback Level", display: "-99 – +99%", range: 1...127, table: 0, dryWet: false)
        case 489: return Parameter(name: "Dry/Wet", display: "D63>W – D=W – D<W63", range: 1...127, table: 0, dryWet: true)
        case 490: return Parameter(name: "Pan 1", display: "L63 – R63", range: 1...127, table: 0, dryWet: false)
        case 491: return Parameter(name: "Output Level 1", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 492: return Parameter(name: "Pan 2", display: "L63 – R63", range: 1...127, table: 0, dryWet: false)
        case 493: return Parameter(name: "Output Level 2", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 496: return Parameter(name: "Pitch", display: "-24 – +24", range: 40...88, table: 0, dryWet: false)
        case 497: return Parameter(name: "Initial Delay", display: "0 – 127", range: 0...127, table: 7, dryWet: false)
        case 498: return Parameter(name: "Fine 1", display: "-50 – +50cent", range: 14...114, table: 0, dryWet: false)
        case 499: return Parameter(name: "Fine 2", display: "-50 – +50cent", range: 14...114, table: 0, dryWet: false)
        case 500: return Parameter(name: "Feedback Level", display: "-99 – +99%", range: 1...127, table: 0, dryWet: false)
        case 505: return Parameter(name: "Dry/Wet", display: "D63>W – D=W – D<W63", range: 1...127, table: 0, dryWet: true)
        case 506: return Parameter(name: "Pan 1", display: "L63 – R63", range: 1...127, table: 0, dryWet: false)
        case 507: return Parameter(name: "Output Level 1", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 508: return Parameter(name: "Pan 2", display: "L63 – R63", range: 1...127, table: 0, dryWet: false)
        case 509: return Parameter(name: "Output Level 2", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 512: return Parameter(name: "HPF Cutoff", display: "500Hz – 16.0kHz", range: 28...58, table: 3, dryWet: false)
        case 513: return Parameter(name: "Drive", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 514: return Parameter(name: "Mix Level", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 528: return Parameter(name: "Attack", display: "1 – 40ms", range: 0...19, table: 8, dryWet: false)
        case 529: return Parameter(name: "Release", display: "10 – 680ms", range: 0...15, table: 9, dryWet: false)
        case 530: return Parameter(name: "Threshold", display: "-48 – -6dB", range: 79...121, table: 0, dryWet: false)
        case 531: return Parameter(name: "Ratio", display: "1.0 – 20.0", range: 0...7, table: 10, dryWet: false)
        case 532: return Parameter(name: "Output Level", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 544: return Parameter(name: "Attack", display: "1 – 40ms", range: 0...19, table: 8, dryWet: false)
        case 545: return Parameter(name: "Release", display: "10 – 680ms", range: 0...15, table: 9, dryWet: false)
        case 546: return Parameter(name: "Threshold", display: "-72 – -30dB", range: 55...97, table: 0, dryWet: false)
        case 547: return Parameter(name: "Output Level", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 570: return Parameter(name: "Low Adjust", display: "0 – 26", range: 0...26, table: 0, dryWet: false)
        case 571: return Parameter(name: "High Adjust", display: "0 – 26", range: 0...26, table: 0, dryWet: false)
        case 576: return Parameter(name: "Vowel", display: "a,i,u,e,o", range: 0...4, table: 0, dryWet: false)
        case 577: return Parameter(name: "Move speed", display: "1 – 62", range: 1...62, table: 0, dryWet: false)
        case 578: return Parameter(name: "Drive", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 579: return Parameter(name: "Output level", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 592: return Parameter(name: "sampling freq control", display: "44.1kHz – 345Hz", range: 0...127, table: 0, dryWet: false)
        case 593: return Parameter(name: "word length", display: "1 – 127", range: 1...127, table: 0, dryWet: false)
        case 594: return Parameter(name: "output gain", display: "-6 – +12dB", range: 0...18, table: 0, dryWet: false)
        case 595: return Parameter(name: "LPF Cutoff", display: "63Hz – thru", range: 10...60, table: 0, dryWet: false)
        case 596: return Parameter(name: "filter type", display: "Thru,PowerBass,Radio,Telephone,Clean,Low", range: 0...5, table: 0, dryWet: false)
        case 597: return Parameter(name: "LPF resonance", display: "1.0 – 12.0", range: 10...120, table: 0, dryWet: false)
        case 598: return Parameter(name: "bit assign", display: "0 – 6", range: 0...6, table: 0, dryWet: false)
        case 599: return Parameter(name: "emphasis", display: "off/on", range: 0...1, table: 0, dryWet: false)
        case 601: return Parameter(name: "Dry/Wet", display: "D63>W – D=W – D<W63", range: 1...127, table: 0, dryWet: true)
        case 606: return Parameter(name: "Input Mode", display: "mono/stereo", range: 0...1, table: 0, dryWet: false)
        case 608: return Parameter(name: "Lch Delay Time", display: "0.1 – 1486.0ms", range: 1...14860, table: 0, dryWet: false)
        case 609: return Parameter(name: "Rch Delay Time", display: "0.1 – 1486.0ms", range: 1...14860, table: 0, dryWet: false)
        case 610: return Parameter(name: "Delay Feedback Time", display: "0.1 – 1486.0ms", range: 1...14860, table: 0, dryWet: false)
        case 611: return Parameter(name: "Delay Feedback Level", display: "-63 – +63", range: 1...127, table: 0, dryWet: false)
        case 612: return Parameter(name: "Delay Mix", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 613: return Parameter(name: "Dist Drive", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 614: return Parameter(name: "Dist Output Level", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 615: return Parameter(name: "Dist EQ Low Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 616: return Parameter(name: "Dist EQ Mid Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 617: return Parameter(name: "Dry/Wet", display: "D63>W – D=W – D<W63", range: 1...127, table: 0, dryWet: true)
        case 624: return Parameter(name: "Delay Time", display: "0.1 – 1486.0ms", range: 1...14860, table: 0, dryWet: false)
        case 625: return Parameter(name: "Delay Feedback Level", display: "-63 – +63", range: 1...127, table: 0, dryWet: false)
        case 626: return Parameter(name: "Delay Mix", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 627: return Parameter(name: "Dist Drive", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 628: return Parameter(name: "Dist Output Level", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 629: return Parameter(name: "Dist EQ Low Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 630: return Parameter(name: "Dist EQ Mid Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 633: return Parameter(name: "Dry/Wet", display: "D63>W – D=W – D<W63", range: 1...127, table: 0, dryWet: true)
        case 634: return Parameter(name: "Comp. Attack", display: "1ms – 40ms", range: 0...19, table: 8, dryWet: false)
        case 635: return Parameter(name: "Comp. Release", display: "10ms – 680ms", range: 0...15, table: 9, dryWet: false)
        case 636: return Parameter(name: "Comp. Threshold", display: "-48dB – -6dB", range: 79...121, table: 0, dryWet: false)
        case 637: return Parameter(name: "Comp. Ratio", display: "1.0 – 20.0", range: 0...7, table: 10, dryWet: false)
        case 640: return Parameter(name: "Delay Time", display: "0.1 – 1486.0ms", range: 1...14860, table: 0, dryWet: false)
        case 641: return Parameter(name: "Delay Feedback Level", display: "-63 – +63", range: 1...127, table: 0, dryWet: false)
        case 642: return Parameter(name: "Delay Mix", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 643: return Parameter(name: "Dist Drive", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 644: return Parameter(name: "Dist Output Level", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 645: return Parameter(name: "Dist EQ Low Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 646: return Parameter(name: "Dist EQ Mid Gain", display: "-12 – +12dB", range: 52...76, table: 0, dryWet: false)
        case 649: return Parameter(name: "Dry/Wet", display: "D63>W – D=W – D<W63", range: 1...127, table: 0, dryWet: true)
        case 650: return Parameter(name: "Wah Sensitive", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 651: return Parameter(name: "Wah Cutoff Freq Offset", display: "0 – 127", range: 0...127, table: 0, dryWet: false)
        case 652: return Parameter(name: "Wah Resonance", display: "1.0 – 12.0", range: 10...120, table: 0, dryWet: false)
        case 653: return Parameter(name: "Wah Release", display: "10 – 680ms", range: 52...67, table: 0, dryWet: false)
        default: return nil
        }
    }

    public static func eq(_ type: UInt8) -> SIMD32<UInt8> {
        switch type {
        case 0: [64, 12, 7, 0, 64, 28, 7, 0, 64, 34, 7, 0, 64, 46, 7, 0, 64, 52, 7, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        case 1: [58, 8, 7, 0, 66, 16, 3, 0, 68, 33, 3, 0, 60, 44, 5, 0, 58, 50, 7, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        case 2: [68, 16, 7, 0, 60, 24, 20, 0, 67, 34, 7, 0, 60, 40, 20, 0, 70, 48, 7, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        case 3: [71, 16, 7, 0, 68, 20, 7, 0, 60, 36, 5, 0, 68, 41, 10, 0, 66, 50, 7, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        case 4: [67, 12, 7, 0, 68, 24, 7, 0, 64, 34, 5, 0, 66, 50, 7, 0, 61, 52, 7, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        default: eq(0)
        }
    }

    private static let t1: InlineArray<128, Double> = [0.0, 0.04, 0.08, 0.13, 0.17, 0.21, 0.25, 0.29, 0.34, 0.38, 0.42, 0.46, 0.51, 0.55, 0.59, 0.63, 0.67, 0.72, 0.76, 0.8, 0.84, 0.88, 0.93, 0.97, 1.01, 1.05, 1.09, 1.14, 1.18, 1.22, 1.26, 1.3, 1.35, 1.39, 1.43, 1.47, 1.51, 1.56, 1.6, 1.64, 1.68, 1.72, 1.77, 1.81, 1.85, 1.89, 1.94, 1.98, 2.02, 2.06, 2.1, 2.15, 2.19, 2.23, 2.27, 2.31, 2.36, 2.4, 2.44, 2.48, 2.52, 2.57, 2.61, 2.65, 2.69, 2.78, 2.86, 2.94, 3.03, 3.11, 3.2, 3.28, 3.37, 3.45, 3.53, 3.62, 3.7, 3.87, 4.04, 4.21, 4.37, 4.54, 4.71, 4.88, 5.05, 5.22, 5.38, 5.55, 5.72, 6.06, 6.39, 6.73, 7.07, 7.4, 7.74, 8.08, 8.41, 8.75, 9.08, 9.42, 9.76, 10.1, 10.8, 11.4, 12.1, 12.8, 13.5, 14.1, 14.8, 15.5, 16.2, 16.8, 17.5, 18.2, 19.5, 20.9, 22.2, 23.6, 24.9, 26.2, 27.6, 28.9, 30.3, 31.6, 33.0, 34.3, 37.0, 39.7]
    private static let t2: InlineArray<128, Double> = [0.0, 0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7, 0.8, 0.9, 1.0, 1.1, 1.2, 1.3, 1.4, 1.5, 1.6, 1.7, 1.8, 1.9, 2.0, 2.1, 2.2, 2.3, 2.4, 2.5, 2.6, 2.7, 2.8, 2.9, 3.0, 3.1, 3.2, 3.3, 3.4, 3.5, 3.6, 3.7, 3.8, 3.9, 4.0, 4.1, 4.2, 4.3, 4.4, 4.5, 4.6, 4.7, 4.8, 4.9, 5.0, 5.1, 5.2, 5.3, 5.4, 5.5, 5.6, 5.7, 5.8, 5.9, 6.0, 6.1, 6.2, 6.3, 6.4, 6.5, 6.6, 6.7, 6.8, 6.9, 7.0, 7.1, 7.2, 7.3, 7.4, 7.5, 7.6, 7.7, 7.8, 7.9, 8.0, 8.1, 8.2, 8.3, 8.4, 8.5, 8.6, 8.7, 8.8, 8.9, 9.0, 9.1, 9.2, 9.3, 9.4, 9.5, 9.6, 9.7, 9.8, 9.9, 10.0, 11.1, 12.2, 13.3, 14.4, 15.5, 17.1, 18.6, 20.2, 21.8, 23.3, 24.9, 26.5, 28.0, 29.6, 31.2, 32.8, 34.3, 35.9, 37.5, 39.0, 40.6, 42.2, 43.7, 45.3, 46.9, 48.4, 50.0]
    private static let t3: InlineArray<61, Double> = [20.0, 22.0, 25.0, 28.0, 32.0, 36.0, 40.0, 45.0, 50.0, 56.0, 63.0, 70.0, 80.0, 90.0, 100.0, 110.0, 125.0, 140.0, 160.0, 180.0, 200.0, 225.0, 250.0, 280.0, 315.0, 355.0, 400.0, 450.0, 500.0, 560.0, 630.0, 700.0, 800.0, 900.0, 1000.0, 1100.0, 1200.0, 1400.0, 1600.0, 1800.0, 2000.0, 2200.0, 2500.0, 2800.0, 3200.0, 3600.0, 4000.0, 4500.0, 5000.0, 5600.0, 6300.0, 7000.0, 8000.0, 9000.0, 10000.0, 11000.0, 12000.0, 14000.0, 16000.0, 18000.0, 20000.0]
    private static let t4: InlineArray<70, Double> = [0.3, 0.4, 0.5, 0.6, 0.7, 0.8, 0.9, 1.0, 1.1, 1.2, 1.3, 1.4, 1.5, 1.6, 1.7, 1.8, 1.9, 2.0, 2.1, 2.2, 2.3, 2.4, 2.5, 2.6, 2.7, 2.8, 2.9, 3.0, 3.1, 3.2, 3.3, 3.4, 3.5, 3.6, 3.7, 3.8, 3.9, 4.0, 4.1, 4.2, 4.3, 4.4, 4.5, 4.6, 4.7, 4.8, 4.9, 5.0, 5.5, 6.0, 6.5, 7.0, 7.5, 8.0, 8.5, 9.0, 9.5, 10.0, 11.0, 12.0, 13.0, 14.0, 15.0, 16.0, 17.0, 18.0, 19.0, 20.0, 25.0, 30.0]
    private static let t5: InlineArray<64, Double> = [0.1, 1.7, 3.2, 4.8, 6.4, 8.0, 9.5, 11.1, 12.7, 14.3, 15.8, 17.4, 19.0, 20.6, 22.1, 23.7, 25.3, 26.9, 28.4, 30.0, 31.6, 33.2, 34.7, 36.3, 37.9, 39.5, 41.0, 42.6, 44.2, 45.7, 47.3, 48.9, 50.5, 52.0, 53.6, 55.2, 56.8, 58.3, 59.9, 61.5, 63.1, 64.6, 66.2, 67.8, 69.4, 70.9, 72.5, 74.1, 75.7, 77.2, 78.8, 80.4, 81.9, 83.5, 85.1, 86.7, 88.2, 89.8, 91.4, 93.0, 94.5, 96.1, 97.7, 99.3]
    private static let t6: InlineArray<45, Double> = [0.1, 0.3, 0.4, 0.6, 0.7, 0.9, 1.0, 1.2, 1.4, 1.5, 1.7, 1.8, 2.0, 2.1, 2.3, 2.5, 2.6, 2.8, 2.9, 3.1, 3.2, 3.4, 3.5, 3.7, 3.9, 4.0, 4.2, 4.3, 4.5, 4.6, 4.8, 5.0, 5.1, 5.3, 5.4, 5.6, 5.7, 5.9, 6.1, 6.2, 6.4, 6.5, 6.7, 6.8, 7.0]
    private static let t7: InlineArray<128, Double> = [0.1, 3.2, 6.4, 9.5, 12.7, 15.8, 19.0, 22.1, 25.3, 28.4, 31.6, 34.7, 37.9, 41.0, 44.2, 47.3, 50.5, 53.6, 56.8, 59.9, 63.1, 66.2, 69.4, 72.5, 75.7, 78.8, 82.0, 85.1, 88.3, 91.4, 94.6, 97.7, 100.9, 104.0, 107.2, 110.3, 113.5, 116.6, 119.8, 122.9, 126.1, 129.2, 132.4, 135.5, 138.6, 141.8, 144.9, 148.1, 151.2, 154.4, 157.5, 160.7, 163.8, 167.0, 170.1, 173.3, 176.4, 179.6, 182.7, 185.9, 189.0, 192.2, 195.3, 198.5, 201.6, 204.8, 207.9, 211.1, 214.2, 217.4, 220.5, 223.7, 226.8, 230.0, 233.1, 236.3, 239.4, 242.6, 245.7, 248.9, 252.0, 255.2, 258.3, 261.5, 264.6, 267.7, 270.9, 274.0, 277.2, 280.3, 283.5, 286.6, 289.8, 292.9, 296.1, 299.2, 302.4, 305.5, 308.7, 311.8, 315.0, 318.1, 321.3, 324.4, 327.6, 330.7, 333.9, 337.0, 340.2, 343.3, 346.5, 349.6, 352.8, 355.9, 359.1, 362.2, 365.4, 368.5, 371.7, 374.8, 378.0, 381.1, 384.3, 387.4, 390.6, 393.7, 396.9, 400.0]
    private static let t8: InlineArray<20, Double> = [1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, 8.0, 9.0, 10.0, 12.0, 14.0, 16.0, 18.0, 20.0, 23.0, 26.0, 30.0, 35.0, 40.0]
    private static let t9: InlineArray<16, Double> = [10.0, 15.0, 25.0, 35.0, 45.0, 55.0, 65.0, 75.0, 85.0, 100.0, 115.0, 140.0, 170.0, 230.0, 340.0, 680.0]
    private static let t10: InlineArray<8, Double> = [1.0, 1.5, 2.0, 3.0, 5.0, 7.0, 10.0, 20.0]
    private static let t11: InlineArray<105, Double> = [0.5, 0.8, 1.0, 1.3, 1.5, 1.8, 2.0, 2.3, 2.6, 2.8, 3.1, 3.3, 3.6, 3.9, 4.1, 4.4, 4.6, 4.9, 5.2, 5.4, 5.7, 5.9, 6.2, 6.5, 6.7, 7.0, 7.2, 7.5, 7.8, 8.0, 8.3, 8.6, 8.8, 9.1, 9.4, 9.6, 9.9, 10.2, 10.4, 10.7, 11.0, 11.2, 11.5, 11.8, 12.1, 12.3, 12.6, 12.9, 13.1, 13.4, 13.7, 14.0, 14.2, 14.5, 14.8, 15.1, 15.4, 15.6, 15.9, 16.2, 16.5, 16.8, 17.1, 17.3, 17.6, 17.9, 18.2, 18.5, 18.8, 19.1, 19.4, 19.7, 20.0, 20.2, 20.5, 20.8, 21.1, 21.4, 21.7, 22.0, 22.4, 22.7, 23.0, 23.3, 23.6, 23.9, 24.2, 24.5, 24.9, 25.2, 25.5, 25.8, 26.1, 26.5, 26.8, 27.1, 27.5, 27.8, 28.1, 28.5, 28.8, 29.2, 29.5, 29.9, 30.2]

    public static func value(_ table: Int, _ index: Int) -> Double {
        switch table {
        case 1: t1[min(127, max(0, index))]
        case 2: t2[min(127, max(0, index))]
        case 3: t3[min(60, max(0, index))]
        case 4: t4[min(69, max(0, index))]
        case 5: t5[min(63, max(0, index))]
        case 6: t6[min(44, max(0, index))]
        case 7: t7[min(127, max(0, index))]
        case 8: t8[min(19, max(0, index))]
        case 9: t9[min(15, max(0, index))]
        case 10: t10[min(7, max(0, index))]
        case 11: t11[min(104, max(0, index))]
        default: Double(index)
        }
    }
}
