// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI

// Hand-drawn rows, 5 bits per digit (0...9,A...V). Baseline row 6;
// two extra rows reserved for descenders. No rasterized outlines.
private let alphabet: [Character:String] = [
    " ":"0000000", "!":"4444404", "\"":"AAA0000", "#":"AAVAVA0", "$":"4FKE5U4", "%":"G1248G1", "&":"CII8LID", "'":"4420000",
    "(":"2488842", ")":"8422248", "*":"04LEL40", "+":"004V400", ",":"000000448", "-":"000V000", ".":"0000004", "/":"11248GG",
    "0":"EHJLPHE", "1":"4C4444E", "2":"EH1248V", "3":"U11E11U", "4":"26AIV22", "5":"VGGU11U", "6":"EGGUHHE", "7":"V124888", "8":"EHHEHHE", "9":"EHHF11E",
    ":":"0040040", ";":"00400448", "<":"1248421", "=":"00V0V00", ">":"G84248G", "?":"EH12404", "@":"EHNLNGF",
    "A":"EHHVHHH", "B":"UHHUHHU", "C":"EHGGGHE", "D":"UHHHHHU", "E":"VGGUGGV", "F":"VGGUGGG", "G":"EHGNHHE",
    "H":"HHHVHHH", "I":"E44444E", "J":"72222IC", "K":"HIKOKIH", "L":"GGGGGGV", "M":"HRLLHHH", "N":"HHPLJHH", "O":"EHHHHHE",
    "P":"UHHUGGG", "Q":"EHHHLID", "R":"UHHUKIH", "S":"FGGE11U", "T":"V444444", "U":"HHHHHHE", "V":"HHHHHA4", "W":"HHHLLLA", "X":"HHA4AHH", "Y":"HHA4444", "Z":"V1248GV",
    "[":"E88888E", "\\":"GG84211", "]":"E22222E", "^":"4AH0000", "_":"000000V", "`":"8400000",
    "a":"00E1FHF", "b":"GGUHHHU", "c":"00FGGGF", "d":"11FHHHF", "e":"00EHVGE", "f":"698U888", "g":"00FHHHF1E", "h":"GGUHHHH", "i":"40C444E", "j":"20622222C", "k":"GGIKOKI", "l":"C44444E", "m":"00QLLLL", "n":"00UHHHH", "o":"00EHHHE", "p":"00UHHHUGG", "q":"00FHHHF11", "r":"00MHGGG", "s":"00FGE1U", "t":"88U8886", "u":"00HHHHF", "v":"00HHHA4", "w":"00HHLLA", "x":"00HA4AH", "y":"00HHHHF1E", "z":"00V248V",
    "{":"3448443", "|":"4444444", "}":"O44244O", "~":"009I000"
]

struct LCDDotRun {
    private static let font: Data? = {
        guard let url = Bundle.module.url(forResource: "RMPLCD", withExtension: "bin"),
              let bytes = try? Data(contentsOf: url, options: .mappedIfSafe),
              bytes.count == 65536 * 33 else { return nil }
        return bytes
    }()

    let path: Path
    let width: CGFloat
    let height: CGFloat

    init?(_ text: String, scale: CGFloat, compact: Bool = false) {
        guard scale > 0 else { return nil }
        let fine = max(2, Int((1.5 * scale).rounded()))
        let side = CGFloat(fine - 1) / scale
        var dots = Path()
        guard let size = Self.layout(text, compact: compact, emit: { x, y in
            dots.addRect(CGRect(x: CGFloat(x * fine) / scale, y: CGFloat(y * fine) / scale,
                                width: side, height: side))
        }) else { return nil }
        width = CGFloat(size.width * fine) / scale
        height = CGFloat(size.height * fine) / scale
        path = dots
    }

