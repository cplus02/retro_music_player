// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import MidiAudio
import MidiCompat
import MidiEngineCore

// Stereo-linked detector. Smooth gain rather than the audio. The short peak
// hold bridges zero crossings without a second threshold.
private struct XGDynamics {
  var threshold: Float = 1, exponent: Float = 0, output: Float = 1
  var attack: Float = 0, release: Float = 0, gain: Float = 1
  var gate = false
  var held: Float = 0
  var remaining = 0, hold = 0

  mutating func reset() {
    gain = gate ? 0 : 1
    held = 0
    remaining = 0
  }

  mutating func update(_ b: XGEffectBlock, start: Int, rate: Double) {
    func p(_ i: Int) -> Int { b.bounded(start + i, block: 4) }
    gate = b.type == 0x5400
    threshold = pow(10, Float(p(2) - 127) / 20)
    exponent = gate ? 0 : Float(1 / XGEffectTable.value(10, p(3)) - 1)
    output = start == 0 ? Float(p(gate ? 3 : 4)) / 127 : 1
    hold = Int(rate * 0.005)
    attack = Float(1 - exp(-1000 / (rate * XGEffectTable.value(8, p(0)))))
    release = Float(1 - exp(-1000 / (rate * XGEffectTable.value(9, p(1)))))
  }

  mutating func tick(_ x: XGFrame) -> XGFrame {
    let peak = max(abs(x.x), abs(x.y))
    if peak >= held || remaining == 0 {
      held = peak
      remaining = hold
    } else {
      remaining -= 1
    }
    let target: Float
    if gate {
      target = held >= threshold ? 1 : 0
    } else {
      target = held > threshold ? pow(held / threshold, exponent) : 1
    }
    gain += (target - gain) * ((target > gain) == gate ? attack : release)
    return x * (output * gain)
  }
}

// Topology-preserving state variable bandpass. The sweep in octaves and
// envelope sensitivity are approximations. Prewarp follows the moving cutoff.
private struct XGWah {
  var phase: Double = 0, step: Double = 0, release: Double = 0, attack: Double = 0
  var envelope: Double = 0, depth: Double = 0, base: Double = 0, damping: Double = 1
  var auto = false
  var first = SIMD2<Double>.zero, second = SIMD2<Double>.zero

  mutating func reset() {
    phase = 0
    envelope = 0
    first = .zero
    second = .zero
  }

  mutating func update(_ b: XGEffectBlock, rate: Double) {
    let start = b.type >> 8 == 0x61 ? 10 : 0
    func p(_ i: Int) -> Int { b.bounded(i, block: 4) }
    auto = b.type >> 8 == 0x4e
    step = XGEffectTable.value(1, p(0)) / rate
    let r = start == 10 ? p(13) : p(15)
    release = 1 - exp(-1000 / (rate * XGEffectTable.value(9, r == 0 ? 10 : r - 52)))
    attack = 1 - exp(-500 / rate)
    depth = Double(p(auto ? 1 : start)) / 127
    base = 120 * exp2(Double(p(auto ? 2 : start + 1)) / 26) / rate
    damping = 10 / Double(max(10, p(auto ? 3 : start + 2)))
  }

  mutating func tick(_ x: XGFrame) -> XGFrame {
    let sweep: Double
    if auto {
      phase += step
      phase -= floor(phase)
      sweep = depth * sin(2 * .pi * phase) * 2
    } else {
      let peak = Double(max(abs(x.x), abs(x.y)))
      envelope += (peak - envelope) * (peak > envelope ? attack : release)
      sweep = min(1, envelope * depth * 12) * 4
    }
    let g = tan(.pi * min(0.42, base * exp2(sweep)))
    let band = (first + (SIMD2<Double>(x) - second) * g) / (1 + g * (g + damping))
    first = 2 * band - first
    second += 2 * g * band
    return XGFrame(band * sqrt(damping))
  }
}

/// Finite reflection train. Only the feedback path extends beyond the last tap.
private final class EarlyField {
  let rate: Double
  let history: History
  var times = SIMD32<Int32>.zero, levels = SIMD32<Float>.zero
  var count = 0, period = 1
  var feedback: Float = 0, damping: Float = 0, memory: Float = 0
  var hp = BiquadCoefficients.identity, lp = BiquadCoefficients.identity
  var h = FilterMemory(), l = FilterMemory()

  init(_ rate: Double) {
    self.rate = rate
    history = History(rate * 0.76)  // 200 ms initial delay + 7 × 80 ms gate span
  }

