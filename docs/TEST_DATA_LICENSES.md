# 測試資料授權清單

更新日期 2026-12-22。`TestData/Licensed/` 內的檔案可隨 repo 散布；`TestData/FFVII/`（第三方版權的同人轉錄）已從 git 取消追蹤並列入 `.gitignore`，只能留在本機自用，不得提交、打包或散布。

## 1. 自製檔案（`TestData/Licensed/generated/`）

- 由 `Scripts/gen-testdata.py` 產生，旋律、和弦與鼓型皆為本專案原創，**CC0-1.0**（公眾領域貢獻），不含任何第三方音樂或取樣。
- 每個檔案都有 MIDI Copyright meta 事件寫明 CC0。重新執行腳本會得到逐位元相同的檔案：`python3 -I Scripts/gen-testdata.py`。
- 涵蓋範圍（已用 `midi-cli inspect` 確認預掃描判定）：

| 檔案 | 用途 | 預掃描判定 |
|---|---|---|
| `calibration/output_level.mid` | 音源電平基準（力度、持續音、鼓組、合奏） | gm1 (default) |
| `standards/gm1_demo.mid` | GM1 System On | gm1 |
| `standards/gm2_demo.mid` | GM2 System On、MSB 121/120 音色庫、全域殘響、微調、RPN | gm2 |
| `standards/gs_demo.mid` | GS Reset、主音量、殘響巨集、變奏音色、TR-808 鼓組 | gs |
| `standards/sc88_mode_demo.mid` | SC-88 System Mode Set + GS Reset | gs |
| `standards/xg_demo.mid` | XG System On、殘響／合唱類型、鼓組 MSB 127 | xg |
| `standards/mt32_demo.mid` | MT-32 Reset、頻道指派、保留音數、殘響、LCD 文字 | mt32 |
| `standards/no_reset_unmarked.mid` | 無任何重設訊息（預設判定） | gm1 (default) |
| `formats/smf_type0_running_status.mid` | Type 0、Running Status | — |
| `formats/smf_type2_songs.mid` | Type 2（3 首獨立歌曲） | — |
| `formats/smf_smpte_25fps.mid` | SMPTE 時間基準（25 fps × 40 ticks） | — |
| `formats/multiport_32ch.mid` | Port Prefix，雙埠 32 頻道 | — |
| `formats/sysex_continuation.mid` | 跨 tick 的 SysEx 續傳封包 | — |
| `formats/tempo_changes.mid` | 多次 Tempo 變化 | — |
| `formats/loop_markers.mid` | CC111／loopStart／loopEnd 迴圈標記 | — |
| `formats/karaoke_en.kar`、`karaoke_big5_zh.kar`、`karaoke_shiftjis_ja.kar` | KAR 歌詞，UTF-8／Big5／Shift-JIS | — |
| `formats/rmi_info_before_data.rmi`、`rmi_data_before_info_odd_pad.rmi` | RIFF-MIDI（little-endian、INFO 在前／在後、奇數長度補位） | — |
| `edge/truncated_track.mid`、`edge/data_byte_without_status.mid` | 損毀檔：截斷、缺少狀態位元組 | — |

## 2. 取自 Wikimedia Commons（`TestData/Licensed/commons/`）

授權欄位是 Commons 檔案頁面標示的授權，下載日 2026-12-14，已選只含 CC0 或公眾領域者（不需署名）。未另行向原作者核實。

| 檔案 | 授權（依 Commons 標示） | 來源頁面 | SHA-256 前 16 碼 |
|---|---|---|---|
| `commons/mozart_k281_piano_sonata3.mid` | CC0 | <https://commons.wikimedia.org/wiki/File:W._A._Mozart,_Piano_Sonata_No._3,_K_281.mid> | `7507cae0477834ac…` |
| `commons/debussy_childrens_corner_3.mid` | CC0 | <https://commons.wikimedia.org/wiki/File:Debussy,_Children's_Corner,_No._3.mid> | `c59d3524be6b1a24…` |
| `commons/debussy_childrens_corner_4.mid` | CC0 | <https://commons.wikimedia.org/wiki/File:Debussy,_Children's_Corner,_No._4.mid> | `af960e91b63f9e50…` |
| `commons/mozart_kv574_gigue.mid` | CC0 | <https://commons.wikimedia.org/wiki/File:Mozart_-_Eine_kleine_Gigue_(KV_574).mid> | `d118cc6c55c2f67f…` |
| `commons/joplin_maple_leaf_rag.mid` | Public domain | <https://commons.wikimedia.org/wiki/File:Joplin_-_Maple_Leaf_Rag.mid> | `89d2a6bfa077ddb1…` |
| `commons/joplin_wall_street_rag.mid` | Public domain | <https://commons.wikimedia.org/wiki/File:Wall_Street_Rag_-_Scott_Joplin_-_1909.mid> | `2efae08b6480bf93…` |
| `commons/bach_bwv610_organ.mid` | Public domain | <https://commons.wikimedia.org/wiki/File:BWV610-organ.mid> | `9803e3e3757a8dd1…` |

備註：`mozart_k281_piano_sonata3.mid` 同時含 GM1 與 XG 重設，預掃描會回報 `standardConflict`，可用來測衝突處理。

## 3. 本專案尚無法取得的真實樣本

沒有找到授權明確的真實 GS／XG／GM2／MT-32 專用編曲檔（既有的此類檔案絕大多數是遊戲或商業音樂的轉錄）。這些標準目前以第 1 節自製檔案涵蓋 SysEx 與音色選擇的行為；若日後取得授權明確的實檔，請加進 `commons/` 或新資料夾並補在本表。
