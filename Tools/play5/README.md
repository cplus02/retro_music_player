# PLAY5 / DK4 格式規格與輔助工具

本目錄收錄自獨立開發工作區匯入、歸由 Retro Music Player 專案管理的 PLAY5 與 DK4（PC-98 `.M`）格式規格與獨立工具原始碼（隨本專案以 GPL-3.0-or-later 維護）。

## 本專案內的完整 PLAY5 / DK4 構成

- **執行期解析與驅動（Swift）**：
  - `Sources/MidiEngineCore/Parser/Play5.swift`、`Sources/MidiEngineCore/Parser/DK4.swift`
  - `Sources/MidiBackends/OPNA/Play5ChipDriver.swift`、`Sources/MidiBackends/OPNA/DK4ChipDriver.swift`、`Sources/MidiBackends/OPNA/OPNABackend.swift`
- **YM2203 合成核心（ymfm，BSD-3-Clause）**：
  - C 介面：`Scripts/ymfm/cym2203.cpp`、`Scripts/ymfm/cym2203.h`
  - 可重現建置腳本：`Scripts/build-ymfm.sh`（鎖定上游 commit 與 SHA-256，產出 `Vendor/Frameworks/YMFM.xcframework`）
- **規格與獨立工具（本目錄）**：
  - `play5tomidi.py`：獨立的 PLAY5 `.M` 轉標準 MIDI 命令列工具（僅用 Python 標準函式庫）
  - `FORMAT.md`：PLAY5 格式與驅動規格（實作現況見 `Sources/MidiEngineCore/Parser/Play5.swift`、`Sources/MidiBackends/OPNA/Play5ChipDriver.swift`）
  - `dk4/`：DK4 格式規格（`FORMAT.md`、`README.md`）與暫存器追蹤比對工具（`main.swift`、`trace.sh`、`compare.py`）

## 刻意不納入的素材

依著作權與專案規範，未納入任何遊戲原始 `.M` 曲目、轉換後的遊戲 MIDI（`out/`）、完整遊戲曲目暫存器傾印（`registers.csv.gz`）與遊戲曲目對照資料表。驗證時需使用使用者自行擁有的合法曲目。