  func reset() {
    history.reset()
    memory = 0
    h = FilterMemory()
    l = FilterMemory()
  }

  func update(_ b: XGEffectBlock) {
    func p(_ i: Int) -> Int { b.bounded(i, block: 4) }
    let gate = b.type != 0x0900 && b.type != 0x0901
    let shape = p(0)
    let rise = gate ? b.type == 0x0b00 : shape == 3
    let size = XGEffectTable.value(6, p(1))
    let start = XGEffectTable.value(5, p(3)) * 0.001
    let span = size * (gate ? 0.08 : (shape == 1 ? 0.055 : 0.032))
    count = 8 + 8 * p(11)
    feedback = Float(p(4) - 64) / 68
    damping = Float(10 - p(12)) * 0.09
    hp =
      p(5) == 0
      ? .identity
      : Biquad.highpass(frequency: XGEffectTable.value(3, p(5)), q: 0.707, sampleRate: rate)
    lp =
      p(6) == 60
      ? .identity
      : Biquad.lowpass(frequency: XGEffectTable.value(3, p(6)), q: 0.707, sampleRate: rate)
    // Stratified jitter preserves order and endpoints. Alternating arrivals
    // give the two channels distinct times without polarity inversion.
    let slope = 0.6 + Double(10 - p(10)) * 0.26
    var energy = 0.0
    for i in 0..<count {
      let jitter = sin(Double(i * 31 + shape * 19) * 1.73)
      let offset = i == 0 || i == count - 1 ? 0 : jitter * Double(p(2)) * 0.044
      let t = (Double(i) + offset) / Double(count - 1)
      var u = t
      if gate {
        if shape == 1 { u = t * t }
      } else {
        switch shape {
        case 0: u = t * (0.5 + 0.5 * t)
        case 2: u = t + 0.08 * sin(t * 10) * (1 - t)
        case 4: u = sqrt(t)
        case 5: u = t * t
        default: break
        }
      }
      times[i] = max(1, Int32(((start + span * u) * rate).rounded()))
      let gain = exp(-slope * (rise ? 1 - u : u))
      levels[i] = Float(gain)
      energy += gain * gain
    }
    levels *= Float(sqrt(2 / energy))
    period = Int(times[count - 1])
  }

  func tick(_ input: Float) -> XGFrame {
    var y = XGFrame.zero
    for i in 0..<count {
      y[i & 1] += history.tap(Int(times[i])) * levels[i]
    }
    let x = Float(l.tick(h.tick(Double(input), hp), lp)) + feedback * history.tap(period)
    memory = x + damping * (memory - x)
    history.push(memory)
    return y
  }
}

/// Wet processor. The caller supplies the input and owns routing, gain and dry mix.
final class XGVariation {
  private let rate: Double
  private let room: XGRoom, field: EarlyField
  private let modulation: XGModulator, delay: XGDelay
  private var extra = XGExtended()
  private var beat: Float = 0.5
  func setEffectBeat(_ seconds: Float) {
    beat = seconds
    extra.setBeat(seconds)
  }
  private let drive = DriveInsert(highRejection: true)
  private var eq = Equalizer(), high = StereoBand(), low = StereoBand()
  private var dynamics = XGDynamics(), wah = XGWah()
  private var id: UInt16 = 0
  private var mix: Float = 0
  private var compress = false, sweep = false, distort = false, mono = false
  private var last = XGFrame.zero, transition = XGFrame.zero
  private var fade: Float = 0
  private let decrement: Float

  init(_ rate: Double) {
    self.rate = rate
    decrement = Float(1 / max(1, rate * 0.002))
    field = EarlyField(rate)
    room = XGRoom(rate)
    modulation = XGModulator(rate)
    delay = XGDelay(rate)
    drive.configure(InsertionState(), sampleRate: rate)
  }

  func reset() {
    extra = XGExtended()
    extra.setBeat(beat)
    switch id >> 8 {
    case 1...4, 16...19: room.reset()
    case 9...11: field.reset()
    default: break
    }
    modulation.reset()
    delay.reset()
    drive.reset()
    dynamics.reset()
    wah.reset()
    eq.reset()
    high.left = FilterMemory()
    high.right = FilterMemory()
    low.left = FilterMemory()
    low.right = FilterMemory()
    fade = 0
    last = .zero
  }

  func update(_ b: XGEffectBlock, system: Bool) {
    configure(system ? b : nil)
  }

