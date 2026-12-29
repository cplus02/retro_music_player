# 委託：SharedMixer 輸出天花板（真峰值餘裕）

> 來源：Retro Music Player（`~/code/midi_player`）。本檔是給 shared_mixer 專案的需求說明，本專案在拿到新版套件前不改動 vendored 相依。

## 1. 現況與問題

本專案以 SwiftPM 引用 `Packages/SharedMixer`（MIT），並用 `Scripts/deps.lock` 的 `SHARED_MIXER_SHA256` 釘死整棵展開後的目錄樹，`Scripts/verify-shared-mixer.sh` 負責驗證。

目前 `Core/shared_mixer.cpp` 的輸出段是：

```cpp
limiter.attackMs = 5;
limiter.outputLimit = 1;      // 0 dBFS
limiter.linkChannels = 1;
limiter.releaseMs = 50;
...
limiter.process(out, 1);
left  = static_cast<float>(std::clamp(x[0], -1., 1.));
right = static_cast<float>(std::clamp(x[1], -1., 1.));
```

問題：**數位天花板定在 0 dBFS**。限幅器把 sample peak 壓到 1.0，但 inter-sample peak 仍可超過 0 dBFS，DAC 重建時會被削掉。本專案實測（`docs/CM32L_DAC_DIAGNOSIS.md` §4）：主音量 +6 dB、耳機交叉混音開、CM-32L 強音段落，有 10 個樣本碰到 ±1；把最後的 `std::clamp` 旁路後峰值 1.0000004，與夾限後最大差 3.58e-7、最大跳變不變。也就是說**這不是夾限造成的爆音，而是天花板位置的問題**。

## 2. 需求

在 `sm_settings` 增加一個**輸出天花板**欄位，讓呼叫端把天花板放在 -1 dBFS（或任何 -6..0 dBFS 的值）。預設值必須讓輸出與現在**逐位元相同**，本專案才能在自己的節奏上換版。

### 2.1 API 變更（additive only）

```c
#define SM_SETTINGS_VERSION 2u   /* 1u 仍須接受 */

typedef struct sm_settings {
    uint32_t version;
    float eq_db[10];
    float reverb_mix;
    float width;
    float master_gain;
    uint32_t crossfeed;
    /* v2 */
    float output_ceiling_db;  /* -6.0 .. 0.0，預設 0.0 = 現行行為 */
} sm_settings;
```

- `version == 1` 的設定快照仍須可用（`output_ceiling_db` 視為 0.0），避免呼叫端必須同時升級。
- 超出範圍的值回 `SM_ERR_ARGUMENT`，不要默默夾限。
- `SM_LIBRARY_VERSION` 升到 `0x010300u`，`sm_library_version()` 可查。

### 2.2 行為

1. **限幅目標值**改成 `10^(output_ceiling_db/20)`：超過天花板的峰值被限幅器壓到天花板，而不是壓到 1.0。
2. **最後的硬夾限**也必須用同一個天花板（`std::clamp(x, -c, c)`），確保任何路徑都不會超過它。
3. **`sm_set_settings` / `sm_update_settings` 中途改天花板不得產生爆音**：建議 20 ms 等功率或線性過渡；本專案換設定時不會停播。
4. 仍然是**即時安全**：`sm_process_*` / `sm_drain_*` 內不得配置記憶體、不得鎖定、不得 I/O；天花板不得改變既有延遲（`sm_delay_frames` 必須與不設天花板時相同）。
5. 旁路（`full_bypass`）語意不變：旁路提供 **No protection**，不受天花板影響。

### 2.3 選配（請回覆是否納入）

`sm_meter_read` 已經會回 `true_peak_dbtp`。若能在限幅器內部用 4× 過取樣的峰值偵測（只在 `output_ceiling_db < 0` 時啟用），天花板就會是**真峰值**而不是 sample peak。我們不要求這次一定做，但請說明：

- 若不做，我們就把 `output_ceiling_db` 當 sample-peak 天花板，並在自己文件標明。
- 若做，請說明額外 CPU 與延遲是否改變。

## 3. 驗收向量（我們會照這個驗）

| # | 輸入 | 期望 |
| --- | --- | --- |
| 1 | `output_ceiling_db = 0`、其餘預設 | 與現行版本對同一輸入的輸出**逐位元相同**（用既有的 96,000 幀固定脈衝例） |
| 2 | `-1.0`，輸入含 0 dBFS 滿刻度方波 | 所有樣本 `|x| <= 10^(-1/20)`（允許 1 ulp），且未超界的段落不被壓縮 |
| 3 | `-6.0` 與 `0.0` 互切 | 切換後 50 ms 內到達新天花板；相鄰樣本最大差不得超過切換前的最大值（不得有爆音） |
| 4 | 任意天花板 | `sm_process_*` 期間配置次數 0（我們的 malloc interpose 會抓）、`sm_delay_frames` 與未設天花板時相同 |
| 5 | `-1.0`，跑本專案 CM-32L 測例 | sample peak ≤ -1 dBFS；`sm_meter_read` 的 true peak 請一併回報，我們用來決定是否需要 4× 偵測 |
| 6 | `version = 1` 的舊快照 | 可正常建立／套用，行為等同天花板 0.0 |

## 4. 交付時請附

1. 新版 SwiftPM 套件目錄、`SM_LIBRARY_VERSION`、`SM_SETTINGS_VERSION`。
2. **展開後目錄樹的 SHA-256**（我們要更新 `Scripts/deps.lock` 的 `SHARED_MIXER_SHA256`，目前是 `9e4d8237…3783d9e`，對應 v1.2.0）。
3. 上述六個驗收向量的實際數據（尤其 #1 的逐位元相同與 #4 的零配置）。
4. 是否納入 4× 真峰值偵測的結論。

## 5. 我們拿到之後會做

1. 更新 `Packages/SharedMixer`、`deps.lock`、跑 `Scripts/verify-shared-mixer.sh`。
2. 在 `EngineRenderCore` 的聆聽鏈把天花板設為 -1 dBFS（播放與匯出共用同一條路徑）。
3. 以 11 首滿刻度曲目比較改前後的 sample peak／true peak，重跑音訊回歸並更新基準。
4. 更新 `docs/EFFECTS_AND_MIDI.md`、README 三語與 Release Notes（屬「重要」等級的相容性變更：輸出整體降 1 dB）。

## 6. 給我們的回覆方式

只要回：版本號、SHA-256、`SM_LIBRARY_VERSION`、六項驗收結果、4× 真峰值是否納入。我們這邊不改你們的程式碼，也不自行 patch vendored 相依。
