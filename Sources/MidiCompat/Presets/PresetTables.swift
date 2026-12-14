// SPDX-License-Identifier: GPL-3.0-or-later
// E07: static standard voice-name tables + XG remap tables (ENGINE_SPEC §5.4).

/// Static (file-independent) preset tables: standard voice names and the
/// XG→GS / XG-SFX→GM remap tables. All reads are O(1) and allocation-free.
///
/// Name sources:
/// - GM: MMA General MIDI Level 1 Sound Set.
/// - MT-32: Roland MT-32 patch list (device presets 1-128, stored 0-based).
/// - XG SFX + kits: Yamaha P-515 Data List (PRG 1-based on paper, stored
///   0-based). Entries marked INFERRED carry names printed in the SFX Kit key
///   map whose melodic program follows the kit-key-minus-35 sequence.
/// - GS kits: Roland SC-55 Map core kits; the kit-number skeleton is
///   cross-verified against the Yamaha XG core kit list.
public enum PresetTables {
    // MARK: - Voice names

    /// GM program names indexed by program 0-127.
    public static let gmNames: [String] = [
        "Acoustic Grand Piano", "Bright Acoustic Piano", "Electric Grand Piano", "Honky-tonk Piano",
        "Electric Piano 1", "Electric Piano 2", "Harpsichord", "Clavi",
        "Celesta", "Glockenspiel", "Music Box", "Vibraphone",
        "Marimba", "Xylophone", "Tubular Bells", "Dulcimer",
        "Drawbar Organ", "Percussive Organ", "Rock Organ", "Church Organ",
        "Reed Organ", "Accordion", "Harmonica", "Tango Accordion",
        "Acoustic Guitar (nylon)", "Acoustic Guitar (steel)", "Electric Guitar (jazz)",
        "Electric Guitar (clean)",
        "Electric Guitar (muted)", "Overdriven Guitar", "Distortion Guitar", "Guitar harmonics",
        "Acoustic Bass", "Electric Bass (finger)", "Electric Bass (pick)", "Fretless Bass",
        "Slap Bass 1", "Slap Bass 2", "Synth Bass 1", "Synth Bass 2",
        "Violin", "Viola", "Cello", "Contrabass",
        "Tremolo Strings", "Pizzicato Strings", "Orchestral Harp", "Timpani",
        "String Ensemble 1", "String Ensemble 2", "SynthStrings 1", "SynthStrings 2",
        "Choir Aahs", "Voice Oohs", "Synth Voice", "Orchestra Hit",
        "Trumpet", "Trombone", "Tuba", "Muted Trumpet",
        "French Horn", "Brass Section", "SynthBrass 1", "SynthBrass 2",
        "Soprano Sax", "Alto Sax", "Tenor Sax", "Baritone Sax",
        "Oboe", "English Horn", "Bassoon", "Clarinet",
        "Piccolo", "Flute", "Recorder", "Pan Flute",
        "Blown Bottle", "Shakuhachi", "Whistle", "Ocarina",
        "Lead 1 (square)", "Lead 2 (sawtooth)", "Lead 3 (calliope)", "Lead 4 (chiff)",
        "Lead 5 (charang)", "Lead 6 (voice)", "Lead 7 (fifths)", "Lead 8 (bass + lead)",
        "Pad 1 (new age)", "Pad 2 (warm)", "Pad 3 (polysynth)", "Pad 4 (choir)",
        "Pad 5 (bowed)", "Pad 6 (metallic)", "Pad 7 (halo)", "Pad 8 (sweep)",
        "FX 1 (rain)", "FX 2 (soundtrack)", "FX 3 (crystal)", "FX 4 (atmosphere)",
        "FX 5 (brightness)", "FX 6 (goblins)", "FX 7 (echoes)", "FX 8 (sci-fi)",
        "Sitar", "Banjo", "Shamisen", "Koto",
        "Kalimba", "Bag pipe", "Fiddle", "Shanai",
        "Tinkle Bell", "Agogo", "Steel Drums", "Woodblock",
        "Taiko Drum", "Melodic Tom", "Synth Drum", "Reverse Cymbal",
        "Guitar Fret Noise", "Breath Noise", "Seashore", "Bird Tweet",
        "Telephone Ring", "Helicopter", "Applause", "Gunshot",
    ]

