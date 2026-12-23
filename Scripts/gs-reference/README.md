# GS 插入效果離線基準

## 88emu SC-88Pro 音量與時間複測

先建置 Release `midi-cli` 與自備 `88EmuCli`、SC-88Pro ROM（不隨附）。`coverage.ts` 從根目錄執行，輸出兩個 MIDI、各引擎 0／1 WAV 與 `results.json`：

```sh
out=$(mktemp -d)
for kind in drums level keys efx; do
  bun Scripts/gs-reference/coverage.ts "$out/$kind" "$emu" "$roms" "$kind"
done
```

`drums`：11 個逐鍵 NRPN 各測 36／38／42 三鍵；`level`：這三鍵分別從 127 對照 16、32、48、64、80、96、112、127；`keys`：35–81 號標準鼓組力度 64／112；`efx`：64 型預設，PC 115 開關對照。探針順序見輸出 JSON。僅同一音源內做差，再比較各音源的相對值，不能視為實機或全音色驗證。

`bun Scripts/gs-reference/timing.ts ROOT` 讀取單一引擎的 304 組配對，輸出左右聲道起音與峰值時間（ms）及雙聲道能量比（dB）。每個子目錄放 `0.wav` 和 `N.wav`（移除引擎前綴），立體聲 Float32。上述四項 N=1。`chorus.ts` 的 `c32/c64/c127` 用 PC 115、N=32/64/127，`c12` 用 PC 12、N=64；`reverb.ts` 的 `p0/repeat/p13/p75/p115` 用 PC 0/12/13/75/115、音高 72、N=127，`k0/k12/k115` 用 PC 0/12/115、音高 60、N=40。以相同 MIDI 分別重新渲染原參考與 RMP 校準前後，保留各自取樣率。起音按各聲道 −30 dB 相對峰值判定，濕聲忽略乾聲起音前的舊尾音。峰值可能因取樣或尾音不同而跳動；不可將模擬器開機的固定時間差當成需加入播放器的延遲。

## 插入器軟體基準

