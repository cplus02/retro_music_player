import MidiCompat
// SPDX-License-Identifier: GPL-3.0-or-later
import Testing

@testable import MidiBackends

private func variationBlock(_ id: UInt16) -> XGEffectBlock {
  EffectMacroMapper().apply(
    .xgVariationType(msb: UInt8(id >> 8), lsb: UInt8(id & 255)), onto: .powerOnDefault
  ).0.xg.variation
}

@Test func xgVariationModulation() {
  for rate in [44100.0, 48000.0] {
    var b = variationBlock(0x4100)
    b.values[1] = 0
    b.values[2] = 64
    let dsp = XGVariation(rate)
    dsp.configure(b)
    let delay = XGEffectTable.value(2, Int(b.values[3])) * rate / 1000
    var peak = 0
    var value: Float = 0
    for i in 0...Int(delay) + 2 {
      let y = dsp.tick(i == 0 ? .init(repeating: 0.2) : .zero)
      if y.x > value {
        peak = i
        value = y.x
      }
    }
    #expect(abs(Double(peak) - delay) <= 0.51 && value > 0.09)
  }
}

@Test func xgVariationDelay() {
  for rate in [44100.0, 48000.0] {
    let dsp = XGVariation(rate)
    var b = variationBlock(0x0800)
    b.values[0] = 100
    b.values[3] = 0
    dsp.configure(b)
    _ = dsp.tick(.init(0.25, 0))
    for _ in 1..<Int(rate / 100) { _ = dsp.tick(.zero) }
    #expect(dsp.tick(.zero) == XGFrame(0, 0.25))
    dsp.configure(variationBlock(0x4000))
    for _ in 0..<128 { _ = dsp.tick(.zero) }
    #expect(dsp.tick(.init(0.3, 0.2)) == XGFrame(0.3, 0.2))
    dsp.configure(b)
    for _ in 0..<128 { _ = dsp.tick(.zero) }
    var clean = true
    for _ in 0..<10000 { clean = clean && dsp.tick(.zero) == .zero }
    #expect(clean)
    dsp.configure(variationBlock(0))
    #expect(dsp.tick(.init(repeating: 1)) == .zero)
  }
}

@Test func xgVariationDrive() {
  let dsp = XGVariation(48000)
  dsp.configure(variationBlock(0x4900))
  var peak: Float = 0
  for _ in 0..<4096 { peak = max(peak, abs(dsp.tick(.init(repeating: 0.1)).x)) }
  #expect(peak > 0.01 && abs(dsp.tick(.init(repeating: 0.1)).x) < 0.001)
}

@Test func xgVariationDynamics() {
  let dsp = XGVariation(44100)
  dsp.configure(variationBlock(0x5400))
  #expect(dsp.tick(.init(repeating: 0.0001)) == .zero)
  for _ in 0..<1024 { _ = dsp.tick(.init(repeating: 0.1)) }
  #expect(dsp.tick(.init(repeating: 0.1)).x > 0.03)
}

@Test func xgVariationComposite() {
  let dsp = XGVariation(48000)
  var b = variationBlock(0x6001)
  b.values[0] = 100
  b.values[2] = 127
  dsp.configure(b)
  var onset = 0
  for i in 0..<700 {
    let y = dsp.tick(.init(repeating: 0.1))
    if abs(y.x) > 0.001 {
      onset = i
      break
    }
  }
  #expect((480...540).contains(onset))
}

@Test func xgVariationMatrix() {
  let dsp = XGVariation(44100)
  var count = 0
  for msb: UInt16 in 1...127 {
    for lsb: UInt16 in 0...127 {
      let id = msb << 8 | lsb
      guard id != 0x4000, XGEffectTable.hasVariationDSP(id) else { continue }
      count += 1
      var b = variationBlock(id)
      #expect(b.type == id)
      for v: UInt16 in [0, 16383] {
        dsp.reset()
        b.values = .init(repeating: v)
        dsp.configure(b)
        var ok = true
        for i in 0..<256 {
          let y = dsp.tick(.init(i % 2 == 0 ? 0.8 : -0.4, 0.1))
          ok = ok && abs(y.x) <= 1 && abs(y.y) <= 1
        }
        #expect(ok)
      }
    }
  }
  #expect(count == 116)
}

private let reflectionIDs: [UInt16] = [
  0x0100, 0x0101, 0x0200, 0x0201, 0x0202, 0x0300, 0x0301, 0x0400,
  0x1000, 0x1100, 0x1200, 0x1300, 0x0900, 0x0901, 0x0A00, 0x0B00
]

@Test func xgVariationDecay() {
  for rate in [44100.0, 48000.0] {
    var b = variationBlock(0x0100)
    b.values[0] = 0
    b.values[12] = 127
    b.values[13] = 10
    let dsp = XGVariation(rate)
    dsp.configure(b)
    let end = Int(rate * XGEffectTable.value(4, 0))
    var early = 0.0, late = 0.0
    for i in 0..<(end + Int(rate / 10)) {
      let y = dsp.tick(.init(repeating: i == 0 ? 0.2 : 0))
      let power = Double(y.x * y.x + y.y * y.y)
      if i < Int(rate / 10) { early += power }
      if i >= end { late += power }
    }
    #expect(early > 0 && late > early * 1e-8 && late < early * 1e-4)
  }
}

@Test func xgVariationReflections() {
  for rate in [44100.0, 48000.0] {
    let dsp = XGVariation(rate)
    for id in reflectionIDs.suffix(4) {
      var b = variationBlock(id)
      b.values[5] = 0
      b.values[6] = 60
      dsp.configure(b)
      var taps: [Float] = []
      for i in 0..<Int(rate / 2) {
        let y = dsp.tick(.init(repeating: i == 0 ? 0.1 : 0))
        if y != .zero { taps.append(y.x + y.y) }
      }
      #expect(taps.count == 8 * (1 + Int(b.values[11])))
      #expect(((taps.first ?? 0) < (taps.last ?? 0)) == (id == 0x0B00))
    }
  }
}

@Test func xgVariationRoomMatrix() {
  let dsp = XGVariation(44100)
  for id in reflectionIDs {
    dsp.configure(variationBlock(id))
    var peak: Float = 0
    var ok = true
    for i in 0..<12000 {
      let y = dsp.tick(.init(repeating: i == 0 ? 0.1 : 0))
      ok = ok && y.x.isFinite && y.y.isFinite
      peak = max(peak, abs(y.x), abs(y.y))
    }
    #expect(ok && peak > 0 && peak <= 1)
  }
}

@Test func variationInsertPartAndConnection() {
  for rate in [44100.0, 48000.0] {
    let slot = VariationInsert(rate)
    var state = InsertionState(variation: true)
    state.part = 8
    state.parameters[9] = 127
    slot.update(state)
    func signal(_ channel: UInt8, _ input: Float = 0.25) -> [Float] {
      var l = [Float](repeating: input, count: 256)
      var r = l
      slot.render(channel: channel, left: &l, right: &r, count: 256)
      return l
    }
    #expect(signal(7).allSatisfy { $0 == 0.25 })
    let wet = signal(8)
    #expect(wet.first == 0.25 && wet.last == 0)
    state.enabled = false
    slot.update(state)
    let dry = signal(8)
    #expect(dry.first == 0 && dry.last == 0.25)
    state.enabled = true
    state.part = 7
    slot.update(state)
    for _ in 0..<100 {
      #expect(signal(7, 0).allSatisfy { $0 == 0 })
    }
    state.parameters[9] = 1
    slot.update(state)
    #expect(signal(7).allSatisfy { $0 == 0.25 })
  }
}
