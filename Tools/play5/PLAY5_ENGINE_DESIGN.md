# PLAY5 原生播放引擎設計（midi_player 整合）

目標：在 midi_player 裡播放 elf PLAY5 `.M`，得到與原廠驅動相同的發聲（FM 3 聲道 + SSG 3 聲道、軟體包絡、原始速度）。
驅動語義依據 `FORMAT.md`；midi_player 現況依據其原始碼（SwiftPM，`MidiCompat`/`MidiSequencer`/`MidiBackends`/`MidiEngineKit`）。

## 1. 音色（樂器資料）從哪裡來

- **每首 `.M` 自帶音色表**：FM 每筆 32 bytes 直接對應 YM2203 暫存器（DT/ML、TL、KS/AR、AM/DR、SR、SL/RR、FB/ALG），SSG 每筆 8 bytes。不需要外部音色檔、SoundFont 或 ROM。
  本遊戲是 YM2203 架構，**用不到 YM2608 的節奏／ADPCM ROM**（那些 ROM 有版權，midi_player 的「ROM 不得進入 App」稽核也不允許內嵌）。
- **Yamaha 晶片核心有公開實作**，不必自行逆向晶片：
  - **ymfm**（Aaron Giles，BSD-3）：MAME 等級精度，`ym2203` 類別內含 SSG；PC98PLAYER 即採用。C++，需一層 C facade（midi_player 的 `CMT32Emu` 就是這樣接的）；BSD-3 可過 `gpl_tripwire`。
  - **Nuked-OPN2**（LGPL-2.1）：只有 YM2612，沒有 SSG，不適用。
  - **自刻 Rust**（如同 `synth_engine_making/crates/opl3`）：可行，但 Yamaha 未公開內部正弦／衰減表，需引用社群逆向的資料並以 ymfm 驗收；建議列為後續選項。
  - **建議**：第一版用 ymfm（精度可信、零版權負擔），並在 midi_player 內以 Swift protocol 隔離（像 `MT32Emulator { LibMT32EmulatorEngine, MT32FakeEmulator }`），日後可換成自刻 Rust。
- **MIDI 匯出無法攜帶音色**：GM 沒有對應，`play5tomidi.py` 只能做近似（FM 依音色參數近似對應 GM program、SSG 音調 → program 80、噪音 → ch10 打擊）。要「原廠體驗」必須走原生路徑，把 32-byte 參數直接餵給晶片，不經過 GM program。

## 2. 兩種整合路徑

| | A. P2-03 轉換器路徑（MIDI 語義） | B. 原生暫存器路徑（建議的最終目標） |
|---|---|---|
| 做法 | `.M` → `ParsedMIDIFile`（PPQ 96、單一 tempo、CC11＝振幅包絡、pitch bend＝音高包絡），走現有 `SequencerEngine → CompatEngine → OPL3 型後端` | Swift 版 `Play5Sequencer` 重現驅動的 tick 狀態機，輸出 **YM2203 暫存器寫入**，由 `OPNABackend` 直接寫晶片 |
| 改動範圍 | 在 `MidiEngineCore` 加一個解析入口（P2-03 spec 已預留）、放開 `.M` 副檔名的三道閘、新增一個 MIDI 語義的 OPNA 後端 | 新後端 + 一個「原生事件」載體；seek/chase 需以暫存器快照處理 |
| 忠實度 | 中：音符時間完全正確；振幅／音高包絡靠 CC/bend 近似；閘值、tie、SSG 包絡只能近似 | 高：與驅動相同的暫存器序列 |
| 可重用 | seek、迴圈、chase、總譜、遙測全部現成 | 需補 seek（重放至目標 tick）與迴圈 |

建議分兩階段：先做 A（一天內可讓 `.M` 在 App 裡播放、時間軸完全正確），再做 B 作為「原廠模式」。

## 3. 路徑 A 的對應細節

- `TimeDivision.ppq(96)`，指揮軌放單一 `FF51`：`BPM = 24.345 + 1.5215 × tempo`。
- 每軌一個 MIDI 聲道（FM 軌 0–2 → ch1–3、SSG 軌 → ch4–6），音色變化用 program change 或 marker 保留 FM 音色索引。
- 包絡步進發生在**中斷邊界**（每 `1 + tempo/16` tick 一次，非整數），若要在 App 內精確排程，用 `ppq(1536)`（1 tick = 16 單位）即可讓每個中斷邊界落在整數位置；`play5tomidi.py` 目前用 PPQ 96 並把事件放在整數 tick（誤差 < 1 tick ≈ 5 ms）。
- 後端建議先以 MIDI 語義實作 OPNA（like `OPL3` crate）：note on/off → key-on、program → 載入 32-byte 音色、CC7/CC11 → 載子 TL、pitch bend → F-number。`BackendCapabilities` 只宣告 `.masterVolume`，讓 CC/PC 原樣透傳。

## 4. 路徑 B 的設計要點

