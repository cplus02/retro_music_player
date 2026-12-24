# FluidSynth 無 ROM 路徑：第一輪數值基準（2026-12-24）

**插值升級（MID／HIGH）經聽測不可聞，不作為 Ultra 訴求；研究方向改為音色庫素材與效果器品質。** 保留 `FluidSynthQuality` 後端選項（預設標準、逐位元不變）與 Standard 固定指紋回歸。現有音色庫、標準播放及匯出程式的行為未改。

## 條件與重跑

Apple M1 Max，專案 d89db099fda5035978344c0776f1a9d2611a4c31，Release；GeneralUser-GS.sf2 SHA-256 `9575028c7a1f589f5770fccc8cff2734566af40cd26ed836944e9a5152688cfe`。本機重現包 `dist/research-uhq-20261224/`（不隨 App 發行）。已分開執行建置、數值、相容與效能腳本；整合入口 `bash dist/research-uhq-20261224/recheck.sh` 需在已備妥 Vendor、CMake 及 Xcode 的專案根目錄執行，會連網取指定開發版來源，在新暫存目錄建置。整合入口僅檢查語法，未再跑完整第二輪建置。單跑 `bash dist/research-uhq-20261224/matrix.sh` 可重測現行函式庫。只取記憶體數值，不讀樂曲、不寫音訊。

## 精度與成本

`accuracy.cpp` 對四種建置的官方內部 `fluid_rvoice_dsp_interpolate_force_mode` 逐一比較，輸入為 16-bit 量化週期數值，256 個分數位置、每位置 64 點、離邊界 32 點以上；以未量化解析值為參考。相對誤差為 10 log10(誤差平方和／參考平方和)，越負越準，含輸入量化誤差。不同於混疊量、整首樂曲的訊噪比或盲聽。強制分派略過整數相位最佳化，未覆蓋循環接縫。四組結果在 0.001 dB 顯示精度下一致（`math.csv`）。

|插值|0.0625 週期/樣本|0.25|0.375|0.4375|48 kHz 核心 p50，兩輪 µs|
|---|---:|---:|---:|---:|---:|
|四階|−62.150|−21.149|−9.727|−5.918|125.4 / 127.4|
|MID|−68.333|−56.898|−29.455|−11.475|481.2 / 484.0|
|HIGH|−83.511|−62.225|−41.757|−19.202|703.1 / 709.1|
|HIGHEST|−86.303|−72.720|−52.304|−40.981|1022.2 / 1037.3|

計時使用 App 內嵌 2.6.4 C API，512 複音上限、64 MIDI 聲道、88 輸出組、4 效果組。固定預設庫 program 0、同一測試鍵、非整數移調。1/16/64 聲道 × 128/256/333/512 幀 × 預設及四種明確選項，每組獨立程序暖機 0.25 秒、量約 1 秒；表列 256 幀 64 聲道，實測平均 63 活聲，非 512 聲壓測。早期共用實例留下聲部的結果已棄用。計時含清緩衝與 process，不含音色載入、事件排程、Swift、ProFX、SharedMixer、裝置。預設與四階 12 組指紋均相符，三種高階 36 組均不同，不代表聽起來更好。

兩輪 `rows.csv`、`final.csv` 均與其他工作並行，前輪零逾時，後輪預設／四階／MID／HIGH／HIGHEST 分別 1／0／0／3／19 個區塊超過幀數除以取樣率。HIGHEST 第二輪 256 幀 64 聲道 p99 達 17.9 ms，超過 5.33 ms。是離線壁鐘時間，不能推論實際掉音數，需獨佔重測。`rate.csv` 固定 5.33 ms、約 2 秒，48→96 kHz 核心 p50（µs）四階 124→221、MID 479→925、HIGH 704→1326、HIGHEST 1019→2037；未含降採樣，未證明升頻改善。

## Reset 與升版

