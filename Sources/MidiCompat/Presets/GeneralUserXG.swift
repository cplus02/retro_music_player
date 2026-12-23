// SPDX-License-Identifier: GPL-3.0-or-later

extension GeneralUserMap {
    /// Sparse, zero-based approximations after voice(_:_:_:) misses. MSB 64 ignores LSB.
    /// A single GeneralUser preset substitutes timbre, not a loop, split or phrase.
    static func extraXG(_ msb: UInt8, _ lsb: UInt8, _ pc: UInt8) -> Voice? {
        guard lsb < 128 else { return nil }
        switch (msb, lsb, pc) {

        // 以弦噪近似切音、滑弦或刮弦
        case (64, _, 2): return Voice(4, 124)  // DstCutNz → Scratch
        case (64, _, 4): return Voice(0, 120)  // B.Slide → Fret Noise
        case (64, _, 5): return Voice(4, 124)  // P.Scrape → Scratch

        // 以風聲近似洞穴空間感
        case (64, _, 38): return Voice(3, 122)  // Cave → Wind

        // 缺原動物叫聲，僅近似音高或吼聲質感
        case (64, _, 51): return Voice(0, 123)  // Kitty → Birds
        case (64, _, 52): return Voice(1, 123)  // Growl → Dog

        // 以陰森或細碎聲響近似特殊音效
        case (64, _, 53): return Voice(0, 101)  // Haunted → Goblin
        case (64, _, 56): return Voice(0, 123)  // Insects → Birds
        case (64, _, 57): return Voice(0, 122)  // Bacteria → Seashore

        // 唱盤動作
        case (64, _, 71): return Voice(1, 120)  // AnthrScr → Cut Noise
        case (64, _, 72): return Voice(0, 122)  // TurnTabl → Seashore

        // 科幻音效
        case (64, _, 91): return Voice(8, 125)  // Cnectvty → Starship
        case (64, _, 92): return Voice(11, 96)  // Mystery → Mystery Pad
        case (64, _, 93): return Voice(0, 119)  // Charging → Reverse Cymbal

        // 缺第二種掌聲錄音
        case (64, _, 101): return Voice(0, 126)  // Applaus2 → Applause

        // 以爆炸近似火球衝擊
        case (64, _, 116): return Voice(3, 127)  // Fireball → Explosion

        // 保留鍵盤或木琴的短促起音
        case (48, 0, 0): return Voice(0, 7)  // MtdClavi → Clavinet
        case (48, 0, 1): return Voice(0, 13)  // Orimba → Xylophone

        // 以合成短音或斷奏近似，無原音色分層
        case (48, 8, 0): return Voice(12, 38)  // Beeline → Mean Saw Bass
        case (48, 8, 1): return Voice(12, 38)  // BlineHrd → Mean Saw Bass
        case (48, 8, 2): return Voice(0, 38)  // Dwarf → Synth Bass 1
        case (48, 8, 3): return Voice(1, 80)  // Byte → Square Wave
        case (48, 8, 4): return Voice(0, 5)  // Ping → FM Electric Piano
        case (48, 8, 5): return Voice(0, 30)  // NastyCut → Distortion Guitar
        case (48, 8, 6): return Voice(8, 30)  // NstyCtSt → Feedback Guitar
        case (48, 8, 7): return Voice(0, 98)  // Xe → Crystal
        case (48, 8, 8): return Voice(0, 16)  // OrganHit → Tonewheel Organ
        case (48, 8, 9): return Voice(8, 17)  // OrgnHit+ → Detuned Perc. Organ
        case (48, 8, 10): return Voice(0, 55)  // Soft Hit → Orchestra Hit
        case (48, 8, 11): return Voice(0, 84)  // Vein → Charang
        case (48, 8, 12): return Voice(1, 98)  // Packet → Synth Mallet
        case (48, 8, 13): return Voice(0, 80)  // Jolly → Square Lead
        case (48, 8, 14): return Voice(12, 80)  // Jolly + → Square Lead 2
        case (48, 8, 15): return Voice(0, 84)  // Envy → Charang
        case (48, 8, 16): return Voice(0, 84)  // EnvyShrt → Charang
        case (48, 8, 17): return Voice(0, 17)  // Cough → Percussive Organ
        case (48, 8, 18): return Voice(1, 98)  // Remark → Synth Mallet
        case (48, 8, 19): return Voice(8, 14)  // Potala → Church Bells
        case (48, 8, 20): return Voice(0, 84)  // Fury → Charang
        case (48, 8, 21): return Voice(11, 98)  // Glocken+ → Synth Chime

        // 以合成器、風琴或人聲近似，無原循環
        case (48, 16, 0): return Voice(11, 100)  // Rage → Bright Saw Stack
        case (48, 16, 1): return Voice(1, 80)  // TnglCaos → Square Wave
        case (48, 16, 2): return Voice(0, 90)  // Incontnc → Polysynth
        case (48, 16, 3): return Voice(1, 98)  // IncntClk → Synth Mallet
        case (48, 16, 4): return Voice(1, 81)  // CheapOsc → Saw Wave
        case (48, 16, 5): return Voice(1, 80)  // CheapOc+ → Square Wave
        case (48, 16, 6): return Voice(8, 17)  // NstOrSpl → Detuned Perc. Organ
        case (48, 16, 7): return Voice(1, 98)  // SprClick → Synth Mallet
        case (48, 16, 8): return Voice(0, 8)  // Boomout → Celeste
        case (48, 16, 9): return Voice(0, 91)  // ChoirSpl → Space Voice
        case (48, 16, 10): return Voice(0, 75)  // Veld → Pan Flute
        case (48, 16, 11): return Voice(0, 54)  // VaporVox → Synth Voice
        case (48, 16, 12): return Voice(0, 54)  // VoxShoot → Synth Voice
        case (48, 16, 13): return Voice(0, 17)  // SemiacOr → Percussive Organ

        // 以合成器或風琴近似，無原循環及分層
        case (48, 24, 0): return Voice(0, 84)  // Fuss → Charang
        case (48, 24, 1): return Voice(0, 95)  // VanAllen → Sweep Pad
        case (48, 24, 2): return Voice(0, 91)  // Divinity → Space Voice
        case (48, 24, 3): return Voice(11, 96)  // Paranoia → Mystery Pad
        case (48, 24, 4): return Voice(11, 100)  // Vexation → Bright Saw Stack
        case (48, 24, 5): return Voice(0, 16)  // CalcOrg1 → Tonewheel Organ
        case (48, 24, 6): return Voice(8, 17)  // CalcOrg2 → Detuned Perc. Organ
        case (48, 24, 7): return Voice(0, 18)  // CalcOrg3 → Rock Organ
        case (48, 24, 8): return Voice(8, 17)  // ChoCalcO → Detuned Perc. Organ
        case (48, 24, 9): return Voice(1, 80)  // Sodium → Square Wave

        // 循環樂句的基底音色
        case (48, 48, 0): return Voice(2, 102)  // Reflex 1 → Echo Pan
        case (48, 48, 1): return Voice(2, 102)  // Reflex 2 → Echo Pan
        case (48, 48, 2): return Voice(1, 98)  // Prcesion → Synth Mallet
        case (48, 48, 3): return Voice(2, 102)  // RndmWalk → Echo Pan
        case (48, 48, 4): return Voice(1, 80)  // RandmRun → Square Wave

        // 以合成音場替代複音循環樂句
        case (48, 56, 0): return Voice(5, 124)  // Insanity → Windchime
        case (48, 56, 1): return Voice(0, 97)  // Habakkuk → Soundtrack

        // 噪音與滑落效果的基底音色
        case (48, 64, 0): return Voice(3, 127)  // DstnFire → Explosion
        case (48, 64, 1): return Voice(0, 84)  // BlowNoiz → Charang
        case (48, 64, 2): return Voice(11, 78)  // Fall → Whistlin'
        case (48, 64, 3): return Voice(9, 125)  // Chaff → Burst Noise

        // 以相近的衝擊、氣聲或音場替代特殊效果
        case (48, 72, 0): return Voice(2, 122)  // Litning → Thunder
        case (48, 72, 1): return Voice(1, 80)  // Oof → Square Wave
        case (48, 72, 2): return Voice(0, 103)  // Lust → Star Theme
        case (48, 72, 3): return Voice(0, 93)  // Lust St → Metal Pad
        case (48, 72, 4): return Voice(0, 55)  // SoftHit+ → Orchestra Hit
        case (48, 72, 5): return Voice(0, 19)  // Cough + → Pipe Organ
        case (48, 72, 6): return Voice(11, 61)  // Ruin → Brass Section 3
        case (48, 72, 7): return Voice(0, 18)  // Ruin St → Rock Organ
        case (48, 72, 8): return Voice(0, 48)  // Vein + → Fast Strings
        case (48, 72, 9): return Voice(0, 103)  // Universe → Star Theme
        case (48, 72, 10): return Voice(0, 103)  // UnvrsSwp → Star Theme
        case (48, 72, 11): return Voice(0, 19)  // Xe + → Pipe Organ
        case (48, 72, 12): return Voice(0, 99)  // Daze → Atmosphere
        case (48, 72, 13): return Voice(0, 17)  // Refusal → Percussive Organ
        case (48, 72, 14): return Voice(0, 14)  // Refusal+ → Tubular Bells
        case (48, 72, 15): return Voice(11, 96)  // Lie → Mystery Pad
        case (48, 72, 16): return Voice(0, 93)  // Malice → Metal Pad
        case (48, 72, 17): return Voice(0, 86)  // Doubt → 5th Saw Wave
        case (48, 72, 18): return Voice(0, 86)  // DoubtDbl → 5th Saw Wave

        // 以雷射短音近似電子掃頻
        case (48, 80, 0): return Voice(2, 127)  // Zipzap → Lasergun

        // 以電子音效替代原效果樂句
        case (48, 88, 0): return Voice(1, 125)  // Escape → Car-Engine
        case (48, 88, 1): return Voice(2, 127)  // Zigzag → Lasergun
        case (48, 88, 2): return Voice(0, 127)  // Scud → Gun Shot
        case (48, 88, 3): return Voice(11, 96)  // Hinayana → Mystery Pad
        case (48, 88, 4): return Voice(5, 122)  // Boot → Bubbles
        case (48, 88, 5): return Voice(0, 101)  // Anathema → Goblin
        case (48, 88, 6): return Voice(5, 122)  // Germ 1 → Bubbles
        case (48, 88, 7): return Voice(5, 122)  // Germ 2 → Bubbles
        case (48, 88, 8): return Voice(9, 125)  // Malfnctn → Burst Noise

        // 以單一有音高的打擊音替代分鍵或疊音
        case (48, 96, 0): return Voice(0, 113)  // TinKettl → Agogo
        case (48, 96, 1): return Voice(8, 118)  // K/S Anlg → 808 Tom
        case (48, 96, 2): return Voice(8, 117)  // K/S Humd → Melodic Tom 2
        case (48, 96, 3): return Voice(2, 120)  // K/S Slap → String Slap
        case (48, 96, 4): return Voice(0, 119)  // Rvr/Crsh → Reverse Cymbal

        // 以旋律打擊音近似，無原節奏及分鍵
        case (48, 104, 0): return Voice(0, 9)  // Satya → Glockenspiel
        case (48, 104, 1): return Voice(8, 14)  // Monastry → Church Bells
        case (48, 104, 2): return Voice(0, 11)  // Vinaya → Vibraphone
        case (48, 104, 3): return Voice(11, 14)  // Prana → Bell Tower
        case (48, 104, 4): return Voice(0, 118)  // Delight → Synth Drum
        case (48, 104, 5): return Voice(0, 5)  // Puja → FM Electric Piano
        case (48, 104, 6): return Voice(0, 118)  // Bent Tom → Synth Drum

        // 節奏樂句的基底音色
        case (48, 120, 0): return Voice(0, 113)  // Vodou → Agogo

        // 以鋼琴加弦樂近似鋪底層
        case (0, 40, 1): return Voice(11, 0)  // SyPadPno → Piano & Str.-Fade

        // 改用慢起音弦樂
        case (0, 52, 48): return Voice(0, 49)  // Lento → Slow Strings

        // 改用銅管群近似銅管重擊
        case (0, 65, 55): return Voice(8, 61)  // BrssStab → Brass Section 2

        // 改用合成銅管近似八〇年代銅管重擊
        case (0, 67, 55): return Voice(0, 62)  // BrStab80 → Synth Brass 1

        // 改用管風琴近似教堂音色
        case (0, 72, 16): return Voice(0, 19)  // ChapelOr → Pipe Organ

        // 改用慢起音弦樂近似漸強
        case (0, 73, 48): return Voice(0, 49)  // SwellStr → Slow Strings

        // 改用合成貝斯替代原本的原聲貝斯
        case (0, 96, 32): return Voice(0, 38)  // WalkSyBa → Synth Bass 1

        // 改用簧風琴近似笙的自由簧音色
        case (0, 96, 109): return Voice(0, 20)  // Sheng → Reed Organ

        // 改用獨奏小提琴近似二胡的弓弦音色
        case (0, 96, 110): return Voice(0, 40)  // Er Hu → Violin

        // 以旋律鼓近似印度鼓，無法重現指法
        case (0, 96, 114): return Voice(0, 117)  // Tablas → Melodic Tom
        default: return nil
        }
    }
}
