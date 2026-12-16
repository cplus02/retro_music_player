// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import MidiCompat

/// Stereo wet processing. Delay storage belongs to the mutually exclusive delay family.
struct XGExtended {
  private var family: UInt16 = 0, variant: UInt16 = 0
  private var p = SIMD16<Float>.zero
  private var rate: Float = 48000
  private var step: Float = 0, horn: Float = 0, phase: Float = 0, second: Float = 0
  private var gain: Float = 1, feedback: Float = 0, envelope: Float = 0
  private var low = XGFrame.zero, mid = XGFrame.zero, held = XGFrame.zero
  private var memory = XGFrame.zero
  private var taps = XGFrame.zero, pitch = XGFrame.zero
  private var counter = 0
  private var stages = InlineArray<12, XGFrame>(repeating: .zero)

  func tone() -> SIMD32<UInt8> {
    var bands = XGEffectTable.eq(0)
    func value(_ n: Int) -> UInt8 { UInt8(clamping: Int(p[n])) }
    var shelf: Int?, peak: Int?
    switch family {
    case 0x15, 0x16, 0x6D...0x72: shelf = 12
    case 0x45, 0x56, 0x58, 0x68, 0x6B, 0x6C:
      shelf = 5
      if family == 0x68 || family == 0x6B || (family == 0x45 && variant == 0) { peak = 10 }
    case 0x63: shelf = 10
    case 0x49, 0x4A:
      bands[1] = value(1)
      bands[0] = value(2)
      peak = 6
    case 0x76: peak = 6
    default: break
    }
    if let i = shelf {
      bands[1] = value(i)
      bands[0] = value(i + 1)
      bands[17] = value(i + 2)
      bands[16] = value(i + 3)
    }
    if let i = peak {
      bands[9] = value(i)
      bands[8] = value(i + 1)
      bands[10] = value(i + 2)
    }
    return bands
  }
  private var seed: UInt32 = 91237
  var active: Bool { family != 0 }

  // Quarter note at 120 BPM until a tempo clock is available on the effects bus.
  private func seconds(_ raw: Float) -> Float {
    let index = Int(raw)
    if index >= 17 { return Float(index - 13) * 0.5 }
    let base = powf(2, Float((index + 1) / 3 - 5))
    return base * (index % 3 == 0 ? 2 / 3 : index % 3 == 1 ? 1.5 : 1)
  }

  mutating func update(_ b: XGEffectBlock, rate sampleRate: Double) -> Bool {
    switch b.type {
    case 0x1500, 0x1508, 0x1600, 0x4500...0x4503, 0x4908, 0x4A08, 0x4B01, 0x4B08,
      0x5000, 0x5001, 0x5500, 0x5600...0x5603, 0x5800, 0x5D00, 0x5E00,
      0x6200...0x6203, 0x6300, 0x6301, 0x6800...0x7600:
      break
    default: return false
    }
    rate = Float(sampleRate)
    family = b.type >> 8
    variant = b.type & 255
    for i in 0..<16 { p[i] = Float(b.bounded(i, block: 4)) }
    step = Float(XGEffectTable.value(1, Int(min(127, p[0])))) / rate
    horn = step * 1.21
    feedback = (p[2] - 64) / 68
    switch family {
    case 0x15:
      taps = XGFrame(repeating: seconds(p[0]) * rate) + XGFrame(1, -1) * ((p[3] - 64) * rate / 2000)
      feedback = (p[1] - 64) / 68
    case 0x16: taps = XGFrame(seconds(p[1]), seconds(p[0])) * rate
    case 0x49, 0x4A, 0x4B: gain = p[family == 0x4B ? 3 : 4] / 127
    case 0x50:
      taps = XGFrame(repeating: rate * Float(XGEffectTable.value(7, Int(p[1]))) / 1000)
      for i in 0..<2 {
        pitch[i] = (1 - powf(2, ((p[0] - 64) + (p[2 + i] - 64) / 100) / 12)) / (rate * 0.045)
      }
      feedback = (p[4] - 64) / 68
    case 0x58: taps = XGFrame(1, 0.71) * Float(XGEffectTable.value(2, Int(p[0]))) * rate / 1000
    case 0x5E: gain = powf(2, max(2, min(16, p[1] - 48)))
    case 0x62:
      taps = XGFrame(p[5], p[6]) * (rate / 10000)
      feedback = (p[8] - 64) / 68
      gain = p[4] / 100
    case 0x63:
      let speed = variant == 0 ? 0 : 2
      step = Float(XGEffectTable.value(1, Int(p[speed]))) / rate
      horn = Float(XGEffectTable.value(1, Int(p[speed + 1]))) / rate
    case 0x68: feedback = (p[4] - 100) / 105
    case 0x6B, 0x6C:
      step = 1 / (seconds(p[0]) * rate)
      if family == 0x6C { feedback = (p[3] - 64) / 68 }
      else { taps = XGFrame(repeating: Float(XGEffectTable.value(2, Int(p[3])))) }
    case 0x71:
      step = (max(0, 1001 * powf(5, (p[0] - 98) / 29) - 1) + p[1]) / rate
      horn = Float(XGEffectTable.value(1, Int(p[4]))) / rate
    case 0x72: step = 1 / (rate * seconds(5 + 3 * floorf((p[0] - 5) / 3)))
    case 0x74:
      step = 2 / rate
      gain = Float(1 << Int(p[3]))
    case 0x75: step = Float(XGEffectTable.value(1, Int(p[3]))) / rate
    case 0x76: step = (0.5 + p[2] / 6) / rate
    default: break
    }
    feedback = max(-0.96, min(0.96, feedback))
    return true
  }

