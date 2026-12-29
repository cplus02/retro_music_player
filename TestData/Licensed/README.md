# TestData/Licensed

可隨 repo 散布的測試 MIDI。授權與來源見 `/docs/TEST_DATA_LICENSES.md`。

- `generated/`：`Scripts/gen-testdata.py` 產生，原創，CC0-1.0。
- `commons/`：Wikimedia Commons 上標示為 CC0 或公眾領域者。

**不要**把第三方版權的 MIDI 放進此資料夾。

## 音源電平基準 v1

`generated/calibration/output_level.mid`：Type 0、480 PPQ、120 BPM、34 秒。開頭 1 秒設定，接著各 8 秒的力度（48／72／96／120）、持續和弦、鼓組、合奏，最後留 1 秒。使用 MIDI 第 2、3、4、10 頻道，CC7=100、CC11=127、CC10=64、CC91/93/94=0，不送 SysEx，不強制重設音源。各音源仍保留音色本身的效果。MT-32 音色表與 GM 不同，這是同事件比較，不是同音色比較。

從專案根目錄執行；`--raw` 略過 SharedMixer 和限幅器，使用 float32，避免整數截波。用 FFmpeg 的 `ebur128` 比較前 34 秒的整體響度與真峰值，排除各音源額外排空時間。每次比較使用相同的音色庫與模式。

```sh
swift build -c release --product midi-cli
mid=TestData/Licensed/generated/calibration/output_level.mid
out=$(mktemp -d)/level.wav
.build/release/midi-cli render "$mid" -o "$out" --backend fluidsynth --sf2 Vendor/SoundFonts/GeneralUser-GS.sf2 --format float32 --raw
ffmpeg -hide_banner -nostats -t 34 -i "$out" -af ebur128=peak=true -f null -
```

2026-12-22 本機 48 kHz 量測（FFmpeg 9.1）。欄位為 LUFS，最後一欄為 dBTP。分段使用 `-ss 1`、`-ss 9`、`-ss 17`、`-ss 25` 搭配 `-t 8`，置於 `-i` 前。

| 音源 | 整體 | 力度 | 持續 | 鼓組 | 合奏 | 真峰值 |
|---|---:|---:|---:|---:|---:|---:|
| FluidSynth / GeneralUser GS | -33.8 | -39.3 | -34.1 | -37.7 | -30.7 | -17.1 |
| YMF262 專業版內建音色 | -27.4 | -28.7 | -31.8 | -32.2 | -23.6 | -8.9 |
| S-MU2000 | -26.8 | -30.2 | -27.8 | -30.1 | -23.8 | -11.8 |
| MT-32（舊版參照） | -23.7 | -29.4 | -23.1 | -35.0 | -21.5 | -10.7 |
| AU / Apple DLS | -22.6 | -29.0 | -22.9 | -26.8 | -19.7 | -7.1 |

88emu 以相同檔案重測（`--backend emu88 --standard gs`，`MIDI_PLAYER_ROLAND_ROM` 指向 ROM 目錄，`MIDI_PLAYER_ROLAND_MODEL` 指定機型）。聆聽補償不作用於 `--raw`。

| 機型 | LUFS | dBTP | 補償 dB |
|---|---:|---:|---:|
| SC-88Pro | −29.7 | −13.4 | +2.7 |
| SC-88 | −30.5 | −13.6 | +3.5 |
| SC-88VL | −30.4 | −13.0 | +3.4 |
| SC-55mkII | −31.8 | −14.5 | +4.8 |
| SC-155mkII | −31.9 | −15.5 | +4.9 |
| SC-8850 | −31.4 | −14.1 | +4.4 |
| CM-32L | −19.2 | −7.0 | −7.8 |
| MT-32 2.07 | −19.3 | −6.6 | −7.7 |

MT-32 需 `--mt32-rom <目錄>`；S-MU2000 需本機 ROM，若與 App 共用匯入目錄可在 `--raw` 後加 `-MU2000ROMDirectory "$(defaults read org.midiplayer.app MU2000ROMDirectory)"`。OPNA 需另用 PLAY5／DK4 音色資料，本檔無聲，不納入。單一測試檔只能提供初估，不能代表所有曲目。

### 固定聆聽補償（目標 −27 LUFS）