    /// MT-32 timbre names indexed by program 0-127 (= device preset minus 1).
    public static let mt32Names: [String] = [
        "Acou Piano 1", "Acou Piano 2", "Acou Piano 3", "Elec Piano 1",
        "Elec Piano 2", "Elec Piano 3", "Elec Piano 4", "Honkytonk",
        "Elec Org 1", "Elec Org 2", "Elec Org 3", "Elec Org 4",
        "Pipe Org 1", "Pipe Org 2", "Pipe Org 3", "Accordion",
        "Harpsi 1", "Harpsi 2", "Harpsi 3", "Clavi 1",
        "Clavi 2", "Clavi 3", "Celesta 1", "Celesta 2",
        "Syn Brass 1", "Syn Brass 2", "Syn Brass 3", "Syn Brass 4",
        "Syn Bass 1", "Syn Bass 2", "Syn Bass 3", "Syn Bass 4",
        "Fantasy", "Harmo Pan", "Chorale", "Glasses",
        "Soundtrack", "Atmosphere", "Warm Bell", "Funny Vox",
        "Echo Bell", "Ice Rain", "Oboe 2001", "Echo Pan",
        "Doctor Solo", "Schooldaze", "Bellsinger", "Square Wave",
        "Str Sect 1", "Str Sect 2", "Str Sect 3", "Pizzicato",
        "Violin 1", "Violin 2", "Cello 1", "Cello 2",
        "Contrabass", "Harp 1", "Harp 2", "Guitar 1",
        "Guitar 2", "Elec Gtr 1", "Elec Gtr 2", "Sitar",
        "Acou Bass 1", "Acou Bass 2", "Elec Bass 1", "Elec Bass 2",
        "Slap Bass 1", "Slap Bass 2", "Fretless 1", "Fretless 2",
        "Flute 1", "Flute 2", "Piccolo 1", "Piccolo 2",
        "Recorder", "Pan Pipes", "Sax 1", "Sax 2",
        "Sax 3", "Sax 4", "Clarinet 1", "Clarinet 2",
        "Oboe", "Engl Horn", "Bassoon", "Harmonica",
        "Trumpet 1", "Trumpet 2", "Trombone 1", "Trombone 2",
        "Fr Horn 1", "Fr Horn 2", "Tuba", "Brs Sect 1",
        "Brs Sect 2", "Vibe 1", "Vibe 2", "Syn Mallet",
        "Windbell", "Glock", "Tube Bell", "Xylophone",
        "Marimba", "Koto", "Sho", "Shakuhachi",
        "Whistle 1", "Whistle 2", "Bottleblow", "Breathpipe",
        "Timpani", "Melodic Tom", "Deep Snare", "Elec Perc 1",
        "Elec Perc 2", "Taiko", "Taiko Rim", "Cymbal",
        "Castanets", "Triangle", "Orche Hit", "Telephone",
        "Bird Tweet", "One Note Jam", "Water Bells", "Jungle Tune",
    ]