直接執行 [spessasus/spessasynth_core `4a6935c`](https://github.com/spessasus/spessasynth_core/tree/4a6935c3fedc48eb47b378d462e4bd26529c7779/src/synthesizer/audio_engine/effects/gs/implementation)（Apache-2.0）的獨立立體聲處理器。這是**軟體參考值**，不是 SC-88Pro 硬體錄音，也不含音源、系統效果、send、控制器或播放混音。僅供開發比對，不需 SwiftPM、npm install 或網路。

## 執行

在本專案根目錄執行，`ref` 指向已備妥的上游原始碼根目錄（含 `src/`）。使用 Bun 1.4.5 驗證；腳本先核對 `src/**/*.ts` 的路徑與內容指紋，無須 `.git`，不修改上游。

```sh
ref=/path/to/spessasynth_core
out=$(mktemp -d)
bun --no-install Scripts/gs-reference/measure.ts --source "$ref" \
  --raw-dir "$out/raw" > "$out/metrics.json"
```

只需要 JSON 時省略 `--raw-dir "$out/raw"`。指定時該子目錄必須尚不存在。只在指令成功結束後取用結果；失敗時原始檔可能不完整。可用同一 Bun 和來源再跑一次（省略 `--raw-dir`），將 stdout 存到另一個檔案，用 `cmp` 檢查是否一致。請勿提交產物。

## Swift 比對

同一個終端機接著執行下列指令，透過 `GSInsertion` 比對 SC-88Pro 64 型號 × 4 取樣率 × 預設與改值，共 512 組。每種取樣率重用同一埠，確認型號清單完全相符；Thru 在播放器中為原音旁路，不比照上游衰減。

```sh
RMP_GS_REFERENCE="$out" swift test -c release --no-parallel --filter GSInsertionReferenceTests
```

未設 `RMP_GS_REFERENCE` 時不執行這項離線測試。比較的是原生插入器的輸出與參照，不含最終混音、音色庫與真機。

每種取樣率（32000、44100、48000、96000 Hz）共用一份輸入。每個檔案長 2 秒，無檔頭，**little-endian Float32，L0、R0、L1、R1…**，共 `2 × sampleRate × 8` bytes。浮點峰值可能超過 1，不裁切或正規化。`type` 是 `(MSB << 8) | LSB` 的 4 碼小寫十六進位，不是手冊序號。

| 檔名 | 每個取樣率 | 用法 |
| --- | ---: | --- |
| `input-48000.f32le` | 1 | 直接讀取，避免不同平台重算測試訊號的誤差 |
| `output-48000-0111.f32le` | 65 | 選擇型號、重設至預設值後處理；含 Thru `0000` |
| `changed-48000-0111.f32le` | 64 | 重新初始化，第一幀前再設定 `effects[].probe.index`、`value`；Thru 無參數 |

共 520 檔。每次用全新的處理器及延遲記憶體，`reset()` 後連續以 128 幀分塊，末塊只算剩餘幀。不要把 `defaults` 逐項寫回：選擇型號與逐項寫入可能有不同的初始狀態。Thru 仍有 `(127/128)^4` 的輸出增益，並非直接複製。

輸入從第 0 幀左聲道 `+0.75`、第 17 幀右聲道 `-0.5` 脈衝開始；約 25 ms 到 0.5 秒加入左右不同的雙音與固定種子的雜訊，其後靜音 1.5 秒觀察尾音。精確公式見 `measure.ts` 的 `stimulus()`。

## MIDI 端對端驗證

```sh
swift build -c release --product midi-cli
bun --no-install Scripts/gs-reference/render.ts "$out/midi"
```

輸出資料夾須尚不存在，並需 `Vendor/SoundFonts/GeneralUser-GS.sf2`。腳本固定音色與音符時間，比對 FluidSynth 原音 WAV 的 Float32 PCM，不比較檔頭。

- 一般聲部：不送 SysEx，僅以 `--standard gs` 指定 GS。省略 CC91 必須等同明確送 40，且 0（關閉）、40、80 三者輸出互異。另以 `--standard gm` 確認省略仍等同 0。
- GS Reset：先送 CC91=0，再重設，輸出須回到 GS 預設。只選 Hall 2 時，在相同 Hall 設定下，省略 CC91 須等同 40、不同於 0。
- Insertion：啟用 Distortion `0111`，固定一般聲部 CC91=0，獨立檢查專用殘響發送（DT1 `40 03 17`）省略時等同 40、不同於 0。未知型號 `7f7f` 在 Part 開關兩種狀態都須保留一般聲部的輸出，分別比對預設與 CC91=0。
- 逐一啟用 64 種型號，檢查輸出有限、非靜音、不等於旁路且互不重複。第 2 引數（例如 `01`）只限制這一步的型號前綴。雜湊不同可檢查接線，不能證明音色正確。

## 本機校正紀錄（2026-12-22）

- macOS arm64、Release、參照 `4a6935c3fedc48eb47b378d462e4bd26529c7779`：512 組共 112,691,200 個 Float32 聲道取樣，最大絕對誤差及 RMS 均為 0。測試允收上限分別為 `1e-5`、`1e-6`，供不同平台的浮點差異使用。
- 當時的 `render.ts` 已確認 64 種型號均產生不同的有效 WAV；該紀錄不涵蓋後來新增的 GS 原廠發送量與旁路對照。
- 本次另比對 GS 系統 EQ、合唱、System Delay 與 CC91 Delay／Panning Delay；不計入上列 512 組。沒有用實體 Roland 音源做校音，也沒有涵蓋所有即時控制器組合。

## JSON 與檢查範圍

- `effects[]`：手冊序號、型號、處理器名稱、20 個原始預設位元組（含保留位置），以及每個非 Thru 型號的一組合法變更 `probe`。`index` 從 0 起算，對應 DT1 `40 03 (03H + index)`，`value` 為十進位資料位元組。
- `rates[]`：取樣率、總幀數、靜音開始幀 `tailStart`、輸入 `input` 及每型號的 `results[].preset`、`changed`。`channels` 依左右排列，`peak` 為絕對峰值、`peakFrame` 為首次峰值幀（從 0 起）、`rms` 為全段均方根、`tailRMS` 只算靜音輸入期間。`deltaRMS` 是改值前後逐樣本相減的雙聲道均方根。
- `sha256` 對應原始音訊完整位元組；跨語言的浮點運算可能不同，建議另比對逐幀誤差及指標，不以雜湊不同直接判定失敗。
- `cases.ts` 依 SC-88Pro 手冊第 4 章與附錄第 176–183 頁獨立列出對照。第 47 號 Rotary Multi 採正文與上游一致的 `03 00`，不採附錄的 `02 0C`。腳本檢查 65 個型號與類別一對一、每率預設值一致、預設波形不重複、樣本有限且非全靜音、Thru 逐樣本增益，並讀回實際參數確認改值有效且波形有變化。這不是所有參數與極值的窮舉測試。