以 −27 減去表中整體 LUFS：FluidSynth +6.8 dB、專業版 YMF262 +0.4 dB、S-MU2000 −0.2 dB、Apple DLS −4.4 dB。未量測的原版 YMF262、其他 AU 與未知後端維持 0 dB。補償不隨歌曲或力度變化，也不改寫 MIDI。改用不同音色庫可能改變結果。

OPNA 另以本機原生 `.M` 曲庫測量，曲目不隨 repo 散布。先用 `midi-cli inspect` 區分 PLAY5 與 DK4.M，依檔案 SHA-256 去重，以 `midi-cli render <曲目> -o <輸出.wav> --backend opna --format float32 --max-seconds 34 --raw` 渲染。只取長度至少 34 秒的曲目計算前 34 秒的整體 LUFS 中位數，避免短音效主導；所有曲目均檢查峰值。保留晶片驅動原有比例與輸出倍率。

| 格式 | 全部／滿 34 秒 | 原始中位數 | 固定補償 | 補償後中位數 | 全部最高真峰值（補償後） |
|---|---:|---:|---:|---:|---:|
| PLAY5 | 126／61 | −22.3 LUFS | −4.7 dB | −27.0 LUFS | −4.4 dBTP |
| DK4 | 57／34 | −14.3 LUFS | −12.7 dB | −27.0 LUFS | −10.6 dBTP |

驗證時移除 `--raw`，維持預設平坦 EQ、零殘響及原立體聲寬度。五個 MIDI 基準與 183 個 OPNA 樣本的原音 WAV 在改動前後逐位元相同；一般輸出與原音乘上對應增益後相減，最大殘差低於 −144 dBFS。上述峰值以匯出單位增益量測，不代表提高播放主音量或 EQ 後仍不會觸發限幅。

## 音源電平基準 v2（2026-12-29）

量測方法與 v1 相同（`generated/calibration/output_level.mid`、`--raw`、float32、48 kHz、前 34 秒、FFmpeg 9.1 `ebur128`），目標仍為 −27 LUFS。這次把 MT-32 的每一台可用機型分開量：使用者可以自選任何一台 ROM，原本的補償只涵蓋 2.x 與 CM-32L，1.x（舊板）等於沒有補償。

| 機型 | 機器 ID | LUFS | dBTP | 固定補償 |
|---|---|---:|---:|---:|
| MT-32 1.04 | mt32_1_04 | −19.1 | −6.3 | −7.9 |
| MT-32 1.05 | mt32_1_05 | −19.1 | −6.6 | −7.9 |
| MT-32 1.06 | mt32_1_06 | −19.1 | −6.6 | −7.9 |
| MT-32 1.07 | mt32_1_07 | −19.0 | −6.7 | −7.9 |
| MT-32 BlueRidge | mt32_bluer | −19.1 | −6.8 | −7.9 |
| MT-32 2.04 | mt32_2_04 | −19.3 | −6.5 | −7.7 |
| MT-32 2.06 | mt32_2_06 | −19.2 | −6.4 | −7.7 |
| MT-32 2.07 | mt32_2_07 | −19.3 | −6.6 | −7.7 |
| CM-32L 1.00 | cm32l_1_00 | −19.2 | −7.0 | −7.8 |
| CM-32L 1.02 | cm32l_1_02 | −19.2 | −6.6 | −7.8 |
| CM-32LN 1.00 | cm32ln_1_00 | 無聲（−70.0） | −63.0 | 0（待修） |

補償值在 `MT32Backend.listeningTrimDB(forDeviceKey:)`，`MT32ListeningTrimTests` 把三個值釘住，避免日後靜默漂移。三個族群的原始電平相差不到 0.3 dB，所以補償值差異只反映量測值，不是把 1.x 特別壓低。

同一天以相同指令重測 v1 的其他音源，結果與 2026-12-22 一致（相差 ≤0.1 dB，故沿用 v1 補償）：FluidSynth／GeneralUser −33.9（+6.8）、專業版 YMF262 −27.4（+0.4）、S-MU2000 −26.8（−0.2）、Apple DLS −22.6（−4.4）、SC-88Pro −29.7（+2.7）、SC-8850 −31.4（+4.4）、SC-55mkII −31.8（+4.8）。

CM-32LN 1.00 這次載入成功但輸出近乎無聲（−70 LUFS、−63 dBTP），因此不套補償。這是裝置本身的問題，不是校準值，另案追蹤。單一測試檔仍只能提供初估，不代表所有曲目。