`reset-final.csv`：先設高階再送 `fluid_synth_system_reset`，新發聲指紋全部回到四階；重設後重新指定才復原。單獨 CC121 則保持。App `FluidSynthBackend.reset(port:standard:)` 明確不走全域 reset。四埠分組、重設 basic channel、CC121 和設 melodic 的核心序列，先設與後設的各模式指紋一致。非完整 Swift 重播，不涵蓋已發聲、切歌、seek 或換庫。未來需在建立實例或全域 reset 後套用品質，避免每次 CC 都重設。

GitHub 最新正式版仍為 2.6.4；另測開發分支 `e007fbf1b7d6db09c827a1cc1fb9039d3a2783a7`，非新正式版。兩份原始碼各建乾淨與六補丁版，補丁依序以 `-F0` 套用均無偏移；四庫各通過 128 項公開 API 檢查。開發版循環邊界實作已有差異，不能據此認定可升版。正式庫的 AudioRegression、RealtimeZeroAlloc、SoundFontRuntime、FluidSynthBackend、Emu88Backend 五組 Release 共 86 項通過，未將候選庫接入 App。

## 第二輪：執行緒 CPU 時間、音色庫、接縫、生命週期與 A／B 素材（2026-12-24）

同一 commit、音色庫與函式庫；仍是離線數值實驗，未改播放程式，未做聽測。腳本與原始資料同步放在 `dist/research-uhq-20261224/`。

### 效能：執行緒 CPU 時間

`clean.csv`（90 組）量測期間機器仍有虛擬機器與 Rust 編譯（開始時 175%／96% CPU，見 `clean-load-before.txt`），牆鐘尾延遲與逾期數受搶占污染，不採用。改以 `CLOCK_THREAD_CPUTIME_ID` 重測持續音 program 89（`cpu.csv`，30 組），單位 µs，僅 FluidSynth 核心含清緩衝，不含 ProFX、SharedMixer、Swift 與裝置：

| 活聲部 | 區塊 | 期限 | 四階 p99 | MID p99（max） | HIGH p99（max） | HIGHEST p99（max） |
|---:|---:|---:|---:|---:|---:|---:|
| 64 | 128 | 2667 | 87 | 275（382） | 383（407） | 541（556） |
| 64 | 256 | 5333 | 162 | 522（594） | 738（809） | 1078（1318） |
| 448 | 128 | 2667 | 346 | 1632（1839） | 2653（4411） | 3591（4165） |
| 448 | 256 | 5333 | 649 | 3213（3240） | 4794（5164） | 6992（7411） |
| 448 | 512 | 10667 | 1268 | 6319（6368） | 9604（9739） | 14343（14857） |

MID 在 64 聲部佔期限約 10%，在 448 聲部上限約 60%，沒有區塊超過期限；HIGH 在 448 聲部 128 幀已有區塊超過期限，256／512 幀餘裕不到 10%；HIGHEST 在 448 聲部中位數即超過期限，不適合即時。預設與四階 18 組指紋全同，高階 54 組全不同。64 聲道 × 8 音會觸發 FluidSynth「Failed to allocate a synthesis process」，上限壓測改為 448 聲部；第 9 聲道預設鼓組已改為旋律聲道，故指紋不與第一輪互比。證據僅及 M1 Max，未測最低支援機型與長時間負載。

### 既有測試與訊號鏈

- 改用 MID／HIGH 不會弄壞現有測試：AudioRegression、FluidSynthBackend 等音訊斷言皆為同批渲染的相對比較或寬容差（`AudioRegressionTests.swift:7-9` 明言此設計），沒有 golden 音訊。缺口：沒有測試能偵測標準路徑被意外改變，整合時須為 Standard 加固定指紋回歸。
- FluidSynth 輸出到 SharedMixer 之間全程 Float32，無 Int16／24、無取樣率轉換、無硬截平。+6.8 dB 聆聽補償、效果送量 0.7／0.6、plate 回授上限與 GS 壓縮皆為刻意校準或硬體模擬（`FluidSynthBackend.swift:969-1031`、`PortEffectsUnit.swift:186-187`、`GSDynamics.swift:21`）。瓶頸不在本專案的乾聲路徑。

