# RMP：SharedMixer v1 接入與 Raw 基準

從 `midi_player` 執行。首次切換至原生效果時先重建 FluidSynth。只有音源規格變更才新增基準，不能用後期混音輸出覆寫原音預期值。

```sh
bash Scripts/fetch-deps.sh
build=$(mktemp -d /tmp/rmpraw.XXXXXX)
shasum -a 256 Vendor/SoundFonts/GeneralUser-GS.sf2
RMP_RAW_STRICT=1 swift test -c release --scratch-path "$build" --filter RawBaselineTests
```

參考版本 `7bb1125ca643407b5d8fc74821aff0b50ec335e4` 加本次測試入口；macOS 27.3 arm64、Swift 6.4.4、FluidSynth 2.6.4，音色庫 SHA-256 `9575028c7a1f589f5770fccc8cff2734566af40cd26ed836944e9a5152688cfe`。嚴格模式鎖定下列 GS 與 Type2 的 SHA-256；跨環境先移除環境變數，檢查情境斷言與印出的數值，再調查差異。

`Tests/MidiSequencerTests/RawBaselineTests.swift` 在 `EngineRenderCore.render` 讀取 `renderBackends` 混合結果，含作品效果與播放淡化，在 SharedMixer、主音量與單聲道 tap **之前**。48 kHz、512 frames/block，依時間串接 L/R 交錯 Float32 小端序，不含標頭、不補償延遲。為沿用原始基準，GS 觀察點含音源結束時最後區塊的補零，但不含後續的效果排空；Type 2 取前 80 塊。這是測試觀察點，不包含等待硬體同步後才決定的靜音，不能當匯出 API。

| 情境 | frames | 絕對峰值 | 雙聲道 RMS | SHA-256 |
|---|---:|---:|---:|---|
| GS 原生 FluidSynth（現行） | 221184 | 0.048436932 | 0.0054909745 | `ad37eda098f15ea77956cedc1f838211e4fc6ebeab4d17cea495509c37e7fd9c` |
| 舊 GS 原音及 cathedral（作品殘響倍率 1） | 221184 | 0.11575844 | 0.0137855344 | `a77b84946c6bb4737d016963c9ee5255548e06463dd86e20bfd5ea310a5d50d2` |
| Type 2 測試正弦波 | 40960 | 1.5 | 1.060697907 | `7b3ed0974a54623ef6c4966910eef47bb2abff4e492035fe733403551aad1226` |
| 舊 cathedral 倍率 0（反例，不是目標） | 137728 | 0.044451524 | 0.0056211493 | `f55e4814dd110571d0b65d729b3024ff8b717fdb92259d3e3dc3e35bbea62017` |

