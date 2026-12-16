<p align="center"><img src="Design/AppIcon/AppIcon.iconset/icon_256x256@2x.png" width="128" height="128" alt="Retro Music Player logo"></p>

<h1 align="center">Retro Music Player</h1>

> 把 1990 年代的音源機請回來，放進現代的 macOS 介面。

A retro MIDI music player for macOS, with real hardware-era synth backends, a live score, and a retro LCD panel with a dot-matrix spectrum.

Retro Music Player 是給老 MIDI 音樂的播放器。它不把 MIDI 當成「一段音訊」，而是當成一份樂譜加上一組音源設定：同一首曲子交給不同的音源機，聽起來就是完全不同的世界。

## 畫面

從播放清單、兩種音源的即時總譜，到設定，都在同一個視窗裡完成。

| 畫面 | 看點 |
| :---: | --- |
| ![播放清單與待播佇列](Assets/Screenshots/playlist-queue.png) | **播放清單與待播佇列。** 左側依合成器種類分類，右側是這次的待播順序；每首曲子都標出使用的音源與長度，可以直接雙擊切換。 |
| ![MT-32 自訂音色播放中的琥珀色 LCD 與總譜](Assets/Screenshots/mt32-custom-timbre.png) | **MT-32 自訂音色播放中。** 套用同資料夾的 `.syx` 或曲目內嵌的自訂音色時，LCD 與總譜會標示「自訂音色」，琥珀色主題呈現另一種年代的質感。 |
| ![設定（一般）](Assets/Screenshots/settings-general.png) | **設定。** 主音量、跳過曲首空白、文字編碼與空聲部顯示都在「一般」；音源、MT-32 ROM、FM 音源與外觀則各有獨立分頁。 |

## 我們在意的事

- **每一種音源都當真的做。** GM/GS、FM（OPL3）、MT-32、PC-98（OPNA）不是取樣拼貼，而是各自驅動對應的合成器，保留每個年代的音色個性。
- **聽到的和看到的一致。** 總譜、復古 LCD、播放頭與時間顯示都跟聲音對齊，不是裝飾。
- **老檔案能開、能聽、能帶走。** 從 `.mid`、`.rmi`、`.kar` 到 PC-98 的 `.m`，聽完還能匯出成音檔或影片。

## 其他播放器少見的特色

1. **四種音源，一個 App。** GM/GS、FM（OPL3）、MT-32、PC-98（OPNA）可手動指定，也能在 MT-32 與 GM/GS 之間自動選擇。
2. **支援自訂音色。** MT-32 曲目可以搭配自訂音色（`.syx` patch bank），套用時總譜與 LCD 會標示「自訂音色」。
3. **PC-98 原生支援。** 直接播放 PLAY5（`.m`）曲目，走 OPNA 音源。
4. **真正的即時總譜。** 五線譜、播放頭、正在發聲的音符會發亮，捲動對齊螢幕刷新（vsync），不是慢半拍的預覽圖。
5. **復古 LCD。** 資訊面板、點陣頻譜、綠與琥珀兩種主題，把 90 年代的質感留下來。
6. **聽完可以帶走。** 匯出 WAV、FLAC、M4A、ALAC、AIFF，或把畫面錄成 MP4 影片；支援批次匯出。
7. **像 Apple Music 一樣順手。** 完整鍵盤熱鍵、待播佇列、搜尋、拖放與播放清單管理。
8. **原生、乾淨、單一檔案。** 以 Swift 6 與 SwiftUI 寫成，不依賴 Homebrew，一個 DMG 就能安裝。

## 音源一覽

| 音源 | 聽起來像 | 需要什麼 |
|---|---|---|
| GM/GS 音源 | 現代的一般 MIDI | 內建 SoundFont（可自訂堆疊） |
| FM 音源（OPL3） | 90 年代遊戲的 FM 音效卡 | 無 |
| MT-32 音源 | 經典 Roland MT-32 | 自備 ROM |
| PC-98 音源 | 日本 PC-98 的 OPNA | 無 |
| 系統內建音源 | macOS 的備援音色 | 無 |
| 外部 MIDI 裝置 | 你接上的真實音源機 | MIDI 裝置 |
| XG 音源 | Yamaha XG 風格的編曲 | 內建或自訂 SoundFont |

支援的曲目格式：`.mid`、`.midi`、`.smf`、`.rmi`、`.kar`、`.m`（PLAY5）。

## XG 支援度

XG 曲目可以辨識、手動指定與播放，但我們沒有 Yamaha 的 XG 音源引擎，實際聽感取決於載入的音色庫。

