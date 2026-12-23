// SPDX-License-Identifier: GPL-3.0-or-later
// Pack Unifont's CJK subset in fixed records for direct, read-only access.
import Foundation
let args = CommandLine.arguments
precondition(args.count == 3, "swift main.swift unifont.hex RMPLCD.bin")
var data = Data(count: 65536 * 33)
var count = 0
for line in try String(contentsOfFile: args[1], encoding: .utf8).split(separator: "\n") {
    let fields = line.split(separator: ":")
    let code = Int(fields[0], radix: 16)!
    switch code {
    case 0x00A0...0x02FF, 0x0370...0x052F, 0x2000...0x206F, 0x2100...0x27FF,
         0x2E80...0x9FFF, 0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFF01...0xFFEF: break
    default: continue
    }
    let hex = Array(fields[1].utf8)
    precondition(hex.count == 32 || hex.count == 64)
    data[code*33] = UInt8(hex.count / 4)
    for i in stride(from: 0, to: hex.count, by: 2) {
        data[code*33+1+i/2] = UInt8(String(decoding: hex[i...i+1], as: UTF8.self), radix: 16)!
    }
    count += 1
}
precondition(data[0x97f3*33] == 16 && data[0x3042*33] == 16)
try data.write(to: URL(fileURLWithPath:args[2]), options:.atomic)
print(count,"glyphs",data.count,"bytes")
