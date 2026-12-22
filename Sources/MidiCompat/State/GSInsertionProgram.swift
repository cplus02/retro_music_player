// SPDX-License-Identifier: GPL-3.0-or-later
/// SC-88Pro EFX type bytes. Thru and unknown programs bypass the insert.
public enum GSInsertionProgram {
    public static func isSupported(_ code: UInt16) -> Bool {
        switch code {
        case 0x0100...0x0103, 0x0110...0x0111, 0x0120...0x0126, 0x0130...0x0131,
            0x0140...0x0144, 0x0150...0x0157, 0x0160...0x0161, 0x0170...0x0173,
            0x0200...0x020B, 0x0300, 0x0400...0x0406, 0x0500, 0x1100...0x1108: true
        default: false
        }
    }

    /// UI only; keep string construction off the render thread.
    public static func name(_ code: UInt16) -> String? {
        names[code]
    }

    private static let names: [UInt16: String] = [
        0x0100: "Stereo EQ", 0x0101: "Spectrum", 0x0102: "Enhancer", 0x0103: "Humanizer",
        0x0110: "Overdrive", 0x0111: "Distortion", 0x0120: "Phaser", 0x0121: "Auto Wah",
        0x0122: "Rotary", 0x0123: "Stereo Flanger", 0x0124: "Step Flanger",
        0x0125: "Tremolo", 0x0126: "Auto Pan", 0x0130: "Compressor", 0x0131: "Limiter",
        0x0140: "Hexa Chorus", 0x0141: "Tremolo Chorus", 0x0142: "Stereo Chorus",
        0x0143: "Space D", 0x0144: "3D Chorus", 0x0150: "Stereo Delay", 0x0151: "Mod Delay",
        0x0152: "3 Tap Delay", 0x0153: "4 Tap Delay", 0x0154: "Time Control Delay",
        0x0155: "Reverb", 0x0156: "Gate Reverb", 0x0157: "3D Delay",
        0x0160: "2 Pitch Shifter", 0x0161: "Feedback Pitch Shifter", 0x0170: "3D Auto",
        0x0171: "3D Manual", 0x0172: "Lo-Fi 1", 0x0173: "Lo-Fi 2",
        0x0200: "Overdrive → Chorus", 0x0201: "Overdrive → Flanger", 0x0202: "Overdrive → Delay",
        0x0203: "Distortion → Chorus", 0x0204: "Distortion → Flanger", 0x0205: "Distortion → Delay",
        0x0206: "Enhancer → Chorus", 0x0207: "Enhancer → Flanger", 0x0208: "Enhancer → Delay",
        0x0209: "Chorus → Delay", 0x020A: "Flanger → Delay", 0x020B: "Chorus → Flanger",
        0x0300: "Rotary Multi", 0x0400: "Guitar Multi 1", 0x0401: "Guitar Multi 2",
        0x0402: "Guitar Multi 3", 0x0403: "Clean Guitar Multi 1", 0x0404: "Clean Guitar Multi 2",
        0x0405: "Bass Multi", 0x0406: "Rhodes Multi", 0x0500: "Keyboard Multi",
        0x1100: "Chorus / Delay", 0x1101: "Flanger / Delay", 0x1102: "Chorus / Flanger",
        0x1103: "Overdrive 1 / 2", 0x1104: "Overdrive / Rotary", 0x1105: "Overdrive / Phaser",
        0x1106: "Overdrive / Auto Wah", 0x1107: "Phaser / Rotary", 0x1108: "Phaser / Auto Wah",
    ]
}
