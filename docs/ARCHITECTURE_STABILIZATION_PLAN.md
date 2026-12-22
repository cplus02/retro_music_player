# Retro Music Player 架構穩定化與精簡計畫

建立：2026-12-22｜規劃起點：v1.8.1（`0c1bb8f`）｜狀態：13/13 工程項目完成，實機驗收限制見文末

**優先順序：穩定性 → 可維護性 → 速度。** 先保住現有播放結果與使用者資料，再讓每個功能有明確的修改位置。檔案數、行數和新增抽象層數都不是成功指標。

**下一步**：發版前人工抽聽並做實體裝置切換、睡眠喚醒與 GUI／TUI 操作。以下勾選指本輪程式與自動化驗收，不代表已做硬體認證。

## 範圍與約束

- 保留現有音源、公開 API、GUI／CLI／TUI 行為、曲庫與設定格式。這輪不新增合成器、不建立外掛註冊系統、不實作外接硬體。
- 保留未來外接 MIDI 硬體的入口；不要讓事件路由新增「所有目的端必須回傳 PCM」的假設。
- 先沿用既有模組、協調器與測試。優先抽出無狀態邏輯，不為拆檔放寬存取權限、複製可變狀態或增加 Actor。
- 爆音、掉塊、即時執行緒阻塞、記憶體持續成長與資源未釋放都屬穩定性問題，發現時優先處理，不等 P3。

## 工作清單與驗收條件

依序進行。`[ ]` 未完成，`[x]` 已驗收；進行中、受阻或不適用的項目寫入下方紀錄，附原因與下一步。每輪只改一項責任，能獨立回復。

### P0｜先建立安全網

- [x] P0-1 行為與音訊基準：記錄版本、環境、音源與資源版本、取樣率、歌曲識別及設定。涵蓋 GM、GS、XG、MT-32、PLAY5、DK4 與現有音源；記錄播放、跳轉、循環、切換、備援、匯出及資料重開結果。可重現的 PCM 逐位元比較；其餘先量測重跑差異，再訂事件、時序、響度與聽測標準。缺 ROM 或裝置須標記未驗證，ROM 不入庫。
- [x] P0-2 狀態與並行安全：測試快速換曲、連續切換音源與跳轉、暫停換音色、GUI／CLI 交錯操作、取消匯出、裝置移除、睡眠喚醒及結束。驗收：舊工作不覆蓋新狀態，失敗可恢復，無卡死、殘音或持續累積的工作。
- [x] P0-3 責任與依賴規則：核對下表的實際寫入者、呼叫端及例外。以模組可見性、既有 `Scripts/check-architecture.sh` 與行為測試防止跨層操作；列出無法自動驗證的規則及人工查核方式。

**進入 P1 前**：受影響路徑有可重跑的對照資料，既有失敗與環境限制已分開記錄。缺少關鍵驗證就暫停該路徑的拆分。

### P1｜拆分責任，保留狀態一致性

- [x] P1-1 `MIDIPlayerEngine`：保留公開入口與 Actor 對狀態的控制。逐項分離裝置事件、離線渲染準備、載入及播放控制；每次確認狀態轉換、取消與過期結果處理不變。
- [x] P1-2 `PlayerViewModel`：沿用 `TransportController`、`QueueCoordinator`、`ExportCoordinator`、`SettingsStore`。畫面呈現引擎回報，不自行推測播放狀態；GUI、CLI、TUI 對同一操作得到一致結果。
- [x] P1-3 `SongPreparer`：逐步抽出標準判定與音源選擇、路由、事件與循環、歌詞及樂譜建構。用相同輸入比對音源選擇、事件順序、時間軸、跳轉還原與顯示資料。
- [x] P1-4 音源與資源生命週期：沿用 `BackendFactory` 與既有資源管理元件。明確定義準備、切換、失敗回復及釋放；驗證新音源失敗時舊音源仍可用，過期工作不得接管或釋放使用中的資源。
- [x] P1-5 即時音訊與背景工作：查核渲染回呼、音源 Worker、匯出與裝置重建的停止順序。重複載入、切換、停止後資源不持續增加；既有即時零配置測試通過，沒有新增阻塞或檔案 I/O。

### P2｜精簡重複邏輯與維護成本

