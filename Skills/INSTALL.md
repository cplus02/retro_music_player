# Retro Music Player — CLI + Skill 安裝包

給使用者：把 ZIP 解壓縮後，請 AI「讀取 INSTALL.md，檢查本機的 Retro Music Player、PATH 和你使用的 Skill 目錄，依現況安裝並驗證」。不需要原始碼、Xcode、Homebrew 或網路。也可以把隨附 App 放到「應用程式」，從 App 選單選「安裝 CLI 跟 Skill…」。
安裝後：互動終端執行 `rmp` 或 `rmp tui` 開啟 TUI，按 `q` 離開；`rmp status`、`rmp --text queue list` 輸出純文字。AI 驗證請一律用單次指令加 `--json`，不要開啟互動介面。
完全退出播放器請按 `Shift+Q` 或執行 `rmp quit`，這也會關閉已開啟的播放器視窗。

TUI：`1` 瀏覽、`2` LCD、`3` 聲道／曲目、`4` 待播佇列。`Tab` 切換、`F` 放大、`/` 搜尋、`v` 切換 Piano Roll 與 Mixer、`i` 樂器、`y` 音源、`g` 音場、`E` 匯出、`?` 說明。方向鍵選曲、Enter 播放、空白鍵暫停／繼續。滑鼠可雙擊播放、拖曳進度與音量。播放清單只供瀏覽與播放，佇列調整不會寫回清單。

`rmp synth fm status` 可查詢 FM 模式與音色檔。按 `y` 開啟音源面板後，`m` 切換原版／專業版，`b` 輸入 WOPL 絕對路徑，`x` 恢復內建音色。模式與音色檔會保留到下次啟動；`rmp synth use ymf262` 則只在本次工作階段切換音源。

`rmp soundstage status` 可查詢音場。預設音場關閉，殘響 0%。按 `g` 調整十段 EQ、殘響比例、立體聲寬度或耳機串音，變更會自動儲存。指令範例：`rmp soundstage reverb-mix 20%`、`rmp soundstage stereo-width 1.25`。百分比需加 `%`；`rmp soundstage reset` 會儲存預設值，不能用來復原上次調整。

## 給安裝代理：先檢查，再決定

以下範例都在解壓後含本檔的資料夾執行。只在使用者要求安裝時操作。不要使用 sudo、修改系統設定、移除隔離屬性、繞過 Gatekeeper 或關閉已開啟的播放器。不要輸出完整環境變數或讀取 AI 憑證。

1. **相容性與來源**：以 `sw_vers -productVersion`、`uname -m` 確認 macOS 27 以上與 CPU。用 `file 'Retro Music Player.app/Contents/MacOS/MIDIPlayer'` 和 `file 'Retro Music Player.app/Contents/MacOS/rmp'` 核對架構。先確認 ZIP 來自使用者信任的來源；`shasum -a 256 -c SHA256SUMS` 與 `codesign --verify --deep --strict 'Retro Music Player.app'` 必須成功。包內雜湊和 ad-hoc 簽章僅供檢查完整性，不是開發者身分證明。若 macOS 阻擋，停止並請使用者處理。
2. **播放器**：查看 `command -v rmp`、既有連結、`/Applications/Retro Music Player.app`、`$HOME/Applications/Retro Music Player.app` 及使用者指定位置。有 `Contents/MacOS/rmp` 和 `Contents/MacOS/MIDIPlayer` 的可信 App 優先沿用，不依版號猜測。多份版本時優先使用使用者正在使用的相容版本；無法判斷時詢問。只有舊版時，說明需換版，先徵得同意，不要覆蓋、合併或同時啟動兩份 App。若未安裝，且使用者同意安裝播放器，可用下方指令複製到永久位置。不要把連結指向解壓暫存區、DMG 或下載資料夾。

```sh
APP="$HOME/Applications/Retro Music Player.app"
# 僅限全新安裝；既有目標即停止，不可直接 ditto 合併。
[ ! -e "$APP" ] && [ ! -L "$APP" ] && mkdir -p "$HOME/Applications" &&
  /usr/bin/ditto 'Retro Music Player.app' "$APP" &&
  /usr/bin/codesign --verify --deep --strict "$APP"
```

3. **CLI 位置**：從目前 PATH 選使用者擁有且可寫的個人 bin 目錄，優先 `~/.local/bin` 或 `~/bin`。若都不在 PATH，選 `~/.local/bin` 並提供完整執行路徑；只有明確授權才可調整 shell 啟動檔。注意同名程式遮蔽，不能取代其他工具。
4. **Skill 位置**：以執行安裝的 AI 實際載入規則、設定及現有 Skill 為準。候選：omp `~/.omp/agent/skills`、Claude `~/.claude/skills`、共用 `~/.agents/skills`，或代理明確指定的自訂根目錄。不要只因目錄存在就把 Skill 安裝到所有平台。不確定時詢問使用者。目標為所選根目錄的 `retro-music-player/SKILL.md`。
5. **預覽和安裝**：以下三個值是範例，請替換成已確認的絕對路徑。先檢視 `install.sh` 並執行預覽；確認無衝突再執行第二行指令。`--force` 只可在使用者明確同意取代已列出的連結或 Skill 後使用，先備份自訂內容。如有失敗，檢查並回報實際已寫入項目。

```sh
APP="/Applications/Retro Music Player.app"
BIN="$HOME/.local/bin"
SKILLS="$HOME/.agents/skills"
/bin/sh ./install.sh --app "$APP" --bin-dir "$BIN" --skill-dir "$SKILLS" --dry-run
/bin/sh ./install.sh --app "$APP" --bin-dir "$BIN" --skill-dir "$SKILLS"
```

6. **驗證**：`readlink "$BIN/rmp"` 應指向選定 App 的 `Contents/MacOS/rmp`；`cmp retro-music-player/SKILL.md "$SKILLS/retro-music-player/SKILL.md"` 應成功。`"$BIN/rmp" capabilities --json` 和 `"$BIN/rmp" status --json` 會按需在背景啟動 App；確認結束碼為 0、`ok: true`，並核對 `command -v rmp`。不要測播、清空佇列或變更曲庫。回報 App、CLI、Skill 三個位置與驗證結果；必要時提示重新載入 Skill 或開新 AI 工作階段。若尚未載入，不能宣稱 AI 已辨識 Skill。

## 授權與原始碼

Retro Music Player 自有原始碼採 GPL-3.0-or-later，整合 88emu 的執行檔依 GPL 第 3 版散布。請至「設定 → 關於與授權」或隨附 App 的 `Contents/Resources/` 查看 `LICENSE.txt` 與 `THIRD_PARTY_LICENSES.md`。SharedMixer、Signalsmith Basics、Signalsmith DSP 與 libbs2b 採 MIT；STFX 採 Boost Software License 1.0。GeneralUser GS 依其音色庫授權隨 App 提供，不含 Roland 或 Yamaha ROM。

請從[對應版本的發布頁](https://github.com/cplus02/retro_music_player/releases)取得應用程式原始碼（含 SharedMixer）、第三方原始碼包與 `README.restore.txt`。安裝包的 `SHA256SUMS` 可用 `shasum -a 256 -c SHA256SUMS` 驗證。

## 更新與移除

同位置更新播放器後，連結會沿用新版 CLI；Skill 需重新安裝。搬動 App 後要重新指向新位置。移除時先確認 `rmp` 仍是自己建立的連結、Skill 未被自訂，經同意後只移除該連結和該 Skill 檔，不刪除播放器、音樂資料、其他 Skill 或整個上層目錄。