### 音色庫盤點（`sf2_audit.py`）

GeneralUser GS 2162 個 zone：44.1 kHz 39.3%、32 kHz 10.9%、48 kHz 僅 7.3%、22.05 kHz 7.0%，非 48 kHz 共 92.7%。上移超過 12 半音 21.0%（僅計有 keyRange 者 16.2%），超過 24 半音 14.1%（9.0%）；有效 Nyquist 低於 10 kHz 25.1%（20.6%），最差為 Muted Guitar 89–127、Hammond Organ 105–115、Mandolin、Ukulele（約 105–115 Hz）。68 個循環 zone，13 個循環短於 50 取樣。SF2 2.01 的 sampleID 是 generator 53、sampleModes 是 54。結論：幾乎每個聲部都以非整數比例重取樣（44.1→48 為 1.088），插值影響全部樂器；部分高音域的頻寬上限來自取樣素材，插值無法補回，屬另案。

### 循環接縫（`seam.cpp`）

週期 64 取樣、每週期 4 週期的弦波跨 loop（64..128），256 個分數起點，incr 1 與 1+1/16。最大誤差（16-bit LSB）：四階 19.8、MID 10.5、HIGH 1.9、HIGHEST 1.4；四階在 256 個起點的均值 19.5，未發現接縫特有的尖峰，與同頻率穩態誤差同量級。子代理所報的 k=1 尖峰經核對為 incr=1 時整數相位誤差趨近零的對比效果，不是缺陷。

### 生命週期（`lifecycle.cpp`、`lifecycle2.cpp`）

- `synth.dynamic-sample-loading=1`：MID 輸出與靜態載入逐位元相同，首塊即有聲。
- 單聲道 `set_interp_method(0)` 與全域 `-1` 在只發聲道 0 時指紋相同。
- `fluid_synth_sfreload`、`sfunload`+`sfload` 之後重新發音，與「不重載、重新發音」的對照組 G 指紋相同：重載不會撤銷插值設定。子代理原始 D／E 案例未停舊音而與 B 不同，已由 G 釐清。
- 細節：`sfreload` 成功時回傳新 id；`sfunload(id,1)` 在音色移除後重設所有聲道音色並印 64 筆警告，之後 program_change 會重新解析。

### A／B 素材（`render_ab.cpp` → `dist/research-uhq-20261224/ab/`）

6 個合成場景（鋼琴低高音、弦樂彎音、長笛高音、破音吉他、鼓組、合成鼓）× 預設／MID／HIGH，各 6 秒 24-bit 48 kHz 純乾聲（關閉內建殘響與合唱），不使用任何樂曲檔。整段 RMS 對齊（補償量小於 0.06 dB）後整組共同放大 17.58 dB 至峰值 −3 dBFS。尚未進行 ABX 或偏好測試；只以 RMS 而非等響度曲線匹配。

## 第三輪：聽測結果與方向調整（2026-12-24）

- 官方 MID 插值通過數值、生命週期與本機即時門檻，可作為 Ultra 第一版的候選；HIGH 僅適合 64 聲部以內或離線匯出；HIGHEST 排除即時。
- 下一關：先以 `ab/` 素材做 ABX 與偏好記錄；通過後整合：後端品質選項（預設標準）、Standard 固定指紋回歸、播放／匯出／CLI 共用設定，再接三語介面。音色素材上限另案，不以插值處理。


### 聽測

專案成員以耳機比較 `ab/` 六個場景的預設／MID／HIGH（未盲測、非 ABX），回報「差距很小，基本上聽不出來」。這與數據一致：四階的插值誤差多在 −60 dB 以下，落在遮蔽閾值內，RMS 差異小於 0.06 dB。依計畫停止條件，**不以插值升級作為 Ultra 的訴求，不提供切換 UI、設定或 CLI**。

