// SPDX-License-Identifier: GPL-3.0-or-later
// U01: SegmentedGlass — glass capsule segmented control (mode switch
// 專業/欣賞 and future segmented pickers). One option always selected.

import SwiftUI

/// Glass capsule with N text segments; selection never empties.
public struct SegmentedGlass<Value: Hashable & Sendable>: View {
    public struct Option: Sendable {
        public var value: Value
        public var title: String
        public var tip: String

        public init(value: Value, title: String, tip: String) {
            self.value = value
            self.title = title
            self.tip = tip
        }
    }

    @Binding private var selection: Value
    private let options: [Option]
    @Namespace private var namespace

    public init(selection: Binding<Value>, options: [Option]) {
        self._selection = selection
        self.options = options
    }

    public var body: some View {
        HStack(spacing: 0) {
            ForEach(options, id: \.title) { option in
                let selected = option.value == selection
                Button {
                    selection = option.value
                } label: {
                    Text(option.title)
                        .font(DesignTokens.bodyFont)
                        .fontWeight(selected ? .semibold : .regular)
                        .foregroundStyle(selected ? Color.primary : Color.secondary)
                        .padding(.horizontal, DesignTokens.space12)
                        .padding(.vertical, DesignTokens.space4)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .background {
                    if selected {
                        Capsule()
                            .fill(
                                DesignTokens.accentAmber.opacity(DesignTokens.selectedPillOpacity)
                            )
                            .matchedGeometryEffect(id: "pill", in: namespace)
                    }
                }
                .accessibilityLabel(option.title)
                .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
                .tip(option.tip)
            }
        }
        .padding(DesignTokens.space4)
        .glassCapsule(.l1)
        .animation(DesignTokens.modeSwitchAnimation, value: selection)
    }
}