- [x] P2-1 重複與失效程式：核對呼叫端與相容性需求後再刪除。只合併語意相同的規則，保留不同 MIDI 標準與音源的必要差異。
- [x] P2-2 錯誤與診斷：保留原始原因，統一錯誤分類；損壞歌曲、資源缺少、裝置失效在 GUI 與 CLI 均能辨識並採取正確回復動作。
- [x] P2-3 設定與持久化：釐清 UserDefaults、JSON、SQLite 的寫入責任，不強制合併。驗證舊資料可讀、重開後結果一致、寫入失敗不破壞原資料。
- [x] P2-4 目錄與命名：依已確認的責任調整，不混入行為變更。MU-2000 等例外先記錄依賴原因，不為目錄一致而搬動；建置、資源定位及架構檢查通過。

### P3｜只處理已量測的效能瓶頸

- [x] P3-1 比較相同環境下的載入、匯出、搜尋及 CPU 使用率。只有可重現、影響使用者的瓶頸才改；保留改善前後數據並重跑安全網。沒有值得處理的瓶頸就記錄結論，不做最佳化。

## 狀態責任對照（P0-3 已核對）

| 狀態 | 唯一決策者 | 其他層的責任 |
|---|---|---|
| 目前歌曲、播放狀態與載入世代 | `MIDIPlayerEngine` | 介面送出意圖、讀取回報 |
| 佇列與下一首 | `QueueCoordinator` | 引擎回報歌曲結束，不自行維護清單 |
| 使用者偏好 | `SettingsStore` | 區分偏好值與實際生效值 |
| 使用中音源與資源 | 引擎內的音源生命週期管理 | 工廠負責建立，切換與釋放由同一處協調 |
| 即時渲染狀態 | 每個 `EngineRenderCore` 實例 | 即時與離線各自持有，不共享可變渲染狀態 |
| 匯出工作 | `ExportCoordinator` | 使用開始時的設定快照，處理取消與清理 |
| 畫面呈現 | `PlayerViewModel` | 不維護第二套播放狀態機 |

## 每輪驗證與追蹤

1. 記錄工作 ID、變更範圍、起始版本與回復方式。先重現原行為，再補缺少的測試。
2. 依影響範圍選測。起點：`Tests/MidiEngineKitTests/FacadeStateMachineTests.swift`、`Tests/MidiSequencerTests/AudioRegressionTests.swift`、`Tests/MidiSequencerTests/RealtimeZeroAllocTests.swift`，以及 `Tests/MidiPlayerAppTests/` 的控制與佇列測試。
3. 每輪確認建置、相關測試、`bash Scripts/check-architecture.sh` 和受影響的基準比較；階段結束執行完整測試及必要的實機聽測。記錄命令、結果、差異與未測原因。
4. 非預期差異先停止，找出原因或回復本輪，不直接更新基準掩蓋問題。驗收後才勾選工作，更新文件頂端狀態與下一步。

| 日期 | 工作 ID | 狀態 | 變更／驗證證據 | 下一步或阻礙 |
|---|---|---|---|---|
| 2026-12-22 | 規劃 | 已建立 | 僅建立追蹤文件，尚未執行重構基準 | P0-1：盤點既有測試、參考曲目與可用資源 |
| 2026-12-22 | P0-1 | 基準已建立 | 原版 Release 1,581 項；平行 7 項失敗、序列 2 項失敗。原版與新版分開建置、分開輸出，未更動正式安裝。 | 九組 WAV 見下 |
| 2026-12-22 | P0-2、P0-3 | 已實作 | 舊候選不得清掉新工作；重疊跳轉、卸載逐筆歸還回執。新增佇列所有權檢查。 | 區分模擬與實機 |
| 2026-12-22 | P1-1、P1-4、P1-5 | 已實作 | `ActiveSong` 組合渲染資料與遙測；停止確認後在同一獨占區更新曲目與 SysEx。切出 MT-32 清除 gate，卸載於控制端解除 MIDI、音訊與排程引用。 | 弱參照、拒絕提交與零配置測試 |
| 2026-12-22 | P1-2、P2-2、P2-3 | 已實作 | `QueueCoordinator` 接管還原與插播；指定段落不跨請求共享。CLI 回傳 GUI 相同的載入錯誤。磁碟寫入成功才清除未存標記或開新清單。 | 重複寫入失敗、重開與壞檔測試 |
| 2026-12-22 | P1-3、P2-1、P2-4 | 已實作 | `SongPreparer+Events` 與 `+Presentation` 分離事件和顯示資料。索引及播放共用檔案預算和標準表；拆出初載音源判斷。`PlaybackPresentation`、`Export/ExportTarget` 不再依附 ViewModel。 | 初載判斷與熱切換不強制共用 |
| 2026-12-22 | P3-1 | 不做速度優化 | 見下方交錯量測。未發現值得再增加並行或快取的證據。 | 不作加速承諾 |