  private func saturate(_ x: XGFrame, _ drive: Float) -> XGFrame {
    let y = x * (1 + drive * 0.14)
    return XGFrame(tanhf(y.x), tanhf(y.y))
  }

  mutating func tick(_ x: XGFrame, _ d: XGDelay) -> XGFrame {
    let angle = 2 * Float.pi
    phase += step
    phase -= floorf(phase)
    second += horn
    second -= floorf(second)
    let wave = sinf(angle * phase)
    let pan = XGFrame(1, -1)
    let unity = XGFrame(repeating: 1)
    let level = max(abs(x.x), abs(x.y))
    envelope += (level - envelope) * (level > envelope ? 0.02 : 0.0006)
    low += (x - low) * (1300 / rate)
    mid += (x - mid) * min(1, 14000 / rate)
    let dynamic = min(1, envelope * p[0] / 20)
    var time = taps
    var source = x
    switch family {
    case 0x15, 0x16:
      let y = XGFrame(d.left.read(time.x), d.right.read(time.y))
      let echo = family == 0x16 ? XGFrame(y.y, y.x) : y
      memory += (echo - memory) * max(0.02, p[family == 0x16 ? 4 : 2] / 10)
      if family == 0x16 {
        if p[3] == 1 { source.y = 0 }
        if p[3] == 2 { source.x = 0 }
        source = XGFrame(source.y, source.x)
      }
      source += memory * feedback
      d.left.push(source.x)
      d.right.push(source.y)
      return y
    case 0x45, 0x56, 0x63:
      let depth = family == 0x45 ? p[1] / 128 : 0.65
      let a = family == 0x63 ? 6 : 1
      var bass = low
      var treble = x - low
      if family != 0x45 {
        bass = saturate(bass, p[a]) * ((128 - p[a + 2]) / 64)
        treble = saturate(treble, p[a + 1]) * (p[a + 2] / 64)
      }
      if variant != 0 && family != 0x63 {
        let drive = p[13] * (variant == 2 ? 0.45 : 1)
        bass = saturate(bass, drive) * (p[15] / 64)
        treble = saturate(variant == 3 ? mid - low : treble, drive) * (p[15] / 64)
      }
      return bass * (unity + pan * (wave * depth)) + treble
        * (unity + pan * (sinf(second * angle) * depth))
    case 0x49, 0x4A, 0x4B:
      let shaped = family == 0x4B ? mid + (x - mid) / (1 + p[1]) : x
      return saturate(shaped, p[0] * (family == 0x4A ? 0.45 : 1)) * gain
    case 0x50:
      var y = XGFrame.zero
      for i in 0..<2 {
        held[i] += pitch[i]
        held[i] -= floorf(held[i])
        let a = held[i]
        let b = a < 0.5 ? a + 0.5 : a - 0.5
        let line = i == 0 ? d.left : d.right
        let offset = 1 + taps[i]
        let first = line.read(offset + a * rate * 0.045)
        let weight = abs(a * 2 - 1)
        y[i] = first + (line.read(offset + b * rate * 0.045) - first) * weight
        line.push(x[i] + y[i] * feedback)
      }
      return y
    case 0x55:
      let side = (x.x - x.y) * 0.5
      return low * (p[10] / 26) + pan * side + (x - mid) * (p[11] / 26)
    case 0x58:
      d.left.push(x.x)
      d.right.push(x.y)
      return XGFrame(d.right.read(time.y), d.left.read(time.x) * (p[1] == 0 ? 1 : -1))
    case 0x5D:
      let center = (300 + p[0] * 120) / rate
      let a = 2 * sinf(Float.pi * min(0.15, center))
      memory += held * a
      held += (saturate(x, p[2]) - memory - held * 0.2) * a
      return held * (p[3] / 127)
    case 0x5E:
      if counter == 0 {
        held = XGFrame(roundf(x.x * gain), roundf(x.y * gain)) / gain
        counter = Int(p[0])
      } else {
        counter -= 1
      }
      return held
    case 0x62:
      source = saturate(mid + (x - mid) * (p[3] / 6), p[0]) * gain
      if variant >= 2 { source = saturate(mid + (x - mid) * (p[3] / 6), p[0] * 0.55) * gain }
      if variant & 1 == 0 { return source }
    case 0x69, 0x73:
      if family == 0x73 && p[0] == 0 { return x }
      var y = XGFrame.zero
      for i in 0..<3 {
        let band = i == 0 ? low : i == 1 ? mid - low : x - mid
        var g = p[i + (family == 0x69 ? 2 : 1)] / 64
        if family == 0x69 {
          heldBand(i, band)
          g /= max(1, levels[i] * (1 + p[0]) * 64 / max(1, p[1]))
        } else if p[i + 4] != 0 {
          g = 0
        }
        y += band * g
      }
      return y
    case 0x68, 0x6B, 0x6E, 0x74:
      let depth = family == 0x6E ? dynamic : (1 + wave) * p[family == 0x74 ? 0 : 1] / 128
      let base = family == 0x6E || family == 0x74 ? p[1] : p[3]
      let ms = family == 0x6B ? taps.x : base * 0.1 + 0.1
      time = (unity * ms + XGFrame(4, 3) * depth) * (rate / 1000)
    case 0x6C, 0x6F:
      let control = family == 0x6F ? dynamic : (1 + wave) * p[1] / 255
      let a = max(-0.92, min(0.92, 0.9 - control * 1.6 - (family == 0x6C ? (p[2] - 64) / 100 : 0)))
      var u = x + memory * feedback
      for i in 0..<min(12, Int(p[10])) {
        let y = stages[i] - u * a
        stages[i] = u + y * a
        u = y
      }
      memory = u
      return u
    case 0x6D:
      let cutoff = min(0.85, 0.005 + envelope * p[1] / 35 + p[2] / 255)
      let high = (x - memory - held * (1.6 - p[3] / 96)) / (1 + cutoff)
      held += high * cutoff
      memory += held * cutoff
      switch Int(p[0]) {
      case 3: return high
      case 4: return held
      case 5: return high + memory
      default:
        var u = memory
        for i in 0..<Int(p[0]) {
          stages[i] += (u - stages[i]) * cutoff
          u = stages[i]
        }
        return u
      }
    case 0x70, 0x71:
      if family == 0x70 {
        step = (p[8] * 2 + (p[6] == 0 ? dynamic : 1 - dynamic) * 2400) / rate
      } else {
        let modulation = p[2] == 0 ? 1 - 4 * abs(second - 0.5) : (second < 0.5 ? 1 : -1)
        phase += step * modulation * p[3] / 127
      }
      return x * wave
    case 0x72:
      let gate = min(1, max(0, (p[1] / 100 - phase) * 80))
      return x * gate * (unity + pan * (wave * p[4] / 128))
    case 0x75:
      seed = seed &* 1_664_525 &+ 1_013_904_223
      let noise = Float(seed) / Float(UInt32.max) - 0.5
      let click: Float = seed >> 20 < UInt32(p[0]) ? p[1] / 127 : 0
      return x * (p[10] / 127) * (unity + unity * (wave * p[4] / 4000)) + unity * (envelope * (noise * p[8] / 127 + click))
    case 0x76:
      time = unity * (rate * (p[1] / 10000 + 0.0003 * p[3] * (1 + wave)))
      source *= p[0] / 100
    default: return x
    }
    let y = XGFrame(d.left.read(time.x), d.right.read(time.y))
    source += y * feedback
    d.left.push(source.x)
    d.right.push(source.y)
    if family == 0x62 { return source + y * (p[10] / 127 - feedback) }
    if family == 0x74 {
      if counter == 0 {
        held = y
        counter = Int(gain)
      }
      counter -= 1
      return x + ((p[5] == 0 ? held : -held) - x) * (p[4] / 127)
    }
    return y
  }

  private var levels = SIMD4<Float>.zero
  private mutating func heldBand(_ i: Int, _ x: XGFrame) {
    let peak = max(abs(x.x), abs(x.y))
    levels[i] += (peak - levels[i]) * (peak > levels[i] ? 0.04 : 0.001)
  }
}