    /// XG SFX melodic bank (MSB 64, LSB 0) names by program, nil = no voice.
    public static let xgSFXNames: [String?] = {
        var t: [String?] = Array(repeating: nil, count: 128)
        t[0] = "Cutting Noise"
        t[1] = "Cutting Noise 2"
        t[3] = "String Slap"
        t[16] = "Flute Key Click"
        t[32] = "Shower"
        t[33] = "Thunder"
        t[34] = "Wind"
        t[35] = "Stream"
        t[36] = "Bubble"
        t[37] = "Feed"
        t[48] = "Dog"
        t[49] = "Horse"
        t[50] = "Bird Tweet 2"
        t[54] = "Ghost"
        t[55] = "Maou"
        t[64] = "Phone Call"
        t[65] = "Door Squeak"
        t[66] = "Door Slam"  // INFERRED (SFX Kit ordering)
        t[67] = "Scratch Cut"  // INFERRED (SFX Kit ordering)
        t[68] = "Scratch Split"  // INFERRED (SFX Kit ordering)
        t[69] = "Wind Chime"  // INFERRED (SFX Kit ordering)
        t[70] = "Telephone Ring"  // INFERRED (SFX Kit ordering)
        t[80] = "Car Engine Ignition"  // INFERRED (SFX Kit ordering)
        t[81] = "Car Tires Squeal"
        t[82] = "Car Passing"
        t[83] = "Car Crash"
        t[84] = "Siren"
        t[85] = "Train"
        t[86] = "Jet Plane"
        t[87] = "Starship"
        t[88] = "Burst"
        t[89] = "Roller Coaster"
        t[90] = "Submarine"
        t[96] = "Laugh"
        t[97] = "Scream"
        t[98] = "Punch"
        t[99] = "Heartbeat"
        t[100] = "Footsteps"
        t[112] = "Machine Gun"
        t[113] = "Laser Gun"
        t[114] = "Explosion"
        t[115] = "Firework"
        return t
    }()

    /// XG drum kits at MSB 127, LSB 0, by program, nil = no kit.
    public static let xgKit127Names: [String?] = {
        var t: [String?] = Array(repeating: nil, count: 128)
        t[0] = "Standard Kit 1"
        t[1] = "Standard Kit 2"
        t[8] = "Room Kit"
        t[16] = "Rock Kit"
        t[24] = "Electro Kit"
        t[25] = "Analog Kit"
        t[27] = "Dance Kit"
        t[32] = "Jazz Kit"
        t[40] = "Brush Kit"
        t[41] = "Real Brushes"
        t[48] = "Symphony Kit"
        t[56] = "Hip Hop Kit"
        t[57] = "Break Kit"
        t[87] = "Power Kit"
        t[91] = "Real Drums"
        return t
    }()

    /// XG kits at MSB 126, LSB 0 (SFX kits), by program, nil = no kit.
    public static let xgKit126Names: [String?] = {
        var t: [String?] = Array(repeating: nil, count: 128)
        t[0] = "SFX Kit 1"
        t[1] = "SFX Kit 2"
        t[43] = "Pop Latin Kit"
        return t
    }()

    /// GS drum kits at CC0 127, LSB 0, by program, nil = no verified kit.
    /// Core 8 + Orchestra/SFX (slots verified against the SC-55 v1.xx
    /// drumkit fallback map, via ScummVM's GS_DRUMKIT_FALLBACK_MAP).
    public static let gsKitNames: [String?] = {
        var t: [String?] = Array(repeating: nil, count: 128)
        t[0] = "Standard 1"
        t[1] = "Standard 2"
        t[8] = "Room"
        t[16] = "Power"
        t[24] = "Electric"
        t[25] = "Analog"
        t[32] = "Jazz"
        t[40] = "Brush"
        t[48] = "Orchestra"
        t[56] = "SFX"
        return t
    }()

    // MARK: - Name lookups

    public static func gmName(program: UInt8) -> String {
        guard program < 128 else { return "Program \(program)" }
        return gmNames[Int(program)]
    }

    public static func mt32Name(program: UInt8) -> String {
        guard program < 128 else { return "Program \(program)" }
        return mt32Names[Int(program)]
    }

    public static func xgSFXName(program: UInt8) -> String? {
        guard program < 128 else { return nil }
        return xgSFXNames[Int(program)]
    }