## 本輪驗收紀錄（2026-12-22）

### 為何這樣拆

- `MIDIPlayerEngine` 保留可變狀態、裝置事件與控制命令；`ActiveSong` 只由已備妥的值產生資料。裝置事件會同時改變裝置可用性、播放狀態及重新掛接工作，另建持有者只會複製狀態。即時與離線各自持有渲染實例。
- 首次載入有完整 XG reset 順序，熱切換只有已採用的標準表，兩者不能直接合併。MU-2000 依賴 `CMU`、整曲預備和 Worker；留在 `MidiEngineKit`，不讓 `MidiAudio` 反向依賴具體音源。`MidiPlayerAppKit` 仍可用 `MidiAudio` 的匯出與分析功能，開發用 `midi-cli` 可直接測底層。
- `Scripts/check-architecture.sh` 只檢查依賴及可辨識的呼叫形式；執行緒安全由行為測試補足。沿用 `RuntimeGate`、共用 `pumpUntilDone`，避免短曲在固定等待期間被加速播放到結尾。MP4 與轉檔暫存清理只核對該測試自己的目錄，不依賴其他工作是否正在匯出。
- 純偏好、清單與歌曲偏好保留原本 UserDefaults、JSON、SQLite 格式。明確區分快取的錯誤文字與這次寫入結果：原子寫入的暫存 UUID 每次可能不同。

### 重跑基準

環境：Apple Silicon、macOS 27 系列、Swift 6.4.4、Release。以 `git archive 0c1bb8f Package.swift Sources Tests` 在獨立暫存目錄重建舊版，沿用同一組 Vendor；兩邊都執行 `swift build -c release --product midi-cli`。ROM 與渲染產物不放入版本庫。

- 全測：`swift test -c release`；序列對照：`swift test -c release --no-parallel`。額外檢查：`bash Scripts/check-architecture.sh`、`python3 Scripts/check-i18n.py`、`git diff --check`。
- 每個版本用 `midi-cli render <曲目> -o <新檔> --backend <ID> --format float32 --max-seconds 6`。48 kHz、立體聲；使用 `TestData/Licensed/generated/standards/<標準>_demo.mid`。OPNA 用 `Tests/MidiEngineKitTests/PauseResumeSoundingNotesTests.swift` 的 `OPNASongs.play5()` 與 `.dk4()` 寫成 `.M`，不拿普通 GM 的靜音結果當作證據。
- FluidSynth 指定 `--sf2 Vendor/SoundFonts/GeneralUser-GS.sf2`（SHA-256 `9575028c7a1f589f5770fccc8cff2734566af40cd26ed836944e9a5152688cfe`）；FM 使用內建 `dmxopl.wopl`（`f2e7fb4b644f26f0650b41b8f7d324dedd86c420d14d156f4bae9a1e58be9161`）。MT-32 指定 `--mt32-rom <本機目錄>`；MU-2000 以 `-MU2000ROMDirectory <Imported 目錄>` 指定通過內建指紋檢查的資源。未指定時本機舊 `rom` 目錄不完整，不得將備援算成 MU 測試。
- 兩版本用 `cmp` 比完整 WAV，再用 `ffmpeg -af volumedetect` 檢查非靜音。下列雜湊只適用於本次環境；系統 Audio Unit 或音色資源不同時，先在相同環境重建舊版，不得直接覆蓋預期值。

```text
0bbd029d1812510492f148520d8792850c06b436e05d389348ca404be38cc950  au-gm1.wav
0d0c12eee5f2bc8326b10dcc8e3eb62d45ed392a23eaf0fed735b8a4b6d4a0aa  fluidsynth-gm1.wav
5eed0c3d760a26b56ce86a44faaa25cbd6b7c52ce838cf4b2a2561a6fe4d901c  fluidsynth-gs.wav
757285e58ca4b3f07989f248f9b9b212198d0bea4151fad9f464936c9f9dd619  fluidsynth-xg.wav
ad7eb32cb10fb5f8f9d8de62a61bcfef8eeedd4771a8a9c81de7b9c7aad652f3  mt32-mt32.wav
777f391ab0b02cf7724a7403bfa006d6011b5cab82236c94364ee212e56e2c03  mu2000-xg.wav
4e9dee42eefa3b5fc32ea733e6375f12b332e0f35bf4db85a45a2c006193ee71  opna-dk4.wav
4c799ed8f9da873ba01a55104599811fbd2f85363b2b2d9a91411a1978881cdd  opna-play5.wav
64e5ebbf9e7a9b28c650ed9a45e349ae00272b408e9445af10e74f3ceec9ba34  ymf262-gm1.wav
```