  func configure(_ block: XGEffectBlock?) {
    let next = block?.type ?? 0
    let changed = next != id
    if changed {
      transition = last
      reset()
      if id != 0 && next != 0 && transition != .zero { fade = 1 }
      id = next
    }
    guard let b = block, XGEffectTable.hasVariationDSP(id) else {
      id = 0
      return
    }
    let family = id >> 8
    if extra.update(b, rate: rate) {
      eq.update(extra.tone(), rate: rate)
      return
    }
    func p(_ i: Int) -> Int { b.bounded(i, block: 4) }
    func hz(_ i: Int) -> Double { XGEffectTable.value(3, p(i)) }
    func samples(_ i: Int) -> Int { Int((Double(p(i)) * rate / 10000).rounded()) }
    compress = family == 0x53 || family == 0x54 || family == 0x60 || id == 0x4901
    sweep = family == 0x4e || family == 0x52 || family == 0x61
    mono = family == 0x4c && p(14) == 0
    distort = false
    mix = 0
    if compress {
      dynamics.update(b, start: id == 0x4901 ? 11 : family == 0x60 ? 10 : 0, rate: rate)
      if changed { dynamics.reset() }
    }
    if sweep { wah.update(b, rate: rate) }
    var bands = XGEffectTable.eq(0)
    var d = InsertionState()
    d.parameters[2] = 64
    d.parameters[7] = 64
    d.parameters[3] = 60
    d.parameters[4] = 96
    switch family {
    case 1...4, 16...19: room.update(b)
    case 9...11: field.update(b)
    case 5...8: delay.update(b, system: true)
    case 0x14:
      let time = Int((XGEffectTable.value(7, p(0)) * rate / 1000).rounded())
      delay.configurePair(left: time, right: time, repeatTime: time, feedback: p(1))
      high.set(
        p(2) == 0 ? .identity : Biquad.highpass(frequency: hz(2), q: 0.707, sampleRate: rate))
      low.set(p(3) == 60 ? .identity : Biquad.lowpass(frequency: hz(3), q: 0.707, sampleRate: rate))
    case 0x41...0x48, 0x57: modulation.update(b, block: 4)
    case 0x49, 0x4a:
      distort = true
      d.type = id
      for i in 0...10 where i != 9 { d.parameters[i] = UInt16(p(i)) }
    case 0x4b:
      distort = true
      d.parameters[0] = UInt16(p(0))
      d.parameters[3] = UInt16(p(2))
      d.parameters[4] = UInt16(p(3))
      d.parameters[10] = UInt16(p(10))
      // Cabinet voicings using the drive's existing tone stack.
      switch p(1) {
      case 1:
        d.parameters[2] = 70
        d.parameters[7] = 61
      case 2:
        d.parameters[2] = 61
        d.parameters[7] = 69
      case 3:
        d.type = 0x4a00
        d.parameters[2] = 67
        d.parameters[7] = 66
      default: break
      }
    case 0x4c:
      bands[0] = UInt8(p(0))
      bands[1] = UInt8(p(5))
      bands[8] = UInt8(p(2))
      bands[9] = UInt8(p(1))
      bands[10] = UInt8(p(3))
      bands[16] = UInt8(p(4))
      bands[17] = UInt8(p(6))
    case 0x4d, 0x4e, 0x52:
      let start = family == 0x4d ? 0 : 5
      bands[0] = UInt8(p(start + 1))
      bands[1] = UInt8(p(start))
      bands[16] = UInt8(p(start + 3))
      bands[17] = UInt8(p(start + 2))
      if sweep {
        distort = id == 0x5208 || id & 3 != 0 || p(10) > 0
        if id & 3 == 2 { d.type = 0x4a00 }
        d.parameters[0] = UInt16(p(10))
        if id == 0x5208 || id == 0x5202 || family == 0x4e && id != 0x4e00 {
          d.parameters[2] = UInt16(p(11))
          d.parameters[7] = UInt16(p(12))
          d.parameters[3] = UInt16(p(13))
          d.parameters[4] = UInt16(p(14))
        }
      }
    case 0x51:
      high.set(Biquad.highpass(frequency: hz(0), q: 0.707, sampleRate: rate))
      distort = true
      d.parameters[0] = UInt16(p(1))
      mix = Float(p(2)) / 127
    case 0x5f...0x61:
      let k = family == 0x5f ? 2 : 0
      delay.configurePair(
        left: samples(0), right: samples(k / 2), repeatTime: samples(k), feedback: p(k + 1))
      mix = Float(p(k + 2)) / 127
      distort = true
      if id & 1 != 0 { d.type = 0x4a00 }
      d.parameters[0] = UInt16(p(k + 3))
      d.parameters[4] = UInt16(p(k + 4))
      d.parameters[2] = UInt16(p(k + 5))
      d.parameters[7] = UInt16(p(k + 6))
    default: break
    }
    eq.update(bands, rate: rate)
    if distort { drive.configure(d, sampleRate: rate) }
  }