| 項目 | 支援度 |
|---|---|
| 自動辨識、手動指定、介面顯示 | 完整 |
| XG SysEx（主音量、調音、移調、效果器、LCD 文字等） | 大部分 |
| 音色選擇（含鼓組、SFX） | 部分：變化音色（LSB）目前只有 LSB 0 有對照 |
| 效果器（殘響、合唱、變化效果） | 近似：型號有對應，但不是 Yamaha 的原演算法 |
| 鼓組 NRPN（音高、音量、聲像等） | 部分：每個鍵的濾波、包絡等尚未支援 |

多數缺口正以替代方案處理或改寫中：

- **音色**：先確認內建音色庫是否含 XG 音色組；沒有就改用授權允許的 XG 編排 SoundFont。
- **變化音色對照、逐軌 Detune、鼓組 NRPN**：在現有架構內擴充。
- **變化效果器**：補上更多 DSP 類型；逐軌插入效果則需要改寫效果器架構。
- **外部 MIDI 裝置、XMI 容器**：分別新增後端與轉換器。
- **MIDI 2.0、同時多音源發聲**：屬架構層級的大改，列為後續。

## 聽聽看：MT-32 自訂音色的差別

同一首 KQ5《Oasis》的前 60 秒，音符完全相同，只差在 MT-32 音色（兩版沒有做音量正規化，平均約差 2 dB，方便直接 A/B 比較）：

GitHub 不支援在 README 內嵌播放器；點縮圖或下方的「在 YouTube 播放」會開啟影片。

| 有自訂音色（遊戲原版音色與 patch） | 無自訂音色（MT-32 出廠音色） |
| --- | --- |
| [![有自訂音色](https://img.youtube.com/vi/XY0uVnhQGMg/maxresdefault.jpg)](https://youtu.be/XY0uVnhQGMg) | [![無自訂音色](https://img.youtube.com/vi/CsPGHJTWH7I/maxresdefault.jpg)](https://youtu.be/CsPGHJTWH7I) |
| [▶ 在 YouTube 播放](https://youtu.be/XY0uVnhQGMg) | [▶ 在 YouTube 播放](https://youtu.be/CsPGHJTWH7I) |

> **版權聲明**：上方兩支影片是《King's Quest V》的音樂節錄，音樂、音色與 patch 的權利屬原作者與權利人所有（© Sierra On-Line，權利現屬 Activision）。它們僅為比較播放器的音色處理而上傳，**不受本專案的 GPL 授權涵蓋**，請勿再散布或用於商業用途。影片由專案作者上傳至其 YouTube 頻道，權利人若要求移除，將立即下架。

## 系統需求與安裝

- macOS 27 以上，Apple Silicon。
- 下載 DMG，把 App 拖到「應用程式」。
- 這是 ad-hoc 簽章的版本，第一次開啟請右鍵 →「打開」→「打開」。
- 若系統說 App 已損毀，在終端機執行一次：
  `xattr -dr com.apple.quarantine "/Applications/Retro Music Player.app"`

## 從原始碼建置

```sh
swift run MidiPlayerApp
# 或打包成 App 與 DMG
sh Scripts/bundle-app.sh
```

需要 Xcode 與 Swift 6。原生相依的 xcframework 由 `Scripts/fetch-deps.sh` 取得（版本鎖在 `Scripts/deps.lock`）；自製的 OPL3 FM 引擎則以預先編譯好的 binary 放在 `Binaries/OPL3.xcframework`（`Scripts/build-opl3.sh` 可在有引擎原始碼時重新產生），一般建置不需要 Rust。

## 授權

GPL-3.0-or-later。第三方元件與授權見 `THIRD_PARTY_LICENSES.md`，App 內的「關於與授權」也能直接查看。上方比較影片是他人作品的節錄，不在 GPL 授權範圍內，詳見上方的版權聲明。

本專案不隨附 Roland／Yamaha 的 ROM，尊重你手上的資源：MT-32 需要自備 ROM，在設定裡匯入即可；沒有 ROM 也能用其他音源聽。

**非官方聲明**：本專案是獨立的開源專案，與 Roland、Yamaha、Apple、elf、Sierra On-Line、Activision 及文中提到的任何遊戲或硬體廠商都沒有隸屬、贊助或背書關係。文中的產品與公司名稱僅用於說明相容性，商標與著作權屬各自所有人。

Copyright © 2026 Retro Music Player contributors. 原始碼：https://github.com/cplus02/retro_music_player