### 行為及效能證據

- 隔離 `--acceptance-root`、`RMP_ACCEPTANCE_ROOT`，搭配同版 `rmp`：靜音後播放 Joplin、暫停、跳至 1 秒、另存清單、停止。重開仍讀到同名清單一首，`telemetry` 回傳聲道陣列。沒有修改正式安裝或發布版本。
- `midi-cli fuzz-batch loadseek`：GM1、GM2、GS、XG 各四次，固定 FluidSynth。交錯跑四輪，每版 64 次載入，每次七次跳轉，未見 `ERR` 或 `SEEKERR`。每輪總時間中位數舊 1.455 秒、新 1.31 秒。另以 `fuzz-batch live --seed 1222` 各跑八首，檢查 `OPERR` 和 `DONE`，不只看退出碼。
- `TestData/Licensed/commons/joplin_wall_street_rag.mid`：舊新交錯六輪，`inspect` 輸出一致；30 秒 FluidSynth Float32 WAV 每輪一致。`/usr/bin/time -p` 實際時間中位數舊 0.750 秒、新 0.755 秒，使用者 CPU 時間中位數皆 0.43 秒。搜尋模型及實作無差異；Release 等效 `-O` 獨立純搜尋一萬筆假資料，100 筆命中，暖機後五次 10.4–10.7 ms。這些是單機觀察，不是保證值。
- T10 靜音尾段計時比值曾在全測達 1.528（限值 1.5），單測三輪為 1.004、0.997、1.010。沒有改門檻或 DSP 演算法。既有 20 則音訊測試 warning 為暫停／復播測量紀錄，與原版同數。

### 最終結果與回復

- 最終 Release 平行與 `--skip-build --no-parallel` 各通過 1,601 項（227 + 597 + 252 + 145 + 380），較原版增加 20 項。兩輪各 20 則既有量測警告；原版序列失敗為 `doesNotDisturbPlayingEngine`、`loopFoldResumesAndWraps`。最終平行 T10 比值 0.992。九組完整 WAV 與舊版逐位元一致。架構八條、三語 840 鍵、`git diff --check` 通過。
- 隔離無視窗 App 連續 40 輪：靜音播放 Joplin → 切換 YMF262 → FluidSynth → 停止 → 清空測試佇列並卸載。每步檢查 CLI 結果，卸載後 0.2 秒取 `ps -o rss=`。第 10、20、30、40 輪為 135328、137552、137568、137744 KiB，最後五輪端點相同。未見每輪等量累增；不能排除長時間或其他音源的洩漏。
- 人工審查時沿 `noteDeviceEvent`、`noteTransportUpdate`、`commit` 檢查每個等待點後的歌曲世代及回執歸屬。`AudioEngine.stop` 由控制端停止 AVAudioEngine；`MU2000Backend.deinit` 經 `rmp_mu_close` 進入 `CMU/Bridge.cpp` 解構，會等待 Worker，因此不可讓最後一個引用在渲染回呼釋放。匯出取消要同時查工作結束與輸出目錄。這些不是文字掃描可證明的性質。
- 回復時依控制與持久化、歌曲準備、引擎與渲染交接三組分別比對 `0c1bb8f`，成對回復呼叫端和被呼叫端及其新增檔案，保留其他人的改動。沒有資料遷移。若音訊或狀態不符，先用相同資源重跑舊版和失敗案例，不調整原雜湊。

### 驗收邊界

裝置遺失、睡眠與喚醒使用測試接縫；沒有實際拔除音訊設備、讓使用者電腦睡眠、操作真實曲庫或進行人工全曲聽感驗收。無視窗 App 及 CLI 已實測，GUI／TUI 透過共用服務與資料測試，不等同逐畫面操作。獨占區逾時不得無鎖修改；若命令未回覆，不能假設仍在使用的資源已回收。不得將這些情境標成實機通過。