### 保留的基礎建設（唯一進入程式碼的變更）

- `Sources/MidiBackends/FluidSynth/FluidSynthQuality.swift`：`standard`（上游預設四階）／`ultra`（上游 11 階 sinc），`interpMethod` 供 `fluid_synth_set_interp_method`。
- `FluidSynthBackend.configure(sampleRate:dynamicSampleLoading:quality:)` 在 synth 建立後套用，預設 `.standard`，現有輸出逐位元不變；`BackendBuildContext.fluidsynthQuality` 預設 `.standard`，`LiveBackendFactory` 透傳。SettingsStore、GUI、CLI、匯出設定皆未接。
- `Tests/MidiCompatTests/FluidSynthQualityTests.swift`（5 案）：Standard 固定指紋 `0xED869E8F565100D4` 的回歸守護（2026-12-24 arm64 libfluidsynth 2.6.4 ＋專案六補丁＋GeneralUser-GS 9575028c），補上「無測試守護標準路徑」的缺口；ultra 改變輸出且峰值比 1.0185、經四埠 reset 後保留、預設值為標準。「音色庫重載」案例在 App 內為冪等操作（同路徑不重新 sfload），證明力有限，真正的重載行為以第二輪 `lifecycle2.cpp` 對照組 G 為準。`Package.swift` 的 MidiCompatTests 新增對 MidiEngineKit 的測試依賴。

### 瓶頸重新定位

插值不是可聞的瓶頸。仍能大幅改變聽感的兩個來源：(1) 音色取樣素材與映射：GeneralUser GS 92.7% 的 zone 非 48 kHz、約 20% 的 zone 在高音域的頻寬受限於原始取樣；(2) 效果器（殘響、合唱）與整體混音的品質。兩者都無法靠「把 FluidSynth 設得更準」解決。

### 音色庫聽測結果

專案成員以耳機比較 `ab-soundfont/`，回報 MuseScore_General 在 S3（長笛高音）與 S4（program 29 高音）明顯較好，GeneralUser 在這兩個場景有明顯底噪與悶聲。資料面支持：GeneralUser 的長笛 95–123 鍵 zone 來自 32 kHz 取樣（該鍵的有效頻寬約 14 kHz），底噪則在取樣素材本身。這是本計畫第一個聽得出來的差異，而且來自音色庫而非合成器設定。

### 方向：Ultra 的第一支柱是音色庫與映射

1. 盤點 App 對 GeneralUser 的專屬依賴（gu-recipes 虛擬音色、GS 鼓鍵參數、XG fallback 表、測試前提），評估將 MuseScore_General 列為預設或並列選項的風險。
2. 以公開 API 探測兩套音色庫在 bank 0、128 與 App 寫死 bank 的音色覆蓋差異。
3. 全樂器亮度與尾噪地圖（program × key），找出 GeneralUser 落後的樂器與鼓鍵，作為映射或混搭的依據。
4. App 的音色庫堆疊設定已能載入 SF3（`SoundFontRuntimeTests` 以 MuseScore_General.sf3 驗證），可先用實際樂曲試聽。

候選音色庫以可合法隨附者優先（MuseScore_General 系列與 FluidR3 為 MIT），授權、體積與載入時間另查。效果器品質列為第二支柱，待音色庫方向定案後啟動。

## 第四輪：方向定案、需求盤點與 GeneralUser 設計意圖（2026-12-24）

### 決策（專案成員）

