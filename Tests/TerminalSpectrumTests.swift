// SPDX-License-Identifier: GPL-3.0-or-later
// Standalone: rmp is an executable, not a dependency of MidiPlayerAppTests.
// After a debug build, run from the repo root:
// dir=$(mktemp -d)
// swiftc -parse-as-library -I .build/debug -I Sources/CRMPConsole .build/debug/RMPWire.o \
//   -emit-library -emit-module -module-name rmp -enable-testing Sources/rmp/*.swift -o "$dir/librmp.dylib"
// swiftc -parse-as-library -I .build/debug -I Sources/CRMPConsole -I "$dir" -L "$dir" -lrmp \
//   Tests/TerminalSpectrumTests.swift -o "$dir/check" && "$dir/check"
@testable import rmp

@main
struct TerminalSpectrumTests {
    static func main() {
        // Four terminal cells give each of the analyzer's 16 levels its own row.
        for level in 0...16 {
            let value = Double(level) / 16
            let band = LCDSpectrumBand(level: value, peak: value, height: 4)
            for row in 0..<4 {
                let cell = band.cell(fromBottom: row)
                let count = max(0, min(4, level - row * 4))
                precondition(cell.glyph == ["⠂", "⣀", "⣤", "⣶", "⣿"][count])
                precondition(cell.ink == (count == 0 ? .muted : .green))
            }
        }
        // A peak and the bar can occupy different dot rows of the same glyph.
        let mixed = LCDSpectrumBand(level: 1.0 / 16, peak: 4.0 / 16, height: 4)
        precondition(mixed.cell(fromBottom: 0) == ("⣉", .yellow))
        let held = LCDSpectrumBand(level: 0.25, peak: 1, height: 4)
        precondition(held.cell(fromBottom: 0) == ("⣿", .green))
        precondition(held.cell(fromBottom: 1).ink == .muted)
        precondition(held.cell(fromBottom: 3) == ("⠉", .yellow))
        let silent = LCDSpectrumBand(level: .nan, peak: -1, height: 3)
        precondition(silent.cell(fromBottom: 0).ink == .muted)
    }
}
