// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import MidiCompat

/// MU1000/2000 Data List pp. 77, 100–101. Parameter numbers are one-based:
/// 1...10 are MSB/LSB pairs even for effects with a range of only 0...127.
struct XGVariationPatch {
    let params: XGEffectParameters
    var type: Int { value(0x40, 5) }
    var lsb: Int { value(0x41, 0) }

    // Only the Variation programs listed on p. 59; an unknown LSB must not
    // accidentally select a different voicing, drive, or insert chain.
    var validVariant: Bool {
        if lsb == 0 { return true }
        switch type {
        case 0x01: return lsb == 1 || lsb == 6 || lsb == 7
        case 0x02: return lsb <= 2 || (5...7).contains(lsb)
        case 0x03, 0x09: return lsb == 1
        case 0x04: return lsb == 7
        case 0x14: return lsb <= 2
        case 0x41: return lsb <= 8
        case 0x42: return lsb <= 2 || lsb == 8
        case 0x43: return lsb == 1 || lsb == 7 || lsb == 8
        case 0x48...0x4B, 0x52: return lsb == 8
        default: return false
        }
    }

    func value(_ address: Int, _ fallback: Int) -> Int {
        let v = params[address]
        return v < 128 ? Int(v) : fallback
    }

    subscript(_ number: Int, _ fallback: Int) -> Int {
        if number > 10 { return value(0x70 + number - 11, fallback) }
        let address = 0x40 + 2 * number
        return (value(address, fallback >> 7) << 7) | value(address + 1, fallback & 127)
    }

    func byte(_ number: Int, _ fallback: Int) -> Int { min(127, self[number, fallback]) }

    // Table #1: the LFO step doubles at the top of each range.
    func frequency(default code: Int) -> Double {
        let n = byte(1, code)
        let ticks: Int = switch n {
        case ...64: n
        case ...76: 64 + (n - 64) * 2
        case ...88: 88 + (n - 76) * 4
        case ...101: 136 + (n - 88) * 8
        case ...113: 240 + (n - 101) * 16
        case ...125: 432 + (n - 113) * 32
        default: 816 + (n - 125) * 64
        }
        return Double(ticks) * 44_100 / 1_048_576
    }
}

/// Reuse the insertion filters with XG's own frequency, gain and Q scales.
struct XGVariationTone {
    private var low = GSFirstOrder(), high = GSFirstOrder(), mid = GSSection()

    mutating func set(_ p: XGVariationPatch, rate: Double) {
        func warp(_ number: Int, _ fallback: Int) -> Double {
            let hz: InlineArray<61, Double> = [
                20,22,25,28,32,36,40,45,50,56,63,70,80,90,100,110,125,140,160,180,200,
                225,250,280,315,355,400,450,500,560,630,700,800,900,1000,1100,1200,1400,
                1600,1800,2000,2200,2500,2800,3200,3600,4000,4500,5000,5600,6300,7000,
                8000,9000,10000,11000,12000,14000,16000,18000,20000,
            ]
            return tan(.pi * min(hz[min(60, p.byte(number, fallback))], rate * 0.49) / rate)
        }
        func gain(_ number: Int) -> Double { Double(min(76, max(52, p.byte(number, 64))) - 64) }
        func peak(_ number: Int) {
            let w = warp(number, 34), q = Double(min(120, max(10, p.byte(number + 2, 10)))) / 10
            let scale = pow(10, gain(number + 1) / 40)
            mid.poleZero(w, q * scale, w, q / scale)
        }
        func shelves(_ number: Int) {
            low.lowShelf(warp(number, 28), dB: gain(number + 1))
            high.highShelf(warp(number + 2, 46), dB: gain(number + 3))
        }
        switch p.type {
        case 0x05...0x08: shelves(13)
        case 0x01...0x04, 0x09...0x0B, 0x10...0x14:
            let hp = p.type == 0x14 ? 3 : (p.type >= 9 && p.type <= 11 ? 6 : 4)
            if p.byte(hp, 0) == 0 { low.bypass() } else { low.highPass(warp(hp, 0)) }
            if p.byte(hp + 1, 60) >= 60 { high.bypass() } else { high.lowPass(warp(hp + 1, 60)) }
        case 0x49...0x4B:
            let cutoff = p.type == 0x4B ? 3 : 4
            if p.type != 0x4B { low.lowShelf(warp(2, 20), dB: gain(3)); peak(7) }
            if p.byte(cutoff, 60) >= 60 { high.bypass() } else { high.lowPass(warp(cutoff, 60)) }
        case 0x4C:
            low.lowShelf(warp(6, 20), dB: gain(1)); peak(2)
            high.highShelf(warp(7, 46), dB: gain(5))
        case 0x4D: shelves(1)
        default:
            shelves(6)
            if (0x41...0x47).contains(p.type) { peak(11) }
        }
    }

    mutating func process(_ x: Double) -> Double { high.process(mid.process(low.process(x))) }
}