- E21 程式產生 GS reset、Hall 2、CC91、弦樂。0.55 秒放鍵、0.6 秒曲終，曲終一秒後仍有尾音。Type 2 沿用既有雙段測試，在零起算 frame 20137 靜音一格，下一格進第二段；未限幅的峰值可超過 1。兩者都不經檔案解析。
- 舊音場會影響作品。`SoundStageSettings.resolved` 的手動倍率或自動衰減經 `applySongReverbScale` 回寫 FluidSynth 的 `PortEffectsUnit`，改變作品殘響回送，連兩次共有區間的樣本都不同。另一路是舊 `runSoundStage` 後才量 RMS，會影響尾音停止判定；本例倍率 1 時沒有量到長度差，不能推論所有曲目都不受影響。
- FluidSynth 在 GS 新曲與 GS Reset 後，一般聲部的 CC91 實際發送量預設為 40，與明確送 40 相同。只選 Hall 不改變發送量，CC121 也保留發送。明確送 0 會停止新輸入（含音色庫內建發送），不截斷既有尾音。非 GS 標準不套用這項預設。`Scripts/patches/fluidsynth-port-effects.patch` 在原生音符層實施發送控制，另負責逐埠路由與重設。上述 E21 在發聲前已送 CC91=127；預設值另由 `Scripts/gs-reference/render.ts` 驗證。
- GS Plate／Delay、GM2 Plate 使用 `PortEffectsUnit` 替代原生殘響。GS Delay／Panning Delay 採回授延遲與左右抽頭；與 CC94 的獨立 System Delay 分開。GS 合唱 4–7、GM2 合唱 4–5 或需要特殊控制與回送時改走 CC93 替代處理。支援 Chorus → Reverb、Chorus → Delay、Delay → Reverb。XG 的 CC94 不當成 GS Delay。GS 雙頻 EQ 預設 0 dB 旁路。
- GS Insertion 依作品的型號與 Part 開關啟用，每埠將指定聲部合併送至同一組效果器。啟用後使用獨立的殘響發送（DT1 `40 03 17`，預設 40，送 0 關閉），不沿用一般聲部的 CC91。未指定、Thru 或未知型號保留原聲部及其發送路徑。支援 SC-88Pro 64 種型號、20 個參數位址與效果回送。這些是作品效果，包含在原音匯出，不經 SharedMixer 校正。S-MU2000 不經這條路徑。
- [離線比對方式](../Scripts/gs-reference/README.md)：以 SpessaSynth Core 為軟體參照，不代表實機完全相同。EFX 支援直接寫入參數及兩組 Control Source／Depth（CC1～95、通道觸後、彎音輪），由分配到插入效果的聲部驅動。
- GS Reverb Pre-LPF 僅濾除送進殘響的高頻，預設 0 旁路；作品明確選擇 GS Macro 時載入該預設的濾波值。鼓組逐鍵參數在 FluidSynth voice 層套用，未指定的鍵不加偏移。1D／1E／1F 按比例調整聲部發送量，GS 同鍵合唱與延遲以最後設定為準；不把 XG Variation 當成 GS Delay。原生 Hall、合唱及其他未替代的 FluidSynth 處理不宣稱與參照相同。
- 嚴格模式使用現行 GS 和未改變的 Type 2；舊 GS 僅供比較。另在 GS 開啟 EQ、殘響和串音後比對受保護路徑的輸入。舊倍率 0 只是歷史反例，不是預期值；啟動時不讀舊音場設定，也不改寫音源的作品效果。

## 接入後的輸出規則

- 原音觀察點與尾音判定之後，播放、一般及耳機版匯出才套用[各音源固定電平補償](../TestData/Licensed/README.md)，接著進入 SharedMixer。左右聲道乘同一倍率，並非逐曲正規化。

- `Packages/SharedMixer` 是從共用庫產生的離線 SwiftPM 來源套件。不可直接改它；依 `Scripts/deps.lock` 的說明重新產生與鎖版，執行 `bash Scripts/verify-shared-mixer.sh`。每個播放、匯出實例各自持有一個處理器；初始化或執行失敗不改送 Raw。
- 播放固定走保護路徑。`mixerSettingsV1` 存十段 EQ、殘響比例、寬度與耳機交叉混音；預設為平坦、0%、100%、關閉。主音量獨立，由共用庫在限幅前處理。重設聆聽效果不會關閉限幅、清除作品本身的 GS / XG 效果或改變播放音量。
- 匯出畫面預設「一般」，套用當下的 EQ、殘響與寬度；只有「耳機版」套用交叉混音。「原音」略過音源電平補償及整個後期鏈，包括限幅。三者均不套用播放器音量，整批沿用開始時的快照。原音可能超過 ±1，要保留峰值請選 32 位元浮點 WAV，整數或轉碼格式仍受編碼限制。
- 先以未處理訊號判斷作品釋音，之後才排空共用庫。兩者共用庫回報的 4 秒尾音上限，另排完固定延遲；作品釋音仍依 Sequencer 子區塊判定。匯出略過開頭延遲，僅寫有效前綴，時間上限以實際寫入幀數計。暫停凍結排空；跳播、換歌與段落硬切清空舊狀態。排空中 v1 不接受新設定，保留最後目標供重設時套用。
- 進一步驗證：`RMP_RAW_STRICT=1 swift test -c release --no-parallel --filter 'RawBaselineTests|SoundStageChainTests|SoundStageZeroAllocTests|OfflineExporterTests|MixerPersistenceTests|listeningMixExportModes'`。