    // One Braille cell is a fixed 2×4 grid. Keep ASCII compact when possible;
    // mixed titles use the GUI grid. Discard only blank rows below the baseline.
    static func terminalRows(_ text: String) -> [String] {
        guard text.utf8.count <= 768 else { return [] }
        let compact = text.utf8.allSatisfy { (32...126).contains($0) }
        let bits: [UInt8] = [1, 2, 4, 64, 8, 16, 32, 128]
        var cells = [[UInt8]](repeating: [], count: compact ? 3 : 5)
        guard let size = layout(text, compact: compact, emit: { x, y in
            let r = y / 4, col = x / 2
            if cells[r].count <= col {
                cells[r].append(contentsOf: repeatElement(0, count: col + 1 - cells[r].count))
            }
            cells[r][col] |= bits[(x % 2) * 4 + y % 4]
        }) else { return [] }
        if cells.last?.isEmpty == true { cells.removeLast() }
        let width = (size.width + 1) / 2
        return cells.map { row in
            var line = ""
            for i in 0..<width {
                let mask = i < row.count ? Int(row[i]) : 0
                line.unicodeScalars.append(UnicodeScalar(0x2800 + mask)!)
            }
            return line
        }
    }

    private static func layout(_ text: String, compact: Bool, emit: (Int, Int) -> Void)
        -> (width: Int, height: Int)?
    {
        guard !text.isEmpty, text.utf8.count <= 768 else { return nil }
        let fine = 1
        let pitch = compact ? 1 : 2
        let baseline = compact ? 6 : 13
        var pen = 0
        // Compose kana and their voicing marks (e.g. カ + U+3099 → ガ) for single-scalar lookup.
        for c in text.precomposedStringWithCanonicalMapping {
            let step: Int, columns: Int, top: Int, rows: [Int]
            if let pattern = alphabet[c] {
                step = pitch
                columns = 5; top = baseline - 6 * pitch
                rows = pattern.map { Int(String($0), radix: 32)! }
            } else {
                guard !compact, c.unicodeScalars.count == 1, let scalar = c.unicodeScalars.first,
                      scalar.value < 65536, scalar.properties.generalCategory != .format,
                      let data = Self.font else { return nil }
                let offset = Int(scalar.value) * 33
                columns = Int(data[offset]); step = fine
                guard columns == 8 || columns == 16 else { return nil }
                top = baseline - 13 * fine
                rows = (0..<16).map { i in
                    let n = offset + 1 + i * (columns / 8)
                    return columns == 8 ? Int(data[n]) : Int(data[n]) * 256 + Int(data[n+1])
                }
            }
            for (y,row) in rows.enumerated() where row != 0 {
                for x in 0..<columns where row & (1 << (columns-1-x)) != 0 {
                    for dy in stride(from: 0, to: step, by: fine) {
                        for dx in stride(from: 0, to: step, by: fine) {
                            emit(pen + x * step + dx, top + y * step + dy)
                        }
                    }
                }
            }
            pen += (columns+1)*step
        }
        return (pen, baseline + 3 * pitch)
    }
}

struct LCDDotText: View, Equatable {
    let text: String
    let tint: Color
    var compact = false
    @Environment(\.displayScale) private var scale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var phase
    @Environment(\.midiUIActive) private var active
    @State private var start = Date()
    private let model = MarqueeScrollModel()

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.text == rhs.text && lhs.tint == rhs.tint && lhs.compact == rhs.compact
    }

    var body: some View {
        Group {
            if compact {
                ViewThatFits(in: .horizontal) {
                    if let run = LCDDotRun(text, scale: scale, compact: true) { line(run) }
                    Text(verbatim: text).font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(tint).lineLimit(1).truncationMode(.middle)
                }
            } else if let run = LCDDotRun(text, scale: scale) {
                GeometryReader { geo in
                    if !model.overflows(textWidth: run.width, containerWidth: geo.size.width) {
                        line(run)
                    } else if reduceMotion {
                        ScrollView(.horizontal, showsIndicators: false) { line(run) }
                    } else {
                        DisplayTimeline(paused: phase != .active || !active) { date in
                            let offset = model.offset(elapsed: date.timeIntervalSince(start),
                                textWidth: run.width, containerWidth: geo.size.width)
                            HStack(spacing: model.loopGap) { line(run); line(run) }
                                .offset(x: -(offset * scale).rounded() / scale)
                        }
                    }
                }
                .frame(height: run.height)
                .clipped()
                .onChange(of: text) { start = Date() }
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { _ in start = Date() }
            } else {
                LCDMainText(text: text, tint: tint, size: 26, minScaleSize: 18, tracking: 2.5, scaleToFit: false)
            }
        }
        .accessibilityLabel(text)
    }

    private func line(_ run: LCDDotRun) -> some View {
        run.path.fill(tint, style: FillStyle(antialiased: false))
            .frame(width: run.width, height: run.height)
    }
}
