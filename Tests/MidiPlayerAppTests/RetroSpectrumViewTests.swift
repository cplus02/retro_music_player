// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import Testing

@testable import MidiPlayerAppKit

@MainActor
@Suite struct RetroSpectrumViewTests {
    @Test func levelsAndHeldPeakAreSeparateSquareDots() throws {
        for scale: CGFloat in [1, 2] {
            for width: CGFloat in [160, 210, 320] {
                let size = CGSize(width: width, height: 112)
                let grid = try #require(RetroSpectrumView.DotGrid(size: size, scale: scale))
                let pitch: CGFloat = scale == 1 ? 2 : 3
                let side = (pitch - 1) / scale
                var dots: [CGPoint] = []
                grid.dots.forEach { element in
                    if case .move(let point) = element { dots.append(point) }
                }
                let xs = Set(dots.map(\.x))
                let ys = Set(dots.map(\.y))
                #expect(xs.count >= 2 && ys.count >= 2)
                #expect(dots.count == xs.count * ys.count)
                #expect(dots.allSatisfy { point in
                    (point.x * scale).truncatingRemainder(dividingBy: pitch) == 0
                        && (point.y * scale).truncatingRemainder(dividingBy: pitch) == 0
                })
                #expect(grid.peakRow.boundingRect.height == side)
                #expect(grid.peakRow.boundingRect.width == grid.dots.boundingRect.width)
                #expect(grid.dots.boundingRect.height + 1 / scale == grid.levelHeight)

                var lastRight: CGFloat = 0
                for band in 0..<SpectrumDSP.bandCount {
                    let bottom = grid.origin(band: band, level: 0)
                    let top = grid.origin(band: band, level: SpectrumDSP.cellsPerBand - 1)
                    #expect(bottom.x >= lastRight && top.x == bottom.x)
                    #expect((top.x * scale).rounded() == top.x * scale)
                    #expect(top.y >= 0 && top.y < bottom.y)
                    #expect(bottom.y + grid.dots.boundingRect.height <= size.height - RetroSpectrumView.rulerHeight)
                    lastRight = bottom.x + grid.dots.boundingRect.width
                }
                #expect(lastRight <= width)
            }
        }
    }

    @Test func rulerStillMatchesAllLogarithmicBandEdges() {
        #expect(RetroSpectrumView.bands == 16)
        #expect(RetroSpectrumView.levels == SpectrumDSP.cellsPerBand)
        for (index, hz) in SpectrumDSP.bandEdges().enumerated() {
            #expect(abs(RetroSpectrumView.bandPosition(hz: hz) - Double(index)) < 1e-10)
        }
    }
}
