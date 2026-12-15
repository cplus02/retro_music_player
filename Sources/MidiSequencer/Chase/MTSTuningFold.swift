// SPDX-License-Identifier: GPL-3.0-or-later
// P2-4 (f): MIDI Tuning Standard SysEx 的 Seek／Loop Fold Chase。
//
// FluidSynth 真正會套用的只有「單音調律 08 02／08 07」與「八度調律 08 08／08 09」
// （Bulk Dump 08 01／08 04 上游直接忽略，見 fluid_synth_sysex_midi_tuning）。
// 本檔照上游的驗證規則解析這兩類訊息，把 [0,T) 內的所有訊息依序折成各調律表的
// 最終音高，供 Chase 一次寫回；不逐則重播，避免在渲染執行緒反覆配置。

import MidiEngineCore

public enum MTSTuningFold {
    public struct Table: Sendable, Equatable {
        public var bank: UInt8
        public var program: UInt8
        /// 128 個音鍵的目標音高（cents，key*100 為十二平均律）。
        public var cents: [Double]

        public init(bank: UInt8, program: UInt8, cents: [Double]) {
            self.bank = bank
            self.program = program
            self.cents = cents
        }

        public static func equalTemperament(bank: UInt8, program: UInt8) -> Table {
            Table(bank: bank, program: program, cents: (0..<128).map { Double($0) * 100 })
        }
    }

    /// 解析後的單一 MTS 訊息（驗證規則與上游一致，不合規者整則忽略）。
    public enum Operation: Equatable {
        case noteTune(bank: UInt8, program: UInt8, keys: [(key: Int, cents: Double)])
        /// 八度調律：改寫整張 0/0 表，並把遮罩內頻道接到 0/0。
        case octaveTune(cents: [Double], channelMask: UInt16)

        public static func == (lhs: Operation, rhs: Operation) -> Bool {
            switch (lhs, rhs) {
            case (.noteTune(let b1, let p1, let k1), .noteTune(let b2, let p2, let k2)):
                return b1 == b2 && p1 == p2 && k1.count == k2.count
                    && zip(k1, k2).allSatisfy { $0.key == $1.key && $0.cents == $1.cents }
            case (.octaveTune(let c1, let m1), .octaveTune(let c2, let m2)):
                return c1 == c2 && m1 == m2
            default:
                return false
            }
        }
    }

    /// `bytes` 為含 F0／F7 的完整封包（Device ID 不檢查：播放前已統一改成 0x7F）。
    public static func parse(_ bytes: ArraySlice<UInt8>) -> Operation? {
        // 先用固定位置快速排除（絕大多數 SysEx 不是 MTS，避免每則都複製）。
        guard bytes.count > 5, bytes[bytes.startIndex + 3] == 0x08,
            bytes[bytes.startIndex + 1] == 0x7E || bytes[bytes.startIndex + 1] == 0x7F
        else { return nil }
        // 上游收到的是 F0／F7 之間的內層位元組。
        let d = Array(bytes[(bytes.startIndex + 1)..<(bytes.endIndex - 1)])
        guard d.count >= 4, d[0] == 0x7E || d[0] == 0x7F, d[2] == 0x08 else { return nil }
        switch d[3] {
        case 0x02, 0x07:
            let hasBank = d[3] == 0x07
            if hasBank {
                guard d.count >= 11, d[4] < 0x80, d[5] < 0x80, d[6] < 0x80,
                    d.count == Int(d[6]) * 4 + 7
                else { return nil }
            } else {
                guard d.count >= 10, d[4] < 0x80, d[5] < 0x80, d.count == Int(d[5]) * 4 + 6
                else { return nil }
            }
            let bank: UInt8 = hasBank ? d[4] : 0
            let program = hasBank ? d[5] : d[4]
            let count = Int(hasBank ? d[6] : d[5])
            var index = hasBank ? 7 : 6
            var keys: [(key: Int, cents: Double)] = []
            for _ in 0..<count {
                let key = d[index]
                let note = d[index + 1]
                let fine1 = d[index + 2]
                let fine2 = d[index + 3]
                index += 4
                if key & 0x80 != 0 || note & 0x80 != 0 || fine1 & 0x80 != 0 || fine2 & 0x80 != 0 {
                    return nil
                }
                let fine = Int(fine1) << 7 | Int(fine2)
                if note == 0x7F && fine == 16383 { continue }  // 「不變」
                keys.append((Int(key), Double(note) * 100 + Double(fine) * 100 / 16384))
            }
            return keys.isEmpty ? nil : .noteTune(bank: bank, program: program, keys: keys)
        case 0x08, 0x09:
            let oneByte = d[3] == 0x08
            guard d.count == (oneByte ? 19 : 31), d[4] < 0x80, d[5] < 0x80, d[6] < 0x80
            else { return nil }
            var deltas = [Double](repeating: 0, count: 12)
            for i in 0..<12 {
                if oneByte {
                    guard d[7 + i] < 0x80 else { return nil }
                    deltas[i] = Double(Int(d[7 + i]) - 64)
                } else {
                    let high = d[7 + i * 2]
                    let low = d[8 + i * 2]
                    guard high < 0x80, low < 0x80 else { return nil }
                    deltas[i] = Double((Int(high) << 7 | Int(low)) - 8192) * (200.0 / 16384.0)
                }
            }
            let mask = UInt16(d[4] & 0x03) << 14 | UInt16(d[5]) << 7 | UInt16(d[6])
            return .octaveTune(cents: deltas, channelMask: mask)
        default:
            return nil
        }
    }

