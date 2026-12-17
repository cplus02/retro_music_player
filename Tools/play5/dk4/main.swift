import Foundation
import MidiEngineCore

for path in CommandLine.arguments.dropFirst() {
  let url = URL(fileURLWithPath: path)
  let name = url.lastPathComponent
  let data = try Data(contentsOf: url)
  guard let s = DK4.parse(Array(data)) else { throw CocoaError(.fileReadCorruptFile) }
  var budget = MemoryBudget(limit: 100 << 20)
  let file = try DK4.convert(data, budget: &budget).file
  print(
    "song", name, file.tracks[0].endTick,
    s.segments.prefix(6).map { String($0.expandedTicks) }.joined(separator: " "),
    s.unknownOpcodeCounts.count)
  for e in file.tracks[0].events where e.data1 == 81 {
    if case .inlineValue(let v, _) = e.payload { print("tempo", name, e.tick, v) }
  }
  var d = DK4ChipDriver()
  var tick: UInt32 = 0
  d.sink = { print(name, tick, $0, $1) }
  d.loadVoices(fm: s.fmVoices)
  var lo = Array(repeating: 0, count: 6)
  var tie = Array(repeating: false, count: 6)
  for e in file.tracks.dropFirst().flatMap({ $0.events }).sorted(by: { $0.tick < $1.tick }) {
    tick = e.tick
    let c = Int(e.channel)
    let a = e.data1
    let b = e.data2
    switch e.kind {
    case .programChange: d.programChange(c, a)
    case .noteOn:
      d.noteOn(c, key: a, velocity: b, legato: tie[c])
      tie[c] = false
    case .noteOff: d.noteOff(c, key: a)
    case .controlChange:
      switch a {
      case DK4.CC.level: d.setLevel(c, Int(b))
      case DK4.CC.tie: tie[c] = b != 0
      case DK4.CC.detuneLo: lo[c] = Int(b)
      case DK4.CC.detuneHi: d.setDetune(c, Int16(Int(b) * 128 + lo[c] - 8192))
      case DK4.CC.vibrato: d.setVibrato(c, mode: b)
      case DK4.CC.ssgEnvelopeOff: d.setSSGEnvelopeOff(c, b != 0)
      case DK4.CC.ssgMixer: d.setMixer(c, bits: b)
      case DK4.CC.ssgNoise: d.setNoisePeriod(b)
      case DK4.CC.fmPan: d.setPan(c, bits: b)
      default: throw CocoaError(.fileReadCorruptFile)
      }
    default: break
    }
  }
}
