// SPDX-License-Identifier: GPL-3.0-or-later
// 音源與曲目格式不符的提醒：曲目的格式能明確判斷（MT-32／GS／XG／GM2），
// 而使用者固定選了不相符的音源時，載入後跳出提示並附一鍵切換。
// 規則：
//  - 「自動」不提醒（自動本來就依格式挑音源）；GM1 是預設值、不算明確，也不提醒。
//  - MT-32 曲＋非 MT-32 固定音源 → 提醒「改用 MT-32 播放」。
//  - GS／XG／GM2 曲＋固定 MT-32 → 提醒「改用自動音源」；GS／XG 曲用 OPL3 等不提醒。
//  - 判定 MT-32 曲採嚴格版（所有段落、所有埠都是 MT-32，與引擎自動挑音源同一條件）。
//  - 提醒附「不再提醒」，關閉後只能在設定頁「音源」重新開啟。

import Foundation
import MidiEngineKit

/// 提醒內容與可一鍵執行的動作。
public struct BackendMismatchHint: Equatable, Sendable {
    public var text: String
    public var action: ToastAction
}

/// 純函式（不需引擎即可測）：回傳 nil 代表不用提醒。
public func backendMismatchHint(
    selection: BackendSelection, standard: MIDIStandard?
) -> BackendMismatchHint? {
    guard case .fixed(let id) = selection, let standard else { return nil }
    switch standard {
    case .mt32 where id != .mt32:
        return BackendMismatchHint(
            text: L10n.tr("ui.ea543a32c6", "\(displayName(for: id))"),
            action: .switchMT32)
    case .gs, .xg, .gm2:
        guard id == .mt32 else { return nil }
        return BackendMismatchHint(
            text: L10n.tr("ui.e531cf7a60", "\(displayName(for: standard))"),
            action: .switchAutomatic)
    default:
        return nil
    }
}

extension PlayerViewModel {
    /// 載入曲目或切換音源後呼叫。同一組「音源＋格式」只提醒一次，
    /// 避免整份清單都是同格式時每首都跳；切換音源後重新計算。
    func noteBackendMismatch() {
        guard settings.backendMismatchHintEnabled else { return }
        // A per-song playback source is a deliberate choice (and wins the
        // engine's rebuilds over the global selection); the global-mismatch
        // hint would only misdescribe what is sounding. A fell-back source
        // sounds through the global routing again, so it hints as before.
        guard transport.songPlaybackSource == nil || transport.songPlaybackSourceFellBack else {
            return
        }
        let standard = hintStandard
        guard let hint = backendMismatchHint(selection: backendSelection, standard: standard) else {
            return
        }
        let key = "\(backendSelection)|\(String(describing: standard))"
        guard key != lastBackendHintKey else { return }
        lastBackendHintKey = key
        toasts.enqueue(hint.text, action: hint.action, secondary: .muteBackendHint)
    }

    /// 提醒用的曲目格式：使用者指定 > 嚴格 MT-32 > 其他明確格式。
    /// 只有部分段落是 MT-32 時不當成 MT-32 曲（引擎也不會自動選 MT-32）。
    var hintStandard: MIDIStandard? {
        if let override = transport.effectiveStandardOverride { return override }
        if songMetadata?.allSegmentsMT32 == true { return .mt32 }
        let detected = transport.detectedStandard
        return detected == .mt32 ? nil : detected
    }
}