- 停止樂器逐項選音；音色庫以 GeneralUser GS 為底，不整庫替換（MuseScore 在 key 96 有 10 個樂器無聲、GS／XG 延伸不足）。衍生音色庫工具 `build_bank.py`／`verify_bank.cpp` 保留：未替換與音域外路徑逐位元等於 GeneralUser；替換樂器音域內與 MuseScore 差 ≤0.09 LSB（Ogg 解碼四捨五入，無法逐位元）；SF3 loop 點寫回 SF2 必須轉為絕對 frame。
- ProFX 是對 GS／XG 規格的補完，不以「更好聽的殘響」取代；純 GM 的音場殘響已由 SharedMixer 提供。暫不啟用逐曲響度平衡；不做取樣降噪。
- 音色庫授權調研（主要來源查證）：不存在單一「完整 GS＋XG」且可隨附的現成音色庫。Timbres of Heaven 涵蓋最廣但無授權條款；GeneralUser GS 允許修改與用於軟體；MuseScore_General／FluidR3 為 MIT 但僅 GM；Arachno 限非商業；ROM 擷取不可用。

### 需求盤點（`requirements.csv`，660 列）

原生 574（87%）、近似 74、配方 12、缺 2。缺口集中在音效類：XG SFX 旋律（bank 64）42 條 sfxToGM 近似＋7 條配方；XG SFX 鼓組（bank 126）兩套 128 鍵配方與 Pop Latin Kit 缺；XG 鼓組 5 套落回 Standard（Dance、Real Brushes、Break、Power、Real Drums）；GS 效果變化 14 條 gsFamily 近似、2 條配方；XG 樂器變化多為原生。開發提案：以程序化合成（噪音、脈衝、機械、鈴聲、鼓機、引擎、風雨雷水）＋授權乾淨錄音（動物、人聲）＋GU 鼓取樣分層，離線做成衍生音色庫的原生 preset；未開工。

### GeneralUser 音量落差是刻意設計（`gu-author-volume-research`）

作者於 2.0.0 變更記錄明言「Re-balanced the volume of all instruments」，目標是「better emulate the behavior of the Roland Sound Canvas (SC-55 and SC-8820)」；1.5.1 的全域 −2 dB 是為 headroom；另提供 noVel 版本處理以 velocity 控制音量的 MIDI；低取樣率取樣（如 Viola 約 30 kHz）為刻意還原。結論：不做逐樂器音量正規化，那會破壞對 Sound Canvas 的平衡。

附帶發現：作者在 TinySoundFont #96 主張 initialAttenuation 應為每單位 0.4 dB（EMU 硬體相容），而 FluidSynth 的 `fluid_cb2amp` 表為 pow(10, cb/−200)，即每單位 0.1 dB（`gentables/fluid_cb2amp.cpp`）。這會同時影響樂器間相對音量與力度動態範圍，是「重現 Sound Canvas 平衡」的可驗證變數，尚未量測；可與本機 SC-88Pro（88emu）逐樂器、逐力度比較後決定。

## 第五輪：AI 樂器取樣路線調查（2026-12-24）

### Stability AI 條款查核（主要來源）