  func tick(_ input: XGFrame) -> XGFrame {
    let family = id >> 8
    var y: XGFrame
    if extra.active {
      y = eq.tick(extra.tick(input, delay))
    } else {
      switch family {
      case 0: return .zero
      case 0x40: y = input
      case 1...4, 16...19: y = room.tick((input.x + input.y) * 0.5)
      case 9...11: y = field.tick((input.x + input.y) * 0.5)
      case 5...8: y = delay.tick(input)
      case 0x14:
        y = delay.tick(low.tick(high.tick(.init(repeating: (input.x + input.y) * 0.5))))
      case 0x41...0x48, 0x57: y = modulation.tick(input)
      default:
        y = mono ? .init(repeating: (input.x + input.y) * 0.5) : input
        if compress { y = dynamics.tick(y) }
        if sweep { y = wah.tick(y) }
        y = eq.tick(y)
        if family == 0x51 { y = high.tick(y) }
        if distort {
          var l = y.x
          var r = y.y
          drive.process(&l, &r, count: 1)
          y = XGFrame(l, r)
        }
        if family == 0x51 { y = input + y * mix }
        if family >= 0x5f { y += (delay.tick(y) - y) * mix }
      }
    }
    if fade > 0 {
      y += (transition - y) * fade
      fade -= decrement
    }
    // Guard the return against extreme EQ boosts and resonant feedback.
    if family != 0x40 {
      for i in 0..<2 where abs(y[i]) > 0.9 {
        let excess = abs(y[i]) - 0.9
        y[i] = copysign(0.9 + excess / (1 + 10 * excess), y[i])
      }
    }
    last = y
    return y
  }
}

/// One preallocated processor per port. Ramp the change relative to dry
/// over 2 ms without feeding the previous part into the new delay lines.
final class VariationInsert {
  func setEffectBeat(_ seconds: Float) { dsp.setEffectBeat(seconds) }
  private let dsp: XGVariation
  private let step: Float
  private var part: UInt8 = 127
  private var model: UInt16 = 0
  private var wet: Float = 1
  private var amount: Float = 0
  private var lastDelta = XGFrame.zero
  private var releasePart: UInt8 = 127
  private var release = XGFrame.zero
  private var remaining: Float = 0

  init(_ rate: Double) {
    dsp = XGVariation(rate)
    step = Float(500 / rate)
  }

  func reset() {
    dsp.configure(nil)
    part = 127
    releasePart = 127
    lastDelta = .zero
    amount = 0
  }

  func update(_ state: InsertionState) {
    let active =
      state.enabled && state.part < 16 && state.type != 0 && state.type != 0x4000
      && XGEffectTable.hasVariationDSP(state.type)
    let target: UInt8 = active ? state.part : 127
    if target != part || model != state.type {
      if part < 16 && lastDelta != .zero {
        releasePart = part
        release = lastDelta
        remaining = 1
      }
      lastDelta = .zero
      amount = 0
      dsp.configure(nil)
      part = target
      model = state.type
    }
    guard active else { return }
    let block = XGEffectBlock(variation: state)
    wet =
      XGEffectTable.parameter(model, index: 9, block: 4)?.dryWet == true
      ? Float(block.bounded(9, block: 4) - 1) / 126 : 1
    dsp.configure(block)
  }

  func render(
    channel: UInt8, left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>,
    count: Int
  ) {
    guard channel == part || channel == releasePart else { return }
    for i in 0..<count {
      let dry = XGFrame(left[i], right[i])
      var delta = XGFrame.zero
      if channel == part {
        delta = (dsp.tick(dry) - dry) * (wet * amount)
        amount = min(1, amount + step)
        lastDelta = delta
      }
      if channel == releasePart {
        delta += release * remaining
        remaining -= step
        if remaining <= 0 { releasePart = 127 }
      }
      let y = dry + delta
      left[i] = y.x
      right[i] = y.y
    }
  }
}
