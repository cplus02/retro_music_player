# Dragon Knight 4 PC-98 音樂解碼與驗證

2026-12-16。Witch MUSIC.BIN 0.38。這批 .M 與上層目錄的 PLAY5 .M 格式不同。請保留兩套入口，原有 play5tomidi.py 和 out/ 不變。

- FORMAT.md 記錄磁片定位、指令、時序和修正依據。
- midi_player.patch 保存相對 base.txt 所列版本的六個檔案差異，含本次及前一次 DK4 校正與測試。相鄰的 midi_player 工作目錄已包含修正，勿重複套用。
- tracks.csv 列原始曲檔 SHA256、磁片位置和六軌首次結尾。commands.csv 為原驅動至各曲最長軌首次結尾前的動態指令次數，M27 此表只到 4240。
- registers.csv.gz 保留原驅動寫入順序，tick −1 為初始化。以 Unicorn 執行 07E3 到 08B4，設定 1C9E=1、1C9F=1，模擬 188/18A，IN 回零。每 tick 執行 049D 到 04E1。M27 額外跑到 101249 以核對共同循環，其他曲至六軌首次結束。
- results.csv 為 57 首、171 組聲道、每組十欄的差異 tick 數。共 343346 個曲目 tick，十項皆為零，速度也相符。part 1–3 各對應同號 FM 和 SSG。比較範圍不含結尾拍，音色及音高略過未發聲狀態，噪音與方波按混音器啟用狀態判斷。FMtrigger 只計關轉開。

## 重跑

使用 Apple Silicon macOS、現有 MIDI Player 的 Swift Release 建置結構、Python 3.10 以上與 NumPy。在本目錄執行，使用未修改的 57 首，檔名順序同 tracks.csv。PLAYER 和 BUILD 可指定專案和建置目錄。單曲也可只執行 trace.sh。

```bash
music="$HOME/midi-collection/Game/PC-98/Dragon Knight 4 (1994)/FM/original-m"
work=$(mktemp -d)
LC_ALL=C bash trace.sh "$music"/*.M > "$work/trace.txt"
python3 compare.py "$work/trace.txt" > "$work/results.csv"
cmp results.csv "$work/results.csv"
```

main.swift 使用正式 DK4.convert、DK4ChipDriver 測試輸出介面和與 sendDK4 相同的事件對應。compare.py 比對拍末有效狀態和 Timer B，遇到缺曲、時長不符、未知指令或狀態差異會以非零狀態退出。這項檢查不涵蓋同拍寫入順序、完整遊戲中斷、音效、App 實際回跳、逐樣本音訊或實機錄音。