    /// XG kit name for a `(MSB, LSB, program)` drum selection.
    public static func xgKitName(msb: UInt8, lsb: UInt8, program: UInt8) -> String? {
        guard program < 128 else { return nil }
        switch (msb, lsb) {
        case (127, 0): return xgKit127Names[Int(program)]
        case (126, 0): return xgKit126Names[Int(program)]
        default: return nil
        }
    }

    /// GS kit name for a `(127, 0, program)` drum selection.
    public static func gsKitName(program: UInt8) -> String? {
        guard program < 128 else { return nil }
        return gsKitNames[Int(program)]
    }

    // MARK: - Static remap tables

    /// Static XG→GS melodic variation table (§5.4 XG rule, GS-compatible layout).
    ///
    /// Returns the GS bank (CC0) for an XG `(LSB, program)` voice, or nil to
    /// continue the chain with `(CC32, program) → (0, program)`. XG and GS
    /// variation numberings are incompatible systems, so only (a) the
    /// structurally certain identity (`LSB 0` = Normal = bank 0) and (b)
    /// voices verified by name against the Yamaha MU100 XG list and the
    /// GeneralUser GS bank layout are mapped; every other bank falls through.
    ///
    /// Verified entries (`program` is 0-based):
    /// - XG `(LSB 64, 49)` "Velo.Str 2" → GS `(11, 49)` "Velo Strings".
    public static func xgToGSBank(xgLSB: UInt8, program: UInt8) -> UInt8? {
        if xgLSB == 0 { return 0 }
        switch (xgLSB, program) {
        case (64, 49): return 11
        default: return nil
        }
    }

    /// 非 LSB 0 的對應只在目標音色名稱含此關鍵字時才採用（避免別的 SoundFont
    /// 在同一個 bank／program 放了不同音色而誤對）；LSB 0 不需要。
    public static func xgToGSNameKeyword(xgLSB: UInt8, program: UInt8) -> String? {
        switch (xgLSB, program) {
        case (64, 49): return "velo"
        default: return nil
        }
    }

    /// Static XG-SFX→GM approximation table (§5.4 XG SFX rule): maps a standard
    /// XG SFX program to the nearest GM melodic program (bank 0). Returns nil
    /// for undefined SFX programs (chain exhausted → unresolved).
    ///
    /// The mapping is an E07 engineering approximation (SFX semantics → GM
    /// Sound Effects 120-127, drums 112-119, and synth effects 96-103).
    public static func xgSFXToGMProgram(sfxProgram: UInt8) -> UInt8? {
        guard sfxProgram < 128 else { return nil }
        return sfxToGM[Int(sfxProgram)]
    }