- [Terms of Use](https://stability.ai/terms-of-use)（適用 Stable Audio 與 API）：「Subject to your compliance with our Terms, we assign to you all of our right, title, and interest (if any) in the Outputs…you own the Output」；限制：「To develop products or services that compete with our Services, including to develop or train any artificial intelligence, machine learning algorithms, or models, or resell our Services」。條款全文沒有「sound library／sample pack」字樣。
- [Community License](https://stability.ai/community-license-agreement)（Stable Audio Open 權重，自架）：免費商用限年營收低於 US$1,000,000 且須向 Stability 登記；「You own any outputs generated from the Models」；輸出不得用於「create or improve any foundational generative AI model」，並須遵守 AUP。
- [Stable Audio Open 發布文章](https://stability.ai/news/introducing-stable-audio-open)：「optimised for generating short audio samples, sound effects and production elements…ideal for creating drum beats, instrument riffs, ambient sounds, foley recordings and other audio samples for music production」。訓練資料為 Freesound；Open 1.0 最長 47 秒、44.1 kHz 立體聲；Open Small 為後續輕量版。
- 結論：以輸出製作音色庫「未被禁止且輸出歸己」，但不是「明文允許 Sample Packs」；須登記、記錄條款版本、於授權清單標註 AI 來源，且訓練資料重現風險由我方承擔。

### 其他服務（curl 查主要來源，JS 頁未取得者標未找到）

- ElevenLabs Sound Effects API：0.5–30 秒，WAV 44.1 kHz 需 Pro 以上；免費方案限非商用；「禁建資料集」條款未找到。
- Google Vertex AI Lyria：每段 32.8 秒 WAV；商用與樣本庫條款未取得。MiniMax、Mubert 有 API；Suno 無官方 API；OpenAI、Amazon 無音訊生成端點。
- 自架模型：DDSP（Magenta）程式碼 Apache-2.0，以 f0 與響度為條件，10–30 分鐘乾聲即可自訓，權重自有；適合長音、起音與噪音成分弱。RAVE 為 CC-BY-NC 且無音高條件，排除；AudioLDM2、Tango 權重 CC-BY-NC，排除；DDSP-SVC 為歌聲轉換，不適用。

### AI 輸出轉 SF2 樣本流程（摘要）

前處理：去殘響、降噪、去直流（高通 20–30 Hz）、保留 2–5 ms 起音、音高校正至 ±50 cents 內（`chCorrection` 僅 ±127 cents）、同層電平對齊、統一取樣率、單聲道化需注意相位。分層：相鄰 root key 差 3–6 半音、力度 3–4 層、zone 重疊交叉淡化。循環：僅持續音樂器，找整數週期並交叉淡化；`loopend` 為最後樣本之後的索引；每樣本後 46 個零點與 8 點保護。驗證：FluidSynth 逐鍵逐力度渲染、頻譜重心與諧波比、接縫連續性、對照 SC-88Pro、試聽。

## 第六輪：initialAttenuation 刻度驗證（2026-12-24）

GeneralUser 作者主張 initialAttenuation 每單位 0.4 dB，FluidSynth 為 0.1 dB（`gentables/fluid_cb2amp.cpp`）。以本機 SC-88Pro（88emu，ROM `Roland_SC_ROM/sc88pro`）與 GeneralUser 在 program 0–127、key 60／84、velocity 40／70／100／127 各渲染 1.5 秒（乾聲：CC91／CC93＝0、reverb／chorus 關閉），取 0.05–1.15 秒 RMS，比較三種版本：

| 版本 | 做法 | 結果 |
|---|---|---|
| GU 0.1 dB | 現況（FluidSynth 預設刻度） | 與 SC-88Pro 相對音量 corr 0.77–0.84（key 60）、MAD 2.7–3.6 dB、128 樂器中 64–87 個在 ±3 dB 內；program 0 四種力度差距 ≤ 2 dB；力度動態範圖中位數 16.7 dB vs SC 20.1 dB |
| GU 0.4 dB（全域） | 實驗 dylib，cb2amp 表乘 4 | 1024 格中 455 格靜音，program 0 在 vel 127 為 −83 dBFS；作者建議的 gain 0.5 在此刻度下不合理，假說不成立 |
| GU 0.4 dB（僅檔案內 attenuation ×4） | 以 sf2lib 改 2617 個 generator（負值 237 個依 FluidSynth 視為 0、81 個碰 1440 上限） | corr 0.28–0.56、MAD 7.2–8.3 dB，明顯較差；8 格靜音 |

結論：FluidSynth 現行 0.1 dB 刻度最接近 SC-88Pro 的相對音量與力度；作者在 TinySoundFont #96 的說法不描述 GU 的實際校準。不改 FluidSynth、不改音色庫。最大個別差異：program 28（Muted Guitar）GU 低 11 dB、45 低 7.5 dB；126、122、13、2、0 高約 7 dB，屬音色庫設計選擇。資料：`dist/research-uhq-20261224/c8/`（levels_fluid.csv、levels_fluid_v2.csv、levels_sc88.csv、analysis.md、analyze.py、levels.cpp）。限制：未測 GS 變化音色與鼓組；SC-88Pro 以 CC91／93 關閉效果，仍可能含硬體內建處理。