1. **`Play5Sequencer`（Swift，純函數狀態機）**：輸入 `.M`，輸出 `(tick, reg, data)` 事件流。規則照 `FORMAT.md` §2–§4：每 tick 依序處理 6 聲道、每中斷步進軟體包絡、SSG 振幅包絡每 tick。
   - 暫存器序列必須與驅動一致：音色載入（0xB0、0x30–0x8C）、按鍵（0xA0/A4、載子 0x40、0x28）、放鍵（0x28）、SSG（0x00–0x0F）。
   - 主衰減（淡出）對應 `setMasterVolume`。
2. **事件載體**：`BackendEvent` 已有 `sf2Generator`/`awe32Parameter` 這類晶片層級案例；建議新增 `.chipWrite(addr:data:)` 並宣告新的 capability（`.nativeSynthParameters` 不夠精確），`CompatEngine` 原樣透傳。`RawMIDIEvent` 只有兩個資料 bytes，剛好放 (addr, data)。
3. **`OPNABackend: AudioSynthBackend`**：`send` 收 `.chipWrite` 直接寫 ymfm 的 `ym2203`；`render` 以晶片取樣率 3,993,600/72 ≈ 55.47 kHz 產生後重取樣到 48 kHz（libsoxr 已 vendored）。RT 路徑零配置（比照 `OPL3Backend`）。
   - `reset` = ymfm reset + 重送目前歌曲起始狀態；`allSoundOff` = 全聲道 key-off + SSG 振幅 0。
4. **Seek／迴圈**：暫存器狀態可由事件流重放求得；`KeyframeIndex` 的 keyframe 存「暫存器檔快照」（YM2203 暫存器 < 256 bytes），seek 時直接寫回。歌曲的 `f1` 迴圈點＝各軌總長（多數曲六軌等長），`LoopRange` 可由解析器提供。
5. **時間精度**：tick 事件放在 `ppq(1536)` 的整數位置，`SequencerEngine` 的子區塊切分可提供取樣級精度；中斷「叢集」行為（每 25.7 ms 一次處理 4–5 tick）不影響聽感，因為包絡本來就以中斷為單位步進。

## 5. 驗收方式

- **暫存器層比對**：讓真實 `PLAY5.COM` 在無頭環境跑（PC98PLAYER 的 `tools/harness.cpp`，或 Hoot 的 pc98generic），記錄 `0x188/0x18A` 的寫入序列，與 `Play5Sequencer` 逐筆比對（reg、data、tick）。
- **聽感比對**：ymfm 渲染 vs. Neko Project II / PC98PLAYER 的 WAV（RMS、頻譜質心容差，比照 `AudioRegressionTests`）。
- 單元測試：以 `FORMAT.md` §6 的數值釘住音長表、tempo 公式、閘值規則（例如 `c=14`、音長 24 → 放鍵於 +22；`c=7`、音長 16 → G=0 → 放鍵於 +15）。

## 6. 待決事項

- 路徑 B 的事件載體：新增 `BackendEvent` 案例（乾淨但動到 `MidiCompat`）或以 SysEx 包裝（零改動但較 hack）。
- 是否投入自刻 Rust OPNA；第一版建議 ymfm。
- `.M` 副檔名：`systemOpenExtensions`、`bundle-app.sh` 的文件型別、解析器 sniff 三處需同步（P2-03 §4）。

## 7. 實作現況（2026-12-15：混合架構，非 §2 的 A/B 二分）

實際採用「MIDI 形狀事件＋驅動狀態機後端」：`Play5.convert`（`MidiEngineCore`）把 token 流轉成每軌一聲道的音符／音色／控制事件，`Play5ChipDriver`（`MidiBackends/OPNA`）把每個事件還原成驅動的暫存器寫入，ymfm 渲染。seek／迴圈／chase／總譜沿用現成管線；未採用 `.chipWrite` 案例與暫存器快照 keyframe。

- **時間網格**：PPQ 1536；每個 driver tick 有自己的 sub-tick 位置，落在所屬中斷結束邊界之前（`position = (irq+1)×S − n + k`），保證同中斷事件全部先送達、包絡 pass 最後跑。
- **SSG 振幅步進**：note on/off/retouch 在送達的 tick 當場步進一步（驅動 (C) pass 語義）；無事件 tick 的步進由 step marker 攜帶。`advanceInterrupt` 不再批量步進。
- **標記協定**（chase 透明的 channel pressure，`Play5.Marker`）：聲道 0–5 上，值 `< 0x40`＝步進該 SSG N tick；`0x40`＝該聲道的 Timer B pass；`0x20`＝先停用（token 走完的中斷，驅動會跳過 pass）。每聲道每中斷一個 pass 標記，迴圈／seek／變速下自動跟著事件走。
- **已驗證的驅動修正**（皆有反組譜依據）：SSG 週期位移是八度+2（0x470A 兩次 `inc`）；音長 < 16 時步進為 0（0x460C）；SSG 無 total==1 fallback（放鍵遺失、殘響凍結）；delay 計數器每個 token 都重載（0x464B 在 legato 檢查之前）；未設 `cX` 以 14 代入。
- **已知近似**：迴圈接點的跨輪 legato 未重現（wrap 會重新 attack 一次）；seek 後 chase 重送的 noteOn 會重起 attack（sustain 音符輕微重吐音），seek 點前的 release 尾巴遺失；強制非 OPNA 後端播放時會收到無用的 pressure 事件（aftertouch 微顫）。