    private static let sfxToGM: [UInt8?] = {
        var t: [UInt8?] = Array(repeating: nil, count: 128)
        t[0] = 120  // Cutting Noise → Guitar Fret Noise
        t[1] = 120  // Cutting Noise 2 → Guitar Fret Noise
        t[3] = 120  // String Slap → Guitar Fret Noise
        t[16] = 121  // Flute Key Click → Breath Noise
        t[32] = 122  // Shower → Seashore
        t[33] = 116  // Thunder → Taiko Drum
        t[34] = 122  // Wind → Seashore
        t[35] = 122  // Stream → Seashore
        t[36] = 98  // Bubble → FX 3 (crystal)
        t[37] = 30  // Feed → Distortion Guitar
        t[48] = 123  // Dog → Bird Tweet
        t[49] = 123  // Horse → Bird Tweet
        t[50] = 123  // Bird Tweet 2 → Bird Tweet
        t[54] = 103  // Ghost → FX 8 (sci-fi)
        t[55] = 101  // Maou → FX 6 (goblins)
        t[64] = 124  // Phone Call → Telephone Ring
        t[65] = 120  // Door Squeak → Guitar Fret Noise
        t[66] = 116  // Door Slam → Taiko Drum
        t[67] = 118  // Scratch Cut → Synth Drum
        t[68] = 118  // Scratch Split → Synth Drum
        t[69] = 112  // Wind Chime → Tinkle Bell
        t[70] = 124  // Telephone Ring → Telephone Ring
        t[80] = 118  // Car Engine Ignition → Synth Drum
        t[81] = 120  // Car Tires Squeal → Guitar Fret Noise
        t[82] = 125  // Car Passing → Helicopter
        t[83] = 127  // Car Crash → Gunshot
        t[84] = 125  // Siren → Helicopter
        t[85] = 125  // Train → Helicopter
        t[86] = 125  // Jet Plane → Helicopter
        t[87] = 103  // Starship → FX 8 (sci-fi)
        t[88] = 127  // Burst → Gunshot
        t[89] = 103  // Roller Coaster → FX 8 (sci-fi)
        t[90] = 99  // Submarine → FX 4 (atmosphere)
        t[96] = 126  // Laugh → Applause
        t[97] = 101  // Scream → FX 6 (goblins)
        t[98] = 116  // Punch → Taiko Drum
        t[99] = 116  // Heartbeat → Taiko Drum
        t[100] = 115  // Footsteps → Woodblock
        t[112] = 127  // Machine Gun → Gunshot
        t[113] = 103  // Laser Gun → FX 8 (sci-fi)
        t[114] = 127  // Explosion → Gunshot
        t[115] = 127  // Firework → Gunshot
        return t
    }()
    /// True when a preset stored in SF2 bank 64 has a name matching an XG SFX
    /// (`CC0 == 64`) voice rather than an XG melodic variation (`CC32 == 64`).
    /// Evaluated once at catalog build time (control side).
    public static func looksLikeXGSFXPreset(program: UInt8, name: String) -> Bool {
        guard program < 128, !name.isEmpty else { return false }
        let lower = name.lowercased()
        if lower.contains("sfx") { return true }
        guard let expected = xgSFXNames[Int(program)] else { return false }
        if lower.contains(expected.lowercased()) { return true }
        switch program {
        case 0, 1: return lower.contains("cut")
        case 16: return lower.contains("click")
        case 32: return lower.contains("rain") || lower.contains("shower")
        case 33: return lower.contains("thunder")
        case 34: return lower.contains("wind")
        case 35: return lower.contains("stream")
        case 36: return lower.contains("bubble")
        case 48: return lower.contains("dog") || lower.contains("bark")
        case 49: return lower.contains("horse") || lower.contains("gallop")
        case 50: return lower.contains("bird")
        case 54: return lower.contains("ghost")
        case 55: return lower.contains("maou")
        case 64, 70:
            return lower.contains("phone") || lower.contains("dtmf") || lower.contains("dial")
        case 65, 66: return lower.contains("door")
        case 67, 68: return lower.contains("scratch")
        case 69: return lower.contains("chime")
        case 80...83:
            return lower.contains("car") || lower.contains("engine") || lower.contains("crash")
        case 84: return lower.contains("siren")
        case 85: return lower.contains("train")
        case 86: return lower.contains("jet")
        case 87: return lower.contains("starship") || lower.contains("star ship")
        case 88: return lower.contains("burst")
        case 89: return lower.contains("coaster")
        case 90: return lower.contains("submarine")
        case 96: return lower.contains("laugh")
        case 97: return lower.contains("scream")
        case 98: return lower.contains("punch")
        case 99: return lower.contains("heart")
        case 100: return lower.contains("footstep")
        case 112: return lower.contains("machine gun") || lower.contains("gun")
        case 113: return lower.contains("laser")
        case 114: return lower.contains("explos")
        case 115: return lower.contains("firework") || lower.contains("fire work")
        default: return false
        }
    }

    /// Touches every lazily-initialized table so first use never happens on
    /// the render loop (E09's engine init calls this control-side).
    public static func warm() {
        _ =
            gmNames.count + mt32Names.count + xgSFXNames.count
            + xgKit127Names.count + xgKit126Names.count + gsKitNames.count
        _ = xgSFXToGMProgram(sfxProgram: 0)
    }
}