    /// 這則封包是否為 FluidSynth 會套用的 MTS（供 Loop 範圍判斷，不做完整解析）。
    public static func isApplied(_ bytes: ArraySlice<UInt8>) -> Bool {
        parse(bytes) != nil
    }

    /// 掃過整段事件：回傳「本段任何 MTS 碰過的調律表」在 `tick` 之前的最終音高
    /// （尚未被改的表為十二平均律，Seek 回 MTS 之前才能把較晚的調音撤銷）。
    /// 沒有任何 MTS 時回傳空陣列（絕大多數曲目，Chase 不多做任何事）。
    public static func tables(
        events: [MergedEvent], arena: PayloadArena, beforeTick tick: UInt32
    ) -> [Table] {
        var order: [UInt16] = []  // bank << 8 | program，依首次出現排序
        var tables: [UInt16: Table] = [:]
        func slot(_ bank: UInt8, _ program: UInt8) -> UInt16 {
            let key = UInt16(bank) << 8 | UInt16(program)
            if tables[key] == nil {
                tables[key] = .equalTemperament(bank: bank, program: program)
                order.append(key)
            }
            return key
        }
        for merged in events {
            let event = merged.event
            guard event.kind == .sysEx, let slice = event.payloadSlice,
                let operation = parse(arena[slice])
            else { continue }
            let applies = event.tick < tick
            switch operation {
            case .noteTune(let bank, let program, let keys):
                let key = slot(bank, program)
                guard applies else { continue }
                for item in keys where item.key < 128 {
                    tables[key]!.cents[item.key] = item.cents
                }
            case .octaveTune(let deltas, _):
                let key = slot(0, 0)
                guard applies else { continue }
                for i in 0..<128 { tables[key]!.cents[i] = Double(i) * 100 + deltas[i % 12] }
            }
        }
        return order.map { tables[$0]! }
    }

    /// [start, end) 內是否有會改調律表的 MTS（Loop Fold 只在這時才需要還原）。
    public static func hasApplied(
        events: [MergedEvent], arena: PayloadArena, from start: UInt32, to end: UInt32
    ) -> Bool {
        for merged in events {
            let event = merged.event
            if event.tick >= end { break }
            guard event.tick >= start, event.kind == .sysEx, let slice = event.payloadSlice
            else { continue }
            if isApplied(arena[slice]) { return true }
        }
        return false
    }
}
