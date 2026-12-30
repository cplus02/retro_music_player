<p align="center"><img src="Design/AppIcon/AppIcon.iconset/icon_256x256@2x.png" width="128" height="128" alt="Retro Music Player logo"></p>

<h1 align="center">Retro Music Player</h1>

**[繁體中文](#繁體中文)** ｜ **[日本語](#日本語)** ｜ **[English](#english)**

---

## 繁體中文

> 把 1990 年代的音源機請回來，放進現代的 macOS 介面。

Retro Music Player 是給老 MIDI 音樂的播放器。它不把 MIDI 當成「一段音訊」，而是當成一份樂譜加上一組音源設定：同一首曲子交給不同的音源機，聽起來就是完全不同的世界。

### 畫面

**[2.2.3](https://github.com/cplus02/retro_music_player/releases/tag/v2.2.3)｜減少強音爆裂聲，曲末殘響期間仍可調整音量與音場。** CM-32L 與 MT-32 2.x 改用 Clean DAC，重音不再因硬體數位折返而爆裂；曲末殘響尚未消失時，主音量與音場仍可即時調整。

| 畫面 | 看點 |
| :---: | --- |
| ![音色與音場：殘響 0%、立體寬度 100%、耳機交叉混音關閉](Assets/Screenshots/settings-soundstage.png) | **設定 → 音色與音場。** 展開「十段細調」調整 EQ，或調整殘響、立體寬度與耳機交叉混音。終端播放器按 `g` 開啟音場面板。 |
| ![播放清單與待播佇列](Assets/Screenshots/playlist-queue.png) | **播放清單與待播佇列。** 左側依合成器種類分類，右側是這次的待播順序；每首曲子都標出使用的音源與長度，可以直接雙擊切換。 |
| ![MT-32 自訂音色播放中的琥珀色 LCD 與總譜](Assets/Screenshots/mt32-custom-timbre.png) | **MT-32 自訂音色播放中。** 套用同資料夾的 `.syx` 或曲目內嵌的自訂音色時，LCD 與總譜會標示「自訂音色」，琥珀色主題呈現另一種年代的質感。 |
| ![一般設定與軟體更新](Assets/Screenshots/settings-general.png) | **一般。** 調整主音量、略過曲首空白、文字編碼與空聲部顯示，也能手動或每天自動檢查 GitHub 正式版。可選擇在滑鼠停留於曲名時顯示完整檔案路徑（預設關閉）。 |
| ![2.0.0 關於與授權](Assets/Screenshots/settings-about.png) | **關於與授權。** 查看版本、原始碼連結及第三方授權全文。2.0.0 重包版的清單已列出 SharedMixer 與相關元件。 |
| ![跳過短曲](Assets/Screenshots/short-skip.png) | **跳過短曲。** 播放列可設定跳過 N 秒以下的曲目，支援播放清單記憶與系統預設；短曲在待播清單中會輕微淡化。 |

### 設計取向

- **每一種音源都當真的做。** GM/GS、FM（OPL3）、MT-32、PC-98（OPNA）不是取樣拼貼，而是各自驅動對應的合成器，保留每個年代的音色個性。
- **聽到的和看到的一致。** 總譜、復古 LCD、播放頭與時間顯示都跟聲音對齊，不是裝飾。
- **老檔案能開、能聽、能帶走。** 從 `.mid`、`.rmi`、`.kar` 到 PC-98 的 `.m`，ROM 匯入支援 ZIP/7z，聽完還能匯出成音檔或影片。

### 特色

1. **多種復古音源，一個 App。** GM/GS、FM（OPL3）、MT-32、XG（MU-2000）、PC-98（OPNA）可手動指定，也能依曲目自動選擇。
2. **支援自訂音色。** MT-32 曲目可以搭配自訂音色（`.syx` patch bank），套用時總譜與 LCD 會標示「自訂音色」。
3. **PC-98 原生支援。** 直接播放 PLAY5 與 DK4（`.m`）曲目，走 OPNA 音源。
4. **真正的即時總譜。** 五線譜、播放頭、正在發聲的音符會發亮，捲動對齊螢幕刷新（vsync），不是慢半拍的預覽圖。
5. **復古 LCD。** 資訊面板、點陣頻譜、綠與琥珀兩種主題，把 90 年代的質感留下來。
6. **聽完可以帶走。** 匯出 WAV、FLAC、M4A、ALAC、AIFF，或把畫面錄成 MP4 影片；支援批次匯出。
7. **像 Apple Music 一樣順手。** 完整鍵盤熱鍵、待播佇列、搜尋、拖放與播放清單管理。
8. **原生、乾淨、單一檔案。** 以 Swift 6 與 SwiftUI 寫成，不依賴 Homebrew，一個 DMG 就能安裝。
9. **樂器浮窗。** 播放時可追蹤單一聲部的音色、控制與效果，只讀，不改聲音。
10. **跳過短曲。** 播放列可設定跳過 N 秒以下的曲目，支援播放清單記憶與系統預設；短曲在待播清單中會輕微淡化。

**播放清單資料夾（playlist folder）。** 播放清單可以放進資料夾，最多兩層；原本就有的播放清單留在根目錄，照常使用。側邊欄的加號按鈕仍是新增播放清單，資料夾按鈕則是新增資料夾；可直接拖曳播放清單或資料夾到資料夾列移入、拖曳到列間或底端排序或拉回根目錄，點擊箭頭或雙擊資料夾名稱可收合與展開。資料夾可以播放裡面所有歌曲、把內容往上移（flatten），或刪除其中的播放清單——音樂檔案本身不會被刪除。舊版 App 會忽略資料夾歸屬，若退回舊版使用，可能遺失播放清單原本在哪個資料夾。終端機可用 `rmp playlist folder list`、`create`、`rename`、`delete --mode flatten|delete`、`play` 管理資料夾，並以 `rmp playlist move-to-folder` 移動播放清單；`rmp playlist list` 現在會包含 `parentFolderID`。

### 音量校準與匯出

- **音源電平。** [量測方法與各音源補償值](TestData/Licensed/README.md)以 −27 LUFS 為參考。FluidSynth、專業版 YMF262、S-MU2000、MT-32（依 ROM 機型分 1.x／2.x／CM-32L）、Apple DLS、OPNA 的 PLAY5 和 DK4 各用固定增益。不同曲目與音色庫仍會有音量差異。

- **逐曲響度平衡（選用，預設關閉）。** 開啟後每首曲子的整體音量會對齊到 −18 LUFS。量測在播放時於背景完成並記錄到 `~/Library/Application Support/MIDIPlayer/loudness-cache.json`，第一次播放不增加載入時間、當次也不會變動音量，下次播放才套用。曲目之間原本的相對音量會被改寫，要不要開由你決定。

- **峰值上限。** 播放與匯出共用同一條聆聽鏈，輸出套用 **−1 dBFS 真峰值**天花板：原本會撞到 0 dBFS 的峰值保留 1 dB 的 inter-sample 餘裕，降低 DAC 重建時的削波。低於天花板的訊號逐位元不變，所以多數曲目聽不出差別。

- **播放。** 首次使用及重設時，EQ 平坦、殘響 0%、立體寬度 100%、耳機交叉混音關閉。升級保留已儲存的設定。曲末殘響尚未消失時，仍可調整主音量與音場；關閉殘響會讓尾音提早淡出。音場關閉時仍保留音源支援的作品效果、電平補償與限幅保護。

- **後期混音。**「一般」不含交叉混音，「耳機版」包含交叉混音；「原音」略過電平補償、SharedMixer 與限幅。三種匯出都不套用播放器主音量。要保留超過 0 dBFS 的原音峰值，請用 32 位元浮點 WAV。

### 音源一覽

| 音源 | 聽起來像 | 需要什麼 |
|---|---|---|
| GM/GS 音源 | 現代的一般 MIDI | 內建 SoundFont（可自訂堆疊） |
| FM 音源 | 90 年代遊戲的 FM 音效卡 | 無 |
| MT-32 音源 | 經典 Roland MT-32 | 自備 ROM |
| PC-98 音源 | 日本 PC-98 的 OPNA | 無 |
| 系統內建音源 | macOS 的備援音色 | 無 |
| XG 音源（MU-2000） | Yamaha XG 音源模擬 | XG 自動使用 S-MU2000 核心；需自備 MU-2000 ROM |

支援的曲目格式：`.mid`、`.midi`、`.smf`、`.rmi`、`.kar`、`.m`（PLAY5、DK4）。

補充說明：[效果器與 MIDI 控制指令報告](docs/EFFECTS_AND_MIDI.md) 收錄各音源的處理方式、ProFX 備援範圍、未支援指令與 SC-88Pro 校準數據。

**逐曲播放音源。** 在播放清單或佇列列上右鍵「指定播放音源 ▸」可一次多選，不必先播放該曲；控制面可用 `track source <ID> [sourceID|auto] [--save]` 查詢、設定或清除（不給值回報已存指定與目前可用清單；給值即儲存；`auto` 明確清除），規格面為 `track standard <ID> ...`。指定規格與指定播放裝置互斥，每列只有一個有效指定，最後寫入者生效：寫入裝置會取代該列的規格指定，寫入規格也會取代裝置指定；選「自動」是明確寫入自動，不會復活較舊的逐檔預設。指定存於該列本身（播放清單文件或待播工作階段），只作用於該列，不改寫全域音源選擇。同一檔案可重複加入清單，每列各有獨立身分與指定；待播清單是清單列的獨立副本（新身分、保留當時的指定），改佇列列不會回寫清單列，反之亦然。舊版沒有逐列指定的檔案仍可讀：只有該列沒有明確指定時，才依內容雜湊的逐檔預設解析（裝置優先於規格），改名或搬移檔案後仍沿用；速度與曲內循環仍是逐檔設定，不因列指定而改變。可用清單只列當下可用的 FluidSynth、FM、MU2000、系統內建音源，以及已驗證的 `emu88:<機型>`／`mt32:<機型>`（不列裸 `emu88`／`mt32`）；OPNA 僅自動路由 PLAY5／DK4 曲目、CoreMIDI 尚未實作，都不在清單內。列表只顯示一組共用徽章，且只反映該列目前那一個有效指定：播放清單／音源分類全自動時只有原分類圖示＋名稱，只指定規格時是圖釘＋原分類圖示＋名稱、沒有音符，指定播放裝置時只顯示 ♪（music.note）＋裝置名（先截斷，完整文字保留在 hover 與 VoiceOver）；右側待播清單在未指定裝置時（全自動或只指定規格）都只顯示原分類圖示（category.symbolName）一個圖示，無文字、無圖釘，只指定規格時以琥珀色區分，指定裝置時只顯示 ♪。徽章裡的規格詞來自已指定或已辨識的規格，不由所指定音源的機型推測。標示代表「指定」，不保證當下實際由該音源發聲。備援限制：指定失效（機型不再可用、GM2 曲目遇不支援 GM2 的 emu88 機型、字串不合法等）時，改走沒有此指定本來會走的路由，記錄 `playbackSourceFallback` 診斷、已存指定保留不清除、本次啟動只提示一次，且該曲其後重建不再套用此指定——指定標示仍在，實際發聲可能是備援；例外是已套用的指定在重建時失敗，會保留舊的確切音源實例繼續發聲，不中途默默換成 FluidSynth。`track source` 只接受清單內的 id（大小寫不敏感，存入清單的 canonical 形式），裸 `emu88`／`mt32` 或不可用機型會被拒絕而不存入；寫入逐檔預設時最後寫入者同時清除另一維度，檔案缺失時無法寫入逐檔預設（內容雜湊需要檔案）。

### XG 支援度

**支援範圍：** 有 MU-2000 ROM 時優先使用 S-MU2000，不疊加 ProFX。沒有 ROM 時，FluidSynth 以 SoundFont 播放，ProFX 依曲目指令近似部分 XG 殘響、合唱與 Variation（系統傳送或單一聲部插入），包含延遲、調變、失真與等化。未指定效果時不額外套用音場。這不是完整 MU-2000 模擬，不涵蓋全部音色、獨立插入效果器或參數。

**Roland ROM。** 在「設定 → ROM」選擇自備的 Sound Canvas 資料夾或 ZIP／7z，指定已辨識的機型或使用自動選擇（優先 SC-88Pro）。下次以自動模式載入 GM／GS 時優先使用 88emu；缺少可用 ROM 時回退至 FluidSynth。指定音色庫仍優先。MT-32／CM-32L 也使用 88emu，需備妥對應控制、PCM 與殘響 ROM。為減少強音爆裂聲，CM-32L 與 MT-32 2.x 採用 Clean DAC，不重現硬體的數位折返；MT-32 1.x 維持原樣。ProFX 僅處理 FluidSynth。

XG 曲目在備妥 MU-2000 ROM 時會自動導流至 S-MU2000 模擬核心（BSD-3-Clause，著作權與第三方來源見 `THIRD_PARTY_LICENSES.md`）。程式不含 Yamaha ROM；使用者須自行合法取得並於「設定 → ROM」匯入。缺少 ROM 時會跳出提示並提供前往設定的入口，同時改以相容 SoundFont 備援播放（不含 XG 原廠效果層，聽感不等同 MU-2000）。

| 項目 | 支援度 |
|---|---|
| 自動辨識、手動指定、介面顯示 | 完整 |
| XG SysEx、音色與鼓組（含變化音色／SFX）、效果器（殘響／合唱／Variation／插入效果）與逐鍵鼓組參數 | 備妥 MU-2000 ROM 時由 S-MU2000 核心處理 |
| 缺少 MU-2000 ROM 時的備援播放 | FluidSynth + 相容 SoundFont，ProFX 補充部分 XG 效果，並提示前往設定匯入 ROM |

後續規劃：

- **MIDI 2.0、同時多音源發聲**：屬架構層級的大改，列為後續。

### 聽聽看：MT-32 自訂音色的差別

同一首 KQ5《Oasis》的前 60 秒，音符完全相同，只差在 MT-32 音色（兩版沒有做音量正規化，平均約差 2 dB，方便直接 A/B 比較）：

GitHub 不支援在 README 內嵌播放器；點縮圖或下方的「在 YouTube 播放」會開啟影片。

| 有自訂音色（遊戲原版音色與 patch） | 無自訂音色（MT-32 出廠音色） |
| --- | --- |
| [![有自訂音色](https://img.youtube.com/vi/XY0uVnhQGMg/maxresdefault.jpg)](https://youtu.be/XY0uVnhQGMg) | [![無自訂音色](https://img.youtube.com/vi/CsPGHJTWH7I/maxresdefault.jpg)](https://youtu.be/CsPGHJTWH7I) |
| [▶ 在 YouTube 播放](https://youtu.be/XY0uVnhQGMg) | [▶ 在 YouTube 播放](https://youtu.be/CsPGHJTWH7I) |

> **版權聲明**：上方兩支影片是《King's Quest V》的音樂節錄，音樂、音色與 patch 的權利屬原作者與權利人所有（© Sierra On-Line，權利現屬 Activision）。它們僅為比較播放器的音色處理而上傳，**不受本專案的 GPL 授權涵蓋**，請勿再散布或用於商業用途。影片由專案作者上傳至其 YouTube 頻道，權利人若要求移除，將立即下架。

### 終端播放器、CLI 與 AI Skill

在 Retro Music Player 選單選「安裝 CLI 跟 Skill…」，確認 CLI 目錄及 AI 使用的 Skill 目錄。也可以將獨立安裝包 `RMP-CLI-Skill.zip` 解壓，請 AI 依 `INSTALL.md` 檢查本機環境並安裝，不需要原始碼。

在互動終端輸入 `rmp` 或 `rmp tui`。按 `/` 搜尋、`Enter` 播放、空白鍵暫停或繼續、`q` 離開。TUI 可以瀏覽和播放已儲存的清單；調整待播佇列不會改寫原清單。

播放器未執行時，CLI 和 TUI 會以無視窗模式啟動。打開 App 或執行 `rmp view main` 即可接續同一首歌與待播佇列。按 `q` 只會離開 TUI，不會停止播放。

![終端播放器：曲庫、即時頻譜、Piano Roll 與待播佇列](Assets/Screenshots/rmp-playing.png)

按 `3` 選取聲道面板、`v` 切換 Mixer、`F` 放大。用方向鍵選聲道，`m` 靜音、`s` 獨奏、`r` 重設。
`★` 表示自訂音色，`FX` 表示聲道目前有回報啟用的效果。按 `i` 查看選取聲道的音色來源、效果名稱與發送量。
總譜、Mixer 和樂器資訊沿用 App 的「顯示空聲道」設定。預設只顯示目前樂段有音符的聲道，休止時仍會保留。

![全螢幕 Mixer：使用中聲道的左右電平與聲像](Assets/Screenshots/rmp-mixer.png)

按 `h` 開啟指令列表，用方向鍵選擇，按 Enter 帶入輸入列，編輯後再按 Enter 執行。按 Esc 取消，`?` 查看快捷鍵。

![指令列表：選取 synth list](Assets/Screenshots/rmp-commands.png)

按 `t` 開啟「跳過短曲」。按 Enter 切換開關，按 ↓ 後輸入秒數並按 Enter。待播清單以 `»` 標示自動跳過的曲目（含等於門檻的曲目），仍可手動播放。與 `rmp skip-short on --threshold 10` 一樣，只影響本次工作階段。

![跳過短曲：本次播放自動跳過 10 秒以下的曲目](Assets/Screenshots/rmp-skip-short.png)

單次指令預設輸出純文字（`rmp status`、`rmp --text queue list`），AI 或腳本請用 `rmp status --json`。以 `rmp --help` 查詢指令。

在 App 的「播放 → 音源」按 `⌥⌘0` 回到自動選擇，`⌥⌘1`～`⌥⌘5` 依序切換 GM/GS、FM、MT-32、MU2000、系統內建音源。編輯文字時不啟用這組快捷鍵。

按 `L` 或點「曲內」輸入輪數（含第一次播放），按 Enter 套用；`0` 加 Enter 關閉，`i` 無限循環，Esc 取消。設定依曲目記憶，`R` 另管待播清單重播。

按 `y` 開啟音源面板，再按 `0`～`5` 直接切換，編號與 App 相同，不必按 Enter。`rmp synth use ymf262` 只在本次工作階段選用 FM。`rmp synth fm status` 顯示模式和音色檔。`rmp synth fm mode original` 或 `rmp synth fm mode professional` 切換模式；`rmp synth fm bank "/path/to/bank.wopl"` 選擇音色檔，`rmp synth fm bank reset` 恢復內建音色。模式和音色檔會儲存到「設定 → FM 音源」，不會切換目前音源。

在「設定 → 音源」、TUI `y` 或 CLI 也可分別開關 FluidSynth 的**實驗性**選項：**ProFX（GS／XG 效果器）**與 **GeneralUser GS 專屬音色對應**，兩者預設皆為開啟；關閉可回復原生 FluidSynth 與標準 SoundFont 選音。FluidSynth 另有**音質**設定：「一般」使用 FluidSynth 預設四階內插（與舊版輸出逐位元相同），「高音質」改用 17 階視窗 sinc 內插（`FLUID_INTERP_HIGH`），移調與高音的音像雜訊較低但 CPU 較高；取樣率維持 48 kHz。GUI 在「設定 → 音源」，TUI 按 `q`，CLI 為 `rmp synth fluidsynth quality normal|high|toggle`；切換會重建 FluidSynth，匯出不沿用開始時的設定快照以外的變更。內插器在發音時固定，因此不做無縫中途切換。


`rmp synth fluidsynth status`、`rmp synth fluidsynth profx on|off|toggle`、`rmp synth fluidsynth gu-mapping on|off|toggle`。

指令會按需背景啟動播放器，透過同一使用者的 Unix socket 操作，不提供 HTTP。`rmp capabilities --json` 列出語法；`rmp watch --json` 每秒輸出狀態。結束碼：0 成功、1 操作失敗、2 參數錯誤、3 找不到、4 需確認、5 忙碌、6 無法連線。僅在確認目標後加 `--yes`。

### 系統需求與安裝

- macOS 27 以上，Apple Silicon。
- 下載 DMG，把 App 拖到「應用程式」。
- 這是 ad-hoc 簽章的版本，第一次開啟請右鍵 →「打開」→「打開」。
- 若系統說 App 已損毀，在終端機執行一次：
  `xattr -dr com.apple.quarantine "/Applications/Retro Music Player.app"`

### 從原始碼建置

```sh
bash Scripts/verify-shared-mixer.sh
swift run MidiPlayerApp
# 正式打包只保留 DMG 與 CLI + Skill ZIP；另需 App 時設 MIDI_PLAYER_KEEP_APP=1
sh Scripts/bundle-app.sh
```

本機試聽包用 `MIDI_PLAYER_DIST="$PWD/dist/test-local" sh Scripts/bundle-app.sh`。`test-` 開頭的輸出資料夾預設不註冊 Finder「打開方式」；要測試檔案關聯時設 `MIDI_PLAYER_TEST_BUILD=0`。已安裝正式版時，執行 `Scripts/cleanup-open-with.swift` 預覽多餘登錄，加 `--apply` 解除登錄，不刪檔。

需要 Xcode 與 Swift 6。原生相依的 xcframework 由 `Scripts/fetch-deps.sh` 取得（版本鎖在 `Scripts/deps.lock`）；FM（OPL3）音源只有一顆引擎——自研 Swift 驅動驅動 ymfm 的 YMF262 晶片模擬（BSD-3-Clause，歸屬見 `THIRD_PARTY_LICENSES.md`），由 `Scripts/build-ymfm.sh` 建置；內建預設音色庫為 DMXOPL3 銀行（MIT，歸屬見 `THIRD_PARTY_LICENSES.md`），其 32 階音量與聲像規則依 ymfmidi 的演算法（BSD-3-Clause），自選 WOPL 的 AIL 音量模型依 libADLMIDI（模型檔 MIT、`do_ops` 等標 GPL-3.0-or-later，見 `THIRD_PARTY_LICENSES.md`）。PLAY5／DK4 解析與驅動位於 `Sources/`，格式規格與獨立工具位於 `Tools/play5/`，YM2203 核心同樣由 `Scripts/build-ymfm.sh` 建置。

### 授權

Retro Music Player 自有原始碼採 [GPL-3.0-or-later](LICENSE)，整合 88emu 的執行檔依 GPL 第 3 版散布。[第三方授權與修改聲明](THIRD_PARTY_LICENSES.md)也收錄於「設定 → 關於與授權」。SharedMixer 1.4.0（[Packages/SharedMixer](Packages/SharedMixer)）、Signalsmith Basics、Signalsmith DSP、libbs2b 與 libebur128 1.2.6 採 MIT，STFX 採 Boost Software License 1.0。GeneralUser GS 依獨立授權隨 App 提供。[校準 MIDI](TestData/Licensed/generated/calibration/output_level.mid) 採 [CC0-1.0](docs/TEST_DATA_LICENSES.md)。

[各版發布頁](https://github.com/cplus02/retro_music_player/releases)提供對應的應用程式原始碼（含 SharedMixer）、第三方原始碼包及還原說明。畫面中的曲名、商標及上方比較影片不因本專案的 GPL 而取得授權。

本專案不隨附 Roland／Yamaha 的 ROM。MT-32 與 S-MU2000 需自行提供 ROM；沒有 ROM 仍可使用其他音源。S-MU2000 為 BSD-3-Clause 的第三方模擬核心，來源與 MAME 元件聲明見 `THIRD_PARTY_LICENSES.md`。

**非官方聲明**：本專案是獨立的開源專案，與 Signalsmith Audio、Roland、Yamaha、Apple、elf、Sierra On-Line、Activision 及文中提到的任何遊戲或硬體廠商都沒有隸屬、贊助或背書關係。文中的產品與公司名稱僅用於說明相容性，商標與著作權屬各自所有人。

Copyright © 2026 Retro Music Player contributors. 原始碼：https://github.com/cplus02/retro_music_player

---

## 日本語

> 1990 年代の音源モジュールを、現代の macOS インターフェースに取り戻す。

Retro Music Player は懐かしい MIDI 音楽のためのプレイヤーです。MIDI を「音声の断片」としてではなく、「楽譜と音源設定の一式」として扱います。同じ曲でも音源モジュールが変われば、まったく違う世界に聞こえます。

### スクリーンショット

**[2.2.3](https://github.com/cplus02/retro_music_player/releases/tag/v2.2.3)｜強音時のノイズを抑え、曲末の余韻が残る間も音量と音場を調整できます。** CM-32L と MT-32 2.x は Clean DAC によりハードウェアのデジタル折り返しを再現せず、曲末のリバーブが残っている間もマスター音量と音場を操作できます。

| 画面 | 見どころ |
| :---: | --- |
| ![EQと音場：リバーブ 0%、ステレオ幅 100%、クロスフィードオフ](Assets/Screenshots/settings-soundstage.png) | **設定 → EQと音場。** 10 バンド EQ、リバーブ、ステレオ幅、ヘッドホン用クロスフィードを調整できます。ターミナルでは `g` で音場パネルを開きます。 |
| ![プレイリストと再生キュー](Assets/Screenshots/playlist-queue.png) | **プレイリストと再生キュー。** 左側はシンセサイザーの種類ごとに分類し、右側は今回の再生順です。各曲には使用する音源と長さが表示され、ダブルクリックで切り替えられます。 |
| ![MT-32 カスタム音色の再生中の琥珀色 LCD と楽譜](Assets/Screenshots/mt32-custom-timbre.png) | **MT-32 カスタム音色の再生中。** 同じフォルダーの `.syx` や曲に埋め込まれたカスタム音色を適用すると、LCD と楽譜に「カスタム音色」と表示されます。琥珀色のテーマは別の時代の質感を演出します。 |
| ![一般設定とソフトウェアアップデート](Assets/Screenshots/settings-general.png) | **一般。** マスター音量、曲頭の無音スキップ、文字コード、空パートの表示を設定し、GitHub の正式版を手動または毎日自動で確認できます。曲名にポインタを合わせたときにファイルのフルパスを表示することもできます（初期設定はオフ）。 |
| ![2.0.0 の情報とライセンス](Assets/Screenshots/settings-about.png) | **情報。** バージョン、ソースへのリンク、第三者ライセンスの全文を確認できます。2.0.0 の再配布版では SharedMixer と関連コンポーネントも一覧に表示されます。 |
| ![短い曲のスキップ](Assets/Screenshots/short-skip.png) | **短い曲のスキップ。** 再生バーで N 秒以下の曲をスキップできます。プレイリスト単位またはシステム既定で記憶し、待機リストでは短い曲が薄く表示されます。 |

### 設計方針

- **すべての音源を本気で作る。** GM/GS、FM（OPL3）、MT-32、PC-98（OPNA）はサンプルの寄せ集めではなく、それぞれのシンセサイザーを動かし、時代ごとの音色の個性を残します。
- **聞こえるものと見えるものは一致する。** 楽譜、レトロな LCD、再生ヘッド、時間表示は音に揃っています。飾りではありません。
- **古いファイルを開けて、聴けて、持ち帰れる。** `.mid`、`.rmi`、`.kar` から PC-98 の `.m` まで。ROM の取り込みは ZIP/7z に対応し、聴いた後は音声ファイルや動画に書き出せます。

### 特徴

1. **複数のレトロ音源を1つの App で。** GM/GS、FM（OPL3）、MT-32、XG（MU-2000）、PC-98（OPNA）を手動で指定でき、曲に応じた自動選択も行えます。
2. **カスタム音色に対応。** MT-32 の曲にはカスタム音色（`.syx` パッチバンク）を組み合わせられます。適用すると楽譜と LCD に「カスタム音色」と表示されます。
3. **PC-98 をネイティブにサポート。** PLAY5 と DK4（`.m`）の曲を OPNA 音源でそのまま再生します。
4. **本物のリアルタイム楽譜。** 五線譜、再生ヘッド、発音中の音符が光り、画面のリフレッシュ（vsync）に合わせてスクロールします。遅れて表示されるプレビュー画像ではありません。
5. **レトロな LCD。** 情報パネル、ドットマトリックスのスペクトラム、緑と琥珀色の2テーマで、90年代の質感を残します。
6. **聴いた後は持ち帰れる。** WAV、FLAC、M4A、ALAC、AIFF に書き出し、画面を MP4 動画として録画できます。バッチ書き出しにも対応。
7. **Apple Music のように軽快。** 充実したキーボードショートカット、再生キュー、検索、ドラッグ＆ドロップ、プレイリスト管理。
9. **楽器インスペクター。** 再生中に単一パートの音色・コントロール・エフェクトを追跡します。読み取り専用で、音は変わりません。
10. **短い曲のスキップ。** 再生バーで N 秒以下の曲をスキップできます。プレイリスト単位またはシステム既定で記憶し、待機リストでは短い曲が薄く表示されます。

**プレイリストフォルダー（playlist folder）。** プレイリストは最大2階層までのフォルダーに入れることができます。既存のプレイリストはルートにそのまま残り、引き続き使えます。サイドバーの＋ボタンはこれまでどおりプレイリストを作成し、フォルダーボタンはフォルダーを作成します。プレイリストやフォルダーはフォルダー行へドラッグして移動でき、行間や末尾へドラッグして並び替えやルートへの戻しができます。矢印のクリックまたはフォルダー名のダブルクリックで開閉します。フォルダーからは、中の曲をすべて再生したり、内容を上位へ移動（flatten）したり、リストを削除したりできます。音楽ファイル自体は削除されません。古いバージョンのアプリはフォルダーへの所属を無視するため、古いバージョンに戻すとプレイリストがどのフォルダーにあったか分からなくなることがあります。CLI では `rmp playlist folder list`、`create`、`rename`、`delete --mode flatten|delete`、`play` でフォルダーを管理し、`rmp playlist move-to-folder` でプレイリストを移動できます。`rmp playlist list` には現在 `parentFolderID` が含まれます。

### 出力レベルと書き出し

- **音源別の補正。** [測定方法と補正値](TestData/Licensed/README.md)の基準は −27 LUFS です。FluidSynth、プロフェッショナル版 YMF262、S-MU2000、MT-32（ROM の機種ごとに 1.x／2.x／CM-32L）、Apple DLS、OPNA の PLAY5 と DK4 に個別の固定ゲインを適用します。曲や音色バンクによって音量は異なります。

- **曲ごとのラウドネス調整（任意・既定はオフ）。** オンにすると各曲の総合音量を −18 LUFS に揃えます。測定は再生中にバックグラウンドで行われ `~/Library/Application Support/MIDIPlayer/loudness-cache.json` に記録され、初回再生では読み込み時間が増えず音量も変わりません（次回の再生から適用）。曲間の相対音量は書き換わるため、有効にするかは任意です。

- **ピーク上限。** 再生と書き出しは同じ経路で **−1 dBFS のトゥルーピーク**天井を適用します。0 dBFS に当たっていたピークに 1 dB の余裕ができ、DAC の再構成時のクリップを減らします。天井以下の信号はビット単位で不変なので、多くの曲では違いは分かりません。

- **再生。** 初回とリセット時は EQ がフラット、リバーブ 0%、ステレオ幅 100%、クロスフィードはオフです。更新時は保存済みの設定を維持します。曲末の余韻が残っている間もマスター音量と音場を調整できます。リバーブをオフにすると余韻が早めにフェードアウトします。音場オフでも音源が対応する曲指定のエフェクト、レベル補正、リミッターは有効です。

- **出力ミックス。** 「標準」はクロスフィードなし、「ヘッドホン用」はあり、「原音」はレベル補正・SharedMixer・リミッターを通しません。いずれもマスター音量は反映されません。0 dBFS を超える原音のピークを保持するには 32 ビット浮動小数点 WAV を選択してください。

### 音源一覧

| 音源 | 聞こえ方 | 必要なもの |
|---|---|---|
| GM/GS 音源 | 現代の一般的な MIDI | 内蔵 SoundFont（カスタムで積み重ね可能） |
| FM 音源 | 90年代ゲームの FM 音源カード。設定の「FM 音源」タブで WOPL 音色ファイルを選び、オリジナルとプロフェッショナルを切り替えられます。 | なし |
| MT-32 音源 | 名機 Roland MT-32 | ROM を自分で用意 |
| PC-98 音源 | 日本 PC-98 の OPNA | なし |
| システム内蔵音源 | macOS のフォールバック音色 | なし |
| XG 音源（MU-2000） | Yamaha XG 音源のシミュレーション | S-MU2000 を自動選択。MU-2000 ROM は別途必要 |

対応する曲の形式：`.mid`、`.midi`、`.smf`、`.rmi`、`.kar`、`.m`（PLAY5、DK4）。

補足資料：[エフェクトと MIDI 制御メッセージの対応レポート（繁体字中国語）](docs/EFFECTS_AND_MIDI.md) では、音源別の処理、ProFX による代替再生の範囲、未対応のメッセージ、SC-88Pro との比較測定結果を紹介しています。

**曲ごとの再生音源。** プレイリストやキューの行を右クリックして「再生音源を指定 ▸」を選ぶと、先に再生しなくても複数曲をまとめて指定できます。コントロール面では `track source <ID> [sourceID|auto] [--save]` で確認・設定・解除ができます（値なしでは保存済みの指定と現在利用可能な一覧を返し、値を与えれば保存し、`auto` は明確に解除します）。規格の指定は `track standard <ID> ...` です。規格の指定と再生デバイスの指定は排他的で、各行には有効な指定が1つだけあり、最後に書き込んだ方が勝ちます。デバイスを書くとその行の規格指定を置き換え、規格を書くとデバイス指定を置き換えます。「自動」を選ぶとはっきりと自動と書き込むため、古いファイル単位の既定値が復活することはありません。指定はその行自体（プレイリストドキュメントまたは再生キューセッション）に保存され、その行にだけ適用され、グローバルな音源選択は書き換えません。同じファイルはプレイリストに繰り返し追加でき、各行は独立したIDと指定を持ちます。再生キューはプレイリスト行の独立したコピー（新しいIDで、書き込み時点の指定を保持）であり、キュー行を変更してもプレイリスト行へは反映されず、その逆も同様です。逐行指定のない旧ファイルも引き続き読み込めます。行に明示的な指定がない場合に限って、コンテンツハッシュによるファイル単位の既定値（デバイスが規格より優先）を解決します。ファイル名を変更したり移動したりしても引き継がれます。テンポと曲内ループは引き続きファイル単位の設定であり、行の指定で変わることはありません。利用可能な一覧には、現在利用できる FluidSynth、FM、MU2000、システム内蔵音源と、検証済みの `emu88:<機種>`／`mt32:<機種>` のみが入り、裸の `emu88`／`mt32` は入りません。OPNA は PLAY5／DK4 曲への自動振り分け専用で、CoreMIDI は未実装のため、どちらも一覧にはありません。リストでは共有バッジを1組だけ表示し、その行で現在有効な指定を1つだけ反映します。プレイリスト／音源カテゴリでは自動の場合は元の分類アイコン＋名前のみ、規格のみ指定した場合はピン＋元の分類アイコン＋名前で音符はなく、再生デバイス指定時は♪（music.note）＋デバイス名だけを表示します（プレイリスト側ではデバイス名が先に省略され、完全なテキストはホバーと VoiceOver に残ります）。右側キューでは再生デバイス未指定時（自動・規格のみ指定の両方）は元の分類アイコン（category.symbolName）1つだけを表示し、テキストもピンも付けず、規格のみ指定時は既存の琥珀色で区別します。デバイス指定時は♪だけを表示します。バッジ内の規格は指定済みまたは判別済みの規格で、指定した音源の機種から推測しません。この表示は「指定」を示すもので、実際にその音源から発音している保証ではありません。フォールバックの制限：指定が無効な場合（機種が利用できなくなった、GM2 曲で GM2 非対応の emu88 機種を指定した、文字列不正など）は、指定がなかった場合のルーティングで再生し、`playbackSourceFallback` 診断を記録します。保存済みの指定は消さずに保持し、通知はこの起動中1回だけです。その曲の以降の再構築ではこの指定は適用されません。つまり指定の表示は残っていても、実際に鳴っているのはフォールバック側のことがあります。例外として、適用済みの指定が再構築に失敗した場合は、旧い正確な音源インスタンスが鳴り続け、再生中に黙って FluidSynth へ切り替わることはありません。`track source` は一覧内の id のみを受け付けます（大文字小文字は区別せず、保存時は一覧の canonical 形式）。裸の `emu88`／`mt32` や利用できない機種は拒否され保存されず、ファイル単位の既定値を書き込む場合は最後に書いた方がもう一方の次元も解除します。ファイルが見つからない場合はファイル単位の既定値を保存できません（コンテンツハッシュにはファイルが必要です）。

### XG 対応状況

**対応範囲：** MU-2000 ROM があれば S-MU2000 を優先し、ProFX は重ねません。ROM がない場合は FluidSynth と SoundFont で再生し、曲の指定に応じて ProFX が一部の XG リバーブ、コーラス、バリエーション（システム送信または単一パートへの挿入）を近似します。ディレイ、変調、歪み、EQ などが対象です。指定のない音場効果は追加しません。MU-2000 の全音色、独立したインサーションエフェクトや全パラメーターを再現するものではありません。

**Roland ROM。** 「設定 → ROM」で Sound Canvas のフォルダまたは ZIP／7z を選び、検出された機種または自動（SC-88Pro 優先）を指定します。次回の GM／GS 自動読み込みでは 88emu を優先し、ROM 不足時は FluidSynth に戻ります。指定 SoundFont は優先されます。MT-32／CM-32L も 88emu を使用し、対応する制御、PCM、リバーブ ROM が必要です。CM-32L と MT-32 2.x では強音時のノイズを抑えるため、ハードウェアのデジタル信号の折り返しを再現しない Clean DAC を使用します。MT-32 1.x は従来どおりです。ProFX は FluidSynth 専用です。

MU-2000 ROM が設定されている場合、XG 曲は S-MU2000 シミュレーションコアへ自動的に振り分けます（BSD-3-Clause、著作権と第三者ソフトウェアの情報は `THIRD_PARTY_LICENSES.md` を参照）。Yamaha の ROM は同梱しません。利用者が適法に所有するハードウェアから取得し、「設定 → ROM」から読み込んでください。ROM がない場合は設定画面への案内付きで通知を表示し、互換 SoundFont によるフォールバック再生に切り替わります（MU-2000 と同じ音・エフェクトにはなりません）。

| 項目 | 対応状況 |
|---|---|
| 自動認識、手動指定、画面表示 | 完全 |
| XG SysEx、音色・ドラムキット（バリエーション／SFX を含む）、エフェクト（リバーブ／コーラス／バリエーション／インサーション）、キーごとのドラム制御 | MU-2000 ROM 導入時に S-MU2000 コアで処理 |
| MU-2000 ROM 未導入時のフォールバック再生 | FluidSynth と互換 SoundFont、ProFX による一部 XG エフェクト。ROM 設定への案内を表示 |

今後の予定：

- **MIDI 2.0、複数音源の同時発音**：設計レベルの大きな変更になるため、今後の課題とします。

### 聴き比べ：MT-32 カスタム音色の違い

KQ5「Oasis」の最初の60秒、音符はまったく同じで、違うのは MT-32 の音色だけです（2版は音量正規化をしていません。平均で約 2 dB 差があり、そのまま A/B 比較できます）：

GitHub の README ではプレイヤーを埋め込めません。サムネイルか下の「YouTube で再生」をクリックすると動画が開きます。

| カスタム音色あり（ゲーム原本の音色とパッチ） | カスタム音色なし（MT-32 の出荷時音色） |
| --- | --- |
| [![カスタム音色あり](https://img.youtube.com/vi/XY0uVnhQGMg/maxresdefault.jpg)](https://youtu.be/XY0uVnhQGMg) | [![カスタム音色なし](https://img.youtube.com/vi/CsPGHJTWH7I/maxresdefault.jpg)](https://youtu.be/CsPGHJTWH7I) |
| [▶ YouTube で再生](https://youtu.be/XY0uVnhQGMg) | [▶ YouTube で再生](https://youtu.be/CsPGHJTWH7I) |

> **著作権表示**：上の2本の動画は『King's Quest V』の音楽の抜粋です。音楽、音色、パッチの権利は原作者と権利者に帰属します（© Sierra On-Line、権利は現在 Activision）。プレイヤーの音色処理を比較するためにアップロードしたもので、**本プロジェクトの GPL ライセンスには含まれません**。再配布や商用利用はしないでください。動画はプロジェクト作者が自身の YouTube チャンネルにアップロードしたものです。権利者から削除を求められた場合は直ちに取り下げます。

### ターミナルプレイヤー、CLI と AI Skill

アプリの「CLIとSkillをインストール…」から保存先を選びます。AI に任せる場合は `RMP-CLI-Skill.zip` を展開し、`INSTALL.md` に従ってインストールしてください。ソースコードは不要です。

ターミナルで `rmp` または `rmp tui` を起動します。`/` で検索、`Enter` で再生、スペースで一時停止・再開、`q` で終了します。TUI では保存済みプレイリストの閲覧と再生ができます。キューの変更は元のプレイリストに反映されません。

アプリが起動していない場合、CLI と TUI はウインドウを開かずに再生を開始できます。アプリを開くか `rmp view main` を実行すると、同じ再生位置とキューを引き継ぎます。`q` で TUI を終了しても再生は続きます。

![ターミナルプレイヤー：ライブラリ、スペクトラム、ピアノロール、再生キュー](Assets/Screenshots/rmp-playing.png)

`3` でチャンネルパネルを選び、`v` でミキサーに切り替え、`F` で拡大します。矢印キーでチャンネルを選び、`m` でミュート、`s` でソロ、`r` でリセットします。
`★` はカスタム音色、`FX` は有効と報告されたエフェクトです。`i` で選択チャンネルの音色の出所、エフェクト名とセンド量を確認できます。
スコア、ミキサー、楽器情報はアプリの空チャンネル表示設定に従います。既定では現在の楽章で音符のあるチャンネルだけを表示し、休符の間も表示を維持します。

![全画面ミキサー：使用中のチャンネルの左右レベルとパン](Assets/Screenshots/rmp-mixer.png)

`h` でコマンド一覧を開き、矢印キーで選んで Enter で入力欄に挿入します。編集後にもう一度 Enter で実行します。Esc でキャンセル、`?` でキー操作を確認できます。

![コマンド一覧で synth list を選択](Assets/Screenshots/rmp-commands.png)

`t` で短い曲のスキップを開き、Enter でオン／オフを切り替えます。↓ を押して秒数を入力し、Enter で確定します。指定秒数以下の曲はキューに `»` で表示され、手動再生は可能です。`rmp skip-short on --threshold 10` と同じく、変更は現在のセッションだけに適用されます。

![今回の再生で 10 秒以下の曲を自動スキップ](Assets/Screenshots/rmp-skip-short.png)

単発のコマンドはテキスト出力（`rmp status`、`rmp --text queue list`）、自動化には `rmp status --json` を使います。`rmp --help` でコマンド一覧を確認できます。必要に応じてアプリをバックグラウンドで起動し、同じユーザーの Unix ソケットで通信します。HTTP には対応しません。

アプリの「再生 → 音源」で `⌥⌘0` は自動選択、`⌥⌘1`～`⌥⌘5` は順に GM/GS、FM、MT-32、MU2000、システム内蔵音源です。テキスト入力中は無効です。

`L` または「曲內」で初回を含む再生回数を入力し、Enter で適用します。`0` と Enter でオフ、`i` で無限ループ、Esc でキャンセル。設定は曲ごとに保存され、`R` のキューリピートとは独立しています。

`y` で音源パネルを開き、アプリと同じ番号 `0`～`5` で直接切り替えます。Enter は不要です。`rmp synth use ymf262` は今回のセッションだけ FM を選択します。`rmp synth fm status` で設定を確認し、`rmp synth fm mode original` または `rmp synth fm mode professional` でモードを切り替えます。`rmp synth fm bank "/path/to/bank.wopl"` で音色を選び、`rmp synth fm bank reset` で内蔵音色に戻します。モードと音色は現在の音源を切り替えずにアプリの FM 設定に保存されます。

「設定 → 音源」、TUI の `y`、CLI から FluidSynth の**実験的**設定である **ProFX（GS／XG エフェクト）** と **GeneralUser GS 専用音色マッピング** を個別に切り替えられます。既定ではどちらもオンで、オフにするとネイティブ FluidSynth と標準の SoundFont 音色選択に戻ります。FluidSynth には**音質**設定もあります。「標準」は FluidSynth 既定の 4 次内挿（従来の出力とビット単位で同一）、「高音質」は 17 次ウィンドウド sinc 内挿（`FLUID_INTERP_HIGH`）を使い、移調や高音の補間ノイズを抑えます（CPU 負荷は増加）。サンプルレートは 48 kHz のままです。GUI は「設定 → 音源」、TUI は `q`、CLI は `rmp synth fluidsynth quality normal|high|toggle` です。切り替えると FluidSynth を再構築し、書き出しは開始時の設定を使います。内挿方式は発音時に確定するため、再生中のシームレス切り替えは行いません。

`rmp synth fluidsynth status`、`rmp synth fluidsynth profx on|off|toggle`、`rmp synth fluidsynth gu-mapping on|off|toggle`。

### 動作環境とインストール

- macOS 27 以降、Apple Silicon。
- DMG をダウンロードし、App を「アプリケーション」にドラッグ。
- ad-hoc 署名のビルドです。初回起動時は右クリック →「開く」→「開く」。
- 「App は壊れているため開けません」と表示されたら、ターミナルで一度実行：
  `xattr -dr com.apple.quarantine "/Applications/Retro Music Player.app"`

### ソースからビルド

```sh
bash Scripts/verify-shared-mixer.sh
swift run MidiPlayerApp
# 通常は DMG と CLI + Skill ZIP のみ。App も残す場合は MIDI_PLAYER_KEEP_APP=1
sh Scripts/bundle-app.sh
```

試聴用には `MIDI_PLAYER_DIST="$PWD/dist/test-local" sh Scripts/bundle-app.sh` を使います。出力先の名前が `test-` で始まる場合、Finder の「このアプリケーションで開く」には登録しません。関連付けをテストするには `MIDI_PLAYER_TEST_BUILD=0` を指定します。正式版のインストール後、`Scripts/cleanup-open-with.swift` で重複登録を確認し、`--apply` でファイルを削除せず登録を解除できます。

Xcode と Swift 6 が必要です。ネイティブ依存の xcframework は `Scripts/fetch-deps.sh` が取得します（バージョンは `Scripts/deps.lock` で固定）。FM（OPL3）音源のエンジンは1つだけです——自作 Swift ドライバーが ymfm の YMF262 チップエミュレーション（BSD-3-Clause、帰属は `THIRD_PARTY_LICENSES.md` 参照）を駆動し、`Scripts/build-ymfm.sh` がビルドします。内蔵の既定音色バンクは DMXOPL3 バンク（MIT、帰属は `THIRD_PARTY_LICENSES.md` 参照）で、その32段階の音量とパンニングの規則は ymfmidi のアルゴリズム（BSD-3-Clause）に従い、ユーザー選択 WOPL の AIL 音量モデルは libADLMIDI（モデルファイルは MIT、`do_ops` 等は GPL-3.0-or-later、`THIRD_PARTY_LICENSES.md` 参照）に従います。PLAY5／DK4 のパーサーとドライバーは `Sources/`、仕様と補助ツールは `Tools/play5/` にあり、YM2203 コアも `Scripts/build-ymfm.sh` でビルドします。

### ライセンス

Retro Music Player 独自のソースコードは [GPL-3.0-or-later](LICENSE)、88emu を統合した実行ファイルは GPL 第 3 版で配布します。[第三者ライセンスと変更点](THIRD_PARTY_LICENSES.md)は「設定 → 情報」でも確認できます。SharedMixer 1.4.0（[Packages/SharedMixer](Packages/SharedMixer)）、Signalsmith Basics、Signalsmith DSP、libbs2b、libebur128 1.2.6 は MIT、STFX は Boost Software License 1.0 です。GeneralUser GS は独自ライセンスでアプリに同梱されます。[校正用 MIDI](TestData/Licensed/generated/calibration/output_level.mid) は [CC0-1.0](docs/TEST_DATA_LICENSES.md) です。

[各リリース](https://github.com/cplus02/retro_music_player/releases)から対応するアプリのソース（SharedMixer を含む）、第三者ソースのアーカイブ、復元手順を入手できます。画面内の曲名・商標や上の比較動画に対する権利は、本プロジェクトの GPL では許諾されません。

本プロジェクトは Roland／Yamaha の ROM を同梱しません。MT-32 と S-MU2000 は ROM を自分で用意してください。ROM がなくても他の音源で聴けます。S-MU2000 は BSD-3-Clause のサードパーティ製コアで、出典は `THIRD_PARTY_LICENSES.md` を参照してください。

**非公式の声明**：本プロジェクトは独立したオープンソースプロジェクトであり、Signalsmith Audio、Roland、Yamaha、Apple、elf、Sierra On-Line、Activision、および本文中のゲームやハードウェアメーカーとは提携・スポンサー・推奨関係にありません。製品名と会社名は互換性の説明にのみ使用しており、商標と著作権はそれぞれの所有者に帰属します。

Copyright © 2026 Retro Music Player contributors. ソースコード：https://github.com/cplus02/retro_music_player

---

## English

> Bring the 1990s sound modules back, inside a modern macOS interface.

Retro Music Player is a player for old MIDI music. It treats MIDI not as "a chunk of audio" but as a score plus a set of sound source settings: give the same song to a different sound module and it becomes an entirely different world.

### Screenshots

**[2.2.3](https://github.com/cplus02/retro_music_player/releases/tag/v2.2.3) | Fewer crackles on loud notes, and volume and sound stage stay adjustable while the closing reverb decays.** CM-32L and MT-32 2.x now use a Clean DAC, so loud passages no longer wrap the hardware's digital output; master volume and sound stage remain live while the final reverb tail is still ringing.

| Screen | Highlights |
| :---: | --- |
| ![EQ and Stage with 0% reverb, 100% width and crossfeed off](Assets/Screenshots/settings-soundstage.png) | **Settings → EQ & Stage.** Adjust the ten-band EQ, reverb, stereo width and headphone crossfeed. Press `g` in the terminal player to open the soundstage panel. |
| ![Playlist and queue](Assets/Screenshots/playlist-queue.png) | **Playlist and Up Next queue.** The left side groups songs by synthesizer type; the right side is this session's play order. Each song shows its sound source and length, and you can double-click to switch. |
| ![General settings and software updates](Assets/Screenshots/settings-general.png) | **General.** Set master volume, leading silence, text encoding and empty-part visibility. Check GitHub releases manually or automatically each day. Optionally show the full file path when hovering over a track title (off by default). |
| ![About and licenses in 2.0.0](Assets/Screenshots/settings-about.png) | **About.** View the version, source link and third-party notices. The 2.0.0 repack lists SharedMixer and its components in the summary. |
| ![Skip short tracks](Assets/Screenshots/short-skip.png) | **Skip short tracks.** The playback bar can skip tracks shorter than N seconds, with playlist or system memory; short tracks are lightly dimmed in the queue. |

### Design Priorities

- **Every sound source is done for real.** GM/GS, FM (OPL3), MT-32 and PC-98 (OPNA) are not sample collages: each drives its own synthesizer and keeps the character of its era.
- **What you hear matches what you see.** The score, retro LCD, playhead and time display are aligned with the sound, not decoration.
- **Old files open, play, and come with you.** From `.mid`, `.rmi` and `.kar` to PC-98 `.m` files; ROM import supports ZIP/7z, and when you're done you can export audio or video.

### Features

1. **Multiple retro sound sources, one app.** Choose GM/GS, FM (OPL3), MT-32, XG (MU-2000) or PC-98 (OPNA) by hand, or let the player pick automatically per song.
2. **Custom timbres.** MT-32 songs can use custom timbres (`.syx` patch banks); when applied, the score and LCD show "Custom Timbre".
3. **Native PC-98 support.** Plays PLAY5 and DK4 (`.m`) songs directly through OPNA.
4. **A real live score.** The staff, playhead and sounding notes light up, and scrolling is synced to the display refresh (vsync) instead of being a preview image half a beat behind.
5. **Retro LCD.** An info panel, a dot-matrix spectrum, and green and amber themes keep the 1990s feel.
6. **Take it with you.** Export WAV, FLAC, M4A, ALAC or AIFF, or record the screen as an MP4 video; batch export included.
7. **As smooth as Apple Music.** Full keyboard shortcuts, Up Next queue, search, drag and drop, and playlist management.
9. **Instrument inspector.** While playing, track a single part's timbre, controls and effects; read-only, never changes sound.
10. **Skip short tracks.** The playback bar can skip tracks shorter than N seconds, with playlist or system memory; short tracks are lightly dimmed in the queue.

**Playlist folders (playlist folder).** Playlists can sit in folders up to two levels deep; existing playlists stay at the root and keep working. In the sidebar, the plus button still creates a playlist, and the folder button creates a folder; drag a playlist or folder onto a folder row to move it in, drag between rows or to the bottom to reorder or move back to the root, and click the disclosure arrow or double-click a folder name to collapse or expand it. A folder can play all the songs inside it, move its contents up (flatten), or delete its playlists — music files themselves are never deleted. An older app build ignores folder membership, so going back to it can lose which folder a playlist was in. From the terminal, use `rmp playlist folder list`, `create`, `rename`, `delete --mode flatten|delete`, and `play` to manage folders, and `rmp playlist move-to-folder` to move a playlist; `rmp playlist list` now includes `parentFolderID`.

### Output levels and export

- **Calibration.** The [measurements and offsets](TestData/Licensed/README.md) use −27 LUFS as a reference. FluidSynth, YMF262 Professional, S-MU2000, MT-32 (per ROM machine: 1.x, 2.x, CM-32L), Apple DLS and the PLAY5 and DK4 drivers for OPNA each get a fixed gain adjustment, so levels still vary with the music and sound bank.

- **Per-song loudness balance (optional, off by default).** When enabled, each song is aligned to −18 LUFS. Measurement runs in the background while the song plays and is recorded in `~/Library/Application Support/MIDIPlayer/loudness-cache.json`; the first play costs no extra load time and does not change the level, later plays apply it. It rewrites the relative loudness between songs, so enabling it is your choice.

- **Peak ceiling.** Playback and export share one listening chain that applies a **−1 dBFS true-peak** ceiling: peaks that used to hit 0 dBFS keep 1 dB of inter-sample headroom, reducing clipping in D/A reconstruction. Material below the ceiling is bit-identical, so most songs sound the same.

- **Playback.** First launch and reset use flat EQ, 0% reverb, 100% stereo width and no crossfeed. Upgrades retain saved settings. You can adjust volume and soundstage while the reverb tail is still audible. Turning reverb off fades the tail out early. Turning off soundstage effects leaves supported song-authored effects, level compensation and peak limiting intact.

- **Listening Mix.** Standard excludes crossfeed, Headphones includes it, and Raw bypasses level compensation, SharedMixer and the limiter. All three ignore playback volume. Use 32-bit float WAV to retain raw peaks above 0 dBFS.

### Sound Sources

| Sound Source | Sounds Like | Needs |
|---|---|---|
| GM/GS Sound Source | Modern general MIDI | Built-in SoundFont (custom stacking supported) |
| FM Sound Source | 1990s game FM sound cards. In Settings → FM, select a WOPL bank and choose Original or Professional. | Nothing |
| MT-32 Sound Source | The classic Roland MT-32 | Your own ROM |
| PC-98 Sound Source | The OPNA of Japanese PC-98 | Nothing |
| System Built-in Sound Source | macOS fallback timbres | Nothing |
| XG Sound Source (MU-2000) | Yamaha XG module emulation | Auto-selects S-MU2000 core; requires your own MU-2000 ROM |

Supported song formats: `.mid`, `.midi`, `.smf`, `.rmi`, `.kar`, `.m` (PLAY5, DK4).

Further reading: [Effects and MIDI control report (Traditional Chinese)](docs/EFFECTS_AND_MIDI.md) covers each playback path, ProFX fallback behavior, unsupported messages, and SC-88Pro calibration measurements.

**Per-song playback source.** Right-click a playlist or queue row and choose "Set Playback Source ▸" to assign sources to multiple songs at once, without playing them first; from the control surface, `track source <ID> [sourceID|auto] [--save]` reports, sets, or clears a song's source (no value reports the saved assignment and the currently available list; a value saves; `auto` clears explicitly). The standard counterpart is `track standard <ID> ...`. A standard assignment and a playback-device assignment are mutually exclusive: each row has only one effective assignment, and the last write wins — writing a device replaces the row's standard assignment, and writing a standard replaces the device assignment. Choosing "Automatic" writes automatic explicitly; it does not revive older per-file defaults. The assignment is stored on the row itself (in the playlist document or the queue session), applies to that row only, and never rewrites the global sound-source selection. The same file can be added to a playlist repeatedly; each row has its own identity and assignment. The Up Next queue holds independent copies of playlist rows (new identity, assignment as copied); editing a queue row does not write back to the playlist row, and vice versa. Old files without a per-row assignment still load: only when a row has no explicit assignment does routing resolve through the per-file defaults keyed by content hash (device takes precedence over standard), so renaming or moving the file keeps them. Tempo and in-song loop remain per-file settings and do not change with a row assignment. The available list contains only currently available FluidSynth, FM, MU2000 and system built-in sources, plus verified `emu88:<model>` / `mt32:<model>` entries (bare `emu88` / `mt32` are not listed). OPNA is used only by automatic routing for PLAY5/DK4 songs and CoreMIDI is not implemented yet, so neither appears in the list. Rows show only one shared badge group, reflecting only the row's one current effective assignment: in playlist and synth-category rows, fully automatic rows show only the original category icon + name, a standard-only assignment shows a pin + the original category icon + name with no note glyph, and a device assignment shows only ♪ (music.note) + the device name (truncated first; the full text stays in the hover help and the VoiceOver accessibility label); in the right-hand queue, rows with no device assigned (whether fully automatic or standard-only) show only the original category icon (category.symbolName), with no text and no pin, distinguished in amber for a standard-only assignment, while a device assignment shows only ♪. The standard in the badge comes from the assigned or detected standard, never inferred from the assigned source's model. The mark means "assigned", not a guarantee of what is currently sounding. Fallback limits: when an assignment is unusable (model no longer available, a GM2 song assigned to an emu88 model without GM2 support, an invalid string, and so on), playback uses the routing that would have applied without the assignment, records a `playbackSourceFallback` diagnostic, keeps the stored assignment (warning only once per launch), and does not re-apply the assignment to later rebuilds of that song — the assignment mark remains while the fallback routing may be what actually sounds. The exception: if an already-applied assignment fails to rebuild, the old exact-model instance keeps sounding instead of silently switching to FluidSynth mid-playback. `track source` accepts only ids from the available list (case-insensitively, stored in the list's canonical form); bare `emu88` / `mt32` and unavailable models are rejected rather than stored, and when writing the per-file default the last write also clears the other dimension; a missing file cannot be saved as a per-file default (the content hash needs the file).

### XG Support

**Scope:** With MU-2000 ROMs, RMP prefers S-MU2000 and does not layer ProFX on top. Without ROMs, FluidSynth plays the SoundFont and ProFX approximates selected XG reverb, chorus and Variation effects requested by the song. Variation supports system sends or insertion on one part, including delay, modulation, distortion and EQ. No extra ambience is added by default. This is not full MU-2000 emulation and does not reproduce all voices, separate insertion processors or every parameter.

**Roland ROMs.** In Settings → ROM, choose your Sound Canvas folder or ZIP/7z, then a detected model or Automatic (SC-88Pro preferred). On the next automatic GM/GS load, RMP prefers 88emu and falls back to FluidSynth if ROMs are unavailable. Explicit SoundFonts take precedence. MT-32/CM-32L also use 88emu and require matching control, PCM and reverb ROMs. To reduce pops on loud passages, CM-32L and MT-32 2.x use Clean DAC instead of reproducing hardware foldback. MT-32 1.x is unchanged. ProFX applies only to FluidSynth.

When MU-2000 ROMs are configured, XG songs are routed automatically to the S-MU2000 emulation core (BSD-3-Clause; see `THIRD_PARTY_LICENSES.md` for copyright and upstream attribution). This project does not bundle Yamaha ROMs; obtain them legally from your own hardware and import them under **Settings → ROM**. When MU-2000 ROMs are missing, the app shows a prompt with a link to Settings and falls back to compatible SoundFont playback (without XG's original effect engine, so it does not sound identical to an MU-2000).

| Item | Support |
|---|---|
| Auto-detection, manual selection, UI display | Full |
| XG SysEx, voices & drum kits (including variations/SFX), effects (reverb/chorus/variation/insertion), per-key drum control | Handled by the S-MU2000 core when MU-2000 ROMs are supplied |
| Fallback when MU-2000 ROMs are missing | FluidSynth + compatible SoundFont with partial XG effects via ProFX and a Settings prompt to import ROMs |

Planned for later:

- **MIDI 2.0, simultaneous multi-source playback**: architecture-level changes, listed for later.

### Listen: MT-32 Custom Timbre Difference

The first 60 seconds of KQ5 "Oasis", with identical notes, differing only in MT-32 timbre (the two versions are not volume-normalized; they differ by about 2 dB on average, for direct A/B comparison):

GitHub doesn't support an embedded player in README; clicking a thumbnail or "Play on YouTube" below opens the video.

| With custom timbre (original game timbre and patch) | Without custom timbre (MT-32 factory timbres) |
| --- | --- |
| [![With custom timbre](https://img.youtube.com/vi/XY0uVnhQGMg/maxresdefault.jpg)](https://youtu.be/XY0uVnhQGMg) | [![Without custom timbre](https://img.youtube.com/vi/CsPGHJTWH7I/maxresdefault.jpg)](https://youtu.be/CsPGHJTWH7I) |
| [▶ Play on YouTube](https://youtu.be/XY0uVnhQGMg) | [▶ Play on YouTube](https://youtu.be/CsPGHJTWH7I) |

> **Copyright notice**: The two videos above are music excerpts from *King's Quest V*. The rights to the music, timbres and patches belong to the original authors and rights holders (© Sierra On-Line; rights now held by Activision). They were uploaded only to compare the player's timbre handling, and **are not covered by this project's GPL license**. Do not redistribute them or use them commercially. The videos were uploaded by the project author to their YouTube channel, and will be taken down immediately if a rights holder asks.

### Terminal player, CLI and AI Skill

Choose “Install CLI and Skill…” in the app menu, or extract `RMP-CLI-Skill.zip` and have your AI agent follow `INSTALL.md`. No source checkout is needed.

Run `rmp` or `rmp tui` in an interactive terminal. Press `/` to search, `Enter` to play, Space to pause or resume, and `q` to exit. You can browse and play saved playlists in the TUI. Reordering the queue leaves the original playlist unchanged.

If the app isn't running, the CLI and TUI start it without opening a window. Open the app or run `rmp view main` to see the same playback position and queue. Quitting the TUI with `q` leaves playback running.

![Terminal player with library, live spectrum, piano roll and queue](Assets/Screenshots/rmp-playing.png)

Press `3` to focus the channel panel, `v` to switch to the mixer, and `F` to expand it. Select a channel with the arrow keys, then press `m` to mute, `s` to solo, or `r` to reset.
`★` marks a custom preset and `FX` marks reported active effects. Press `i` to see the selected channel’s preset source, effect names and send levels.
The piano roll, mixer, and instrument view follow the app’s empty-channel setting. By default, channels with notes in the current segment stay visible even during rests; unused channels are hidden.

![Full-screen mixer showing stereo levels and pan for channels used in the score](Assets/Screenshots/rmp-mixer.png)

Press `h` to browse commands. Select one with the arrow keys and press Enter to insert it. Edit it, then press Enter again to run it. Esc cancels; `?` shows keyboard shortcuts.

![Command list with synth list selected](Assets/Screenshots/rmp-commands.png)

Press `t` to open short-track skipping. Press Enter to toggle it, or ↓ then type a duration in seconds and press Enter. The queue marks tracks at or below the threshold with `»`. You can still play them manually. Like `rmp skip-short on --threshold 10`, changes apply only to the current session.

![Skip tracks of 10 seconds or less for this session](Assets/Screenshots/rmp-skip-short.png)

One-shot commands such as `rmp status` and `rmp --text queue list` use plain text. Use `rmp status --json` for automation and `rmp --help` to list commands. Commands start the app in the background as needed and use a same-user Unix socket, not HTTP. Confirm targets before using `--yes`.

In the app’s Play → Sound Source menu, `⌥⌘0` selects Auto and `⌥⌘1` through `⌥⌘5` select GM/GS, FM, MT-32, MU2000 and the system synth, respectively. These shortcuts are inactive while editing text.

Press `L` or click 曲內, enter the number of rounds (including the first play), then press Enter. Use `0` and Enter to turn it off, `i` for infinite looping, or Esc to cancel. This setting is saved per song, separately from queue repeat (`R`).

Press `y`, then `0` through `5` to switch synths directly using the same numbers as the app. No Enter required. `rmp synth use ymf262` selects FM for this session only. Check `rmp synth fm status`, switch with `rmp synth fm mode original` or `rmp synth fm mode professional`, and choose a bank with `rmp synth fm bank "/path/to/bank.wopl"`. `rmp synth fm bank reset` restores the bundled bank. Mode and bank changes persist in FM settings without switching the current synth.

In Settings → Sound Source, TUI `y`, or the CLI, you can independently toggle FluidSynth's **experimental** options: **ProFX (GS/XG)** and **GeneralUser GS voice mapping**. Both default to On; turn them off for native FluidSynth and standard SoundFont selection. FluidSynth also has a **Sound Quality** setting. Normal uses FluidSynth's default 4th-order interpolation (bit-identical to earlier releases); High switches to 17th-order windowed sinc (`FLUID_INTERP_HIGH`), which reduces interpolation noise on transposed and high notes at a higher CPU cost. The sample rate stays at 48 kHz. Set it in Settings → Sound Source, with `q` in the TUI, or `rmp synth fluidsynth quality normal|high|toggle`. Switching rebuilds FluidSynth; exports keep the snapshot taken when the export started. The interpolator is fixed at note-on, so changes are not seamless mid-song.

`rmp synth fluidsynth status`, `rmp synth fluidsynth profx on|off|toggle`, and `rmp synth fluidsynth gu-mapping on|off|toggle`.

### Requirements and Installation

- macOS 27 or later, Apple Silicon.
- Download the DMG and drag the app into "Applications".
- This build is ad-hoc signed; on first launch, right-click → "Open" → "Open".
- If macOS says the app is damaged, run this once in Terminal:
  `xattr -dr com.apple.quarantine "/Applications/Retro Music Player.app"`

### Building from Source

```sh
bash Scripts/verify-shared-mixer.sh
swift run MidiPlayerApp
# Release builds keep only DMG and CLI + Skill ZIP; set MIDI_PLAYER_KEEP_APP=1 to keep the app too.
sh Scripts/bundle-app.sh
```

For local testing, run `MIDI_PLAYER_DIST="$PWD/dist/test-local" sh Scripts/bundle-app.sh`. Output folders beginning with `test-` omit Finder’s Open With associations by default. Set `MIDI_PLAYER_TEST_BUILD=0` to test associations. With the release installed, run `Scripts/cleanup-open-with.swift` to preview duplicate registrations and add `--apply` to unregister them without deleting files.

Requires Xcode and Swift 6. Native dependency xcframeworks come from `Scripts/fetch-deps.sh` (versions pinned in `Scripts/deps.lock`). The FM (OPL3) sound source has a single engine — an in-house Swift driver over ymfm's YMF262 chip emulation (BSD-3-Clause; attribution in `THIRD_PARTY_LICENSES.md`), built by `Scripts/build-ymfm.sh`, with the DMXOPL3 bank (MIT; attribution in `THIRD_PARTY_LICENSES.md`) as the bundled default timbres. The bundled bank's 32-step volume and panning rules follow ymfmidi's algorithms (BSD-3-Clause); user-selected WOPL banks use the AIL volume model following libADLMIDI (MIT for the model file, GPL-3.0-or-later for `do_ops` and the rhythm map; see `THIRD_PARTY_LICENSES.md`). PLAY5/DK4 parsers and drivers live in `Sources/`, with format specs and standalone tools in `Tools/play5/`; the YM2203 core is likewise built by `Scripts/build-ymfm.sh`.

### License

Retro Music Player’s own source is licensed under [GPL-3.0-or-later](LICENSE). The combined executable with 88emu is distributed under GPL version 3. [Third-party notices and modifications](THIRD_PARTY_LICENSES.md) are also available in Settings → About. SharedMixer 1.4.0 ([Packages/SharedMixer](Packages/SharedMixer)), Signalsmith Basics, Signalsmith DSP, libbs2b and libebur128 1.2.6 use the MIT license; STFX uses the Boost Software License 1.0. GeneralUser GS ships with the app under its own license. The [calibration MIDI](TestData/Licensed/generated/calibration/output_level.mid) is [CC0-1.0](docs/TEST_DATA_LICENSES.md).

[Release pages](https://github.com/cplus02/retro_music_player/releases) provide the corresponding application source (including SharedMixer), third-party source archive and restore instructions. The project’s GPL does not grant rights to track titles or trademarks shown in screenshots or to the comparison videos above.

This project does not bundle Roland or Yamaha ROMs. MT-32 and S-MU2000 require user-provided ROMs; other sound sources remain available without them. The S-MU2000 core is BSD-3-Clause licensed; see `THIRD_PARTY_LICENSES.md` for its source and MAME components.

**Unofficial statement**: This is an independent open-source project with no affiliation, sponsorship or endorsement by Signalsmith Audio, Roland, Yamaha, Apple, elf, Sierra On-Line, Activision, or any game or hardware vendor mentioned. Product and company names are used only to describe compatibility; trademarks and copyrights belong to their owners.

Copyright © 2026 Retro Music Player contributors. Source: https://github.com/cplus02/retro_music_player
