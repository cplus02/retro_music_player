# 播放清單資料夾：實作規格（凍結版 v35；2026-12-30 經使用者同意修訂 §9 原生拖放）

> 本檔是實作的唯一依據。實作中若遇到本檔未涵蓋的決策，**停下來回報**，不要自行決定。
> 修改本檔需經使用者同意。

## 1 名詞
- 容器（container）：根層或某個資料夾。
- 節點（node）：清單或資料夾。
- 可見序列：某容器目前實際顯示的節點序列（P5 定義）。

## 2 層級與不變式
D0 深度：根容器 = 0；節點深度 = 容器深度 + level。level(清單)=0、level(資料夾)=1。
I1 所有節點深度 <= 2。因此 L2 資料夾只能放清單。
I2 移入容器 C（深度 dC）後 `dC + level(N) + h(N) <= 2`；h(N) = N 的子孫中「資料夾節點」的最大相對 level（空資料夾與只裝清單的資料夾 h=0；有一層子資料夾 h=1）。
I3 目標須存在、不得為自身或子孫；走訪有界（節點上限 10000、深度上限 3），超出視為環並拒絕。
I4 清單的 parentFolderID 懸空 → 顯示於根層、不回寫、標 unassigned。
I5 資料夾記錄的結構欄位異常（懸空／成環／深度>2）→ 先斷邊（parentFolderID=nil）再提升為 L1，子孫重掛或攤平使深度<=2；`playlist list` 加 danglingFolderIDs。
I6 id 池 = `Playlists/*.json`（排除 queue-session.json 與 `*.duplicate-*`）的 stem ∪ index 記錄 ∪ queue-session 引用的 id ∪ `Playlists/.trash-<ts>/` 內的 stem。quarantine 子目錄不計。ghost id = UUIDv5（固定常數 namespace，name = "ghost:" + stem.lowercased()）。
I7 PlaylistDocument.schemaVersion 維持 1。

## 3 三個檔案的職責
- `Playlists/<playlist-id>.json`：清單內容（items）＋**清單的 parentFolderID**。
- `Playlists/playlist-folders.index`：**只存資料夾記錄** `{id,name,parentFolderID,createdAt,modifiedAt,schemaVersion}` 的 JSON 陣列。不存任何清單。
- `Playlists/playlist-order.order`：扁平 `[UUID]`，只表達容器內相對順序。

因此：一次 reparent 的寫入集合是「doc 或 index（parent）＋ order（位置）」。各欄位只有一個權威檔。

## 4 狀態機與 gate
- indexState：`missing`（檔案不存在）= ok／`ok`／`unreadable`（NSError 讀取失敗）／`corrupt`（解碼失敗）。
- orderState：`missing`= ok／`ok`／`unreadable`／`corrupt`。
- gate = indexState 或 orderState 非 ok。
- `unreadable[]`（清單級：quarantine 目錄、`*.duplicate-*`、讀檔失敗）不是 gate 狀態。
- 求值順序：讀 index → 讀 order → 掃清單 → gate ok 才寫 I5 修復。
- 所有 order/index 寫入都必須過同一個 gate：W1、資料夾改名、清單改名釘位、`playlist move-list`、`move-to-folder`、`create --folder`、D1/D2 的重建、D3 的剪除、M1 的播種。
- gate 非 ok 時：上述寫入一律 rejected；唯讀類的改名仍可寫 doc（不動 order），位置不保證。

## 5 持久化
P1 清單檔 `Playlists/<id>.json`；新增選填 `parentFolderID`（CodingKeys、decodeIfPresent、encode 三處同步）。
P2 index 檔一律 atomicWrite（tmp → replace）並驗長度；啟動時清理 `*.tmp-*`。單筆記錄異常：結構欄位走 I5，非結構欄位才隔離該筆；全份解碼失敗才 corrupt。
P3 清單掃描：只掃 `Playlists` **直屬** `*.json`（不遞迴），排除 queue-session.json 與 `*.duplicate-*`，sorted 後逐檔處理：
  - canonical 的定義 = 忽略大小寫比對 doc.id 且**恰有一檔可解碼**。
  - 同 id 多檔：先剔除解碼失敗者（走隔離）→ `(modifiedAt desc, 檔 mtime desc, 檔名 stem asc)` 取勝出者 → **若勝出者已是 `<id>.json`，只跳過「勝出者改名」這一步**，落敗者仍要改名 → 勝出者先 rename 為 `<id>.json.tmp-<ts>` → 落敗者改 `<stem>.duplicate-<ts>`（**不帶 .json**）並列 unreadable[] → tmp 改名為 `<id>.json` → 任一步失敗則**逆序回滾**，回滾失敗者記 health 並列 unreadable[]，不覆蓋任何既有檔。
  - 無 canonical 且恰一檔（stem≠doc.id）→ rename 回 canonical；目標已被別的 doc 佔用 → 本檔改 `.duplicate-<ts>` 並列 unreadable[]。
  - 解碼失敗 → move 到 `Playlists/quarantine/<stem>.json.corrupt-<ts>`。
  - 讀檔失敗（NSError 區分權限／I/O）→ 不改名、產生 ghost。
  - 舊版遺留的 `<stem>.json.corrupt`（無時間戳）→ 啟動時一次性搬進 quarantine 子目錄。
  - unreadable[] 由 quarantine 目錄與 `*.duplicate-*`（目錄掃描，不看 `*.json`）重建，故重啟後仍在；右鍵「在 Finder 顯示」。
  - rename／quarantine 屬修復行為，不受 gate 限制，但要記 health。
P4 order 為扁平 `[UUID]`，成員 = 清單 doc ∪ 資料夾記錄；寫入前去重。結構分兩段：**容器段**（可歸屬節點，依容器前序排列）＋**保留區**（原在 order 但不屬任何容器、且非 ghost 的 id，依原相對次序接在整份 order 之後）。任何重建都不得丟棄保留區成員。
P5 可見序列（排序的唯一基準）：容器內次序 = order 中屬於該容器的 id 之相對次序，其餘依 `(modifiedAt desc, uuidString asc)` 置頂。order 整份 missing 且讀取成功才播種；corrupt 時不得播種、不得覆寫（例外見 W4 出口）。gate 非 ok 時：資料夾視為空，所有清單在根層、unassigned=true、次序依 modifiedAt，不使用 order。
P6 改名：清單改名寫 doc、資料夾改名寫 index，兩者都**把 id 釘回原位**（不在 order 者依 P5 置頂），order 釘位只在 gate ok 時追加。移動改 parentFolderID 並重建 order。
P7 order 成員只排除 ghost；**缺檔（讀取失敗或檔案暫不存在）不清除其 id**，以保留區方式保留順序。

## 6 寫入契約
W0 reparent 寫入器：與 queued 自動存檔共用同一序列化佇列；讀檔 → 改 parentFolderID → atomicWrite；不改 modifiedAt、不呼叫 upsertSummary。
W1 `reparent(nodeID, to containerID, anchor: .before(nodeID) | .end)`，單飛佇列：
  0) **在所有寫檔之前**：gate 非 ok → rejected；驗 I2/I3；**self-anchor**：anchor 為 `.before(id)` 且 id == nodeID → 回 `noop`，不寫任何檔、不動任何 modifiedAt/檔案 mtime。
  1) 寫 doc（W0）或 index。失敗 → `failed(noWrite)`。
  2) 同步記憶體中的 doc、summary、以及**資料夾在 index 內的記錄**的 parentFolderID。
  3) 重建 order：取目標容器 P5 可見序列（含置頂項）→ 移除 nodeID → 以「移除後的可見序列」解析 anchor（`.before(id)` 命中置頂項亦有效；id 不存在或 `.end` → 尾端）→ 其他容器取其 P5 可見序列原樣輸出 → 保留區接在尾端 → 輸出前過 P7 濾網 → **一次** atomicWrite。失敗 → `partiallyApplied(staleOrder)` + degraded（僅 UI 提示，不阻擋後續）。
  4) 以記憶體 order 重排一次 summaries（不讀磁碟）。
  5) 搬移不改 (清單 id 集合, 名稱, count) 簽章 → 不觸發 search／synth 重算。
W2 熱路徑不做全量重讀；全量掃描只在啟動與 `playlist refresh`。
W3 crash 於 1/3 之間：nodeID 若已在 order → 落點為目標容器內其舊名次處；原本不在 order → 依 P5 置頂；任一成功 W1（整份重建）即自癒。
W4 gate 期間：rejected（order 寫入、資料夾記錄變更、parentFolderID 寫入、duplicate 到資料夾）；顯示依 P5 末段；資料夾來源的佇列 needsSaveAs 延後；UI 的資料夾 CRUD／排序／拖放 disabled 並附原因，側欄一列警示；restore 延後。
  出口（僅 indexState／orderState，屬狀態機轉移，不受 gate 限制）：index corrupt → rename `<name>.corrupt-<ts>` 後 indexState=missing(=ok)；order corrupt → **先 rename `<name>.corrupt-<ts>`（保留原檔），成功後才 atomicWrite 播種**，rename 或播種失敗則維持 non-ok 並唯讀；unreadable → 警示提供「備份（rename 為 `<name>.unreadable-<ts>`）並以空集合／播種繼續」，成功後狀態轉 missing。解除點：啟動、refresh、手動重試、檔案重新出現。
W5 佇列 reconcile 只在 gate ok 時執行：sourceFolderID 不在 index → detachSource 並記 health。

## 7 刪除
D1 刪資料夾（攤平，預設）：gate ok ＋目錄可寫預檢；逐份把直屬子清單 parentFolderID 改為父容器（L2→L1、L1→根層）、子資料夾記錄改父層；全部成功才刪記錄並重建 order（被攤平者移出 order → 依 P5 置頂）。部分失敗：保留記錄、記 degraded、重建 order（同樣剪除已搬出者）、回報「資料夾未刪除，N 份已移出」。
D2 刪資料夾（連同清單）：gate ok ＋預檢；把待刪清單 rename 到 `Playlists/.trash-<ts>/`；全部成功才刪資料夾與子孫記錄、重建 order、把目錄改名 `.trash-<ts>.done`。中途失敗：保留記錄、把檔案 rename 回原位、toast 列份數。啟動掃未帶 `.done` 的 `.trash-<ts>` → 還原並列警示。`.done` 保留 30 天後由啟動清理。
D3 刪單清單：刪檔成功後從 order 剪該 id（gate 非 ok 時跳過）。undo 槽保留原 parentFolderID；restore 前驗父層，否則寫 nil 並 toast；gate 非 ok → 延後；restore 位置依 P5。
D4 資料夾不可復原；清單 undo 只有最後一份。

## 8 佇列
Q1 QueueSession 新增選填 `sourceFolderID`；與 `sourceListID` 互斥（同時有值以 sourceListID 為準並記 health）。
Q2 資料夾全部播放＝快照源：depth-first 前序串接該資料夾（含 L2，資料夾在原位展開）的所有清單 items（不跨清單去重、item id 保持），sourceListID=nil、sourceFolderID=folderID。
Q3 儲存：來源為資料夾且未給名稱 → needsSaveAs；GUI 開命名 sheet（落點固定 sourceFolderID；已不存在或 gate 非 ok → 延後）；CLI 用 `queue save-as`。成功後 markSaved、清 sourceFolderID（saveSessionNow）、以新 doc.items 覆寫佇列，不 forceLoad。
Q4 跳過短曲：資料夾來源 sessionSkip 恆 nil、寫入轉 SettingsStore 系統級（含 CLI 路徑）、scope 回 system、toast 明示。
Q5 刪資料夾或其中清單命中佇列來源 → detachSource。
Q6 還原：先載入 index 再反查名稱；不存在或 gate 非 ok → 顯示無名稱。

## 9 拖放（macOS 27 原生）
G1 `List(.sidebar)` 採單一扁平可見列 `ForEach(rows)`（macOS 27.3.1 實測巢狀 `ForEach`／`DisclosureGroup` 搭配 `.reorderable` 會合併或遺失子列，且 `.onDrag` 在 `List(selection:)` 內會造成 `NSTableView.mouseDown:` 模態追蹤卡死）。側欄掛 `.dragContainer(for: SidebarDragItem.self, itemID: \.id)`，列項目掛 `.draggable(containerItemID:)`（播放清單列以 `.tag(AppleMusicSelection.playlist(id))` 取代 `NavigationLink(value:)` 以避免與 `.draggable` 衝突）。
G2 原生雙模式落點：拖放到**資料夾列本身**（`folderRow.dropDestination(for: SidebarDragItem.self)`＋`.dropConfiguration`）視為移入該資料夾尾端（`.end`），不論展開或折疊皆可移入並自動展開，懸停時由 `.onDropSessionUpdated` 顯示底色回饋；拖放到**兩列之間或列表底端**（`ForEach.dropDestination(for: SidebarDragItem.self)`）依目標列所屬容器決定同層排序、插入展開資料夾指定位置，或拖出資料夾回根層（`offset >= rows.count` 落根層 `.end`）。
G3 動態拒絕依 I2/I3 與 gate（`SidebarDropResolver.canDrop`）：資料夾列對不合法目標（成環、深度 > 2、唯讀 gate、外部檔案拖入）由 `.dropConfiguration` 回 `.forbidden` 並顯示禁止游標；不做懸停自動展開。
G4 落點解析由 `SidebarDropResolver.resolveFolderDrop`／`resolveGapDrop` 轉為 `(containerID, anchor)` 後交給 `PlaylistStore.applySidebarDrop`（W1）；self-anchor 判 no-op。
G5 拖曳回饋為資料夾列局部狀態（獨立於 `AppleMusicSidebar` 子視圖，不重繪主欄與佇列欄）。
G6 檔案拖入維持在清單列（`.onDrop(of: [.fileURL])`），與內部 `SidebarDragItem` 分流；資料夾列在 `session.localSession == nil` 時回 `.forbidden`，不接受檔案。
G7 只支援單筆搬移；多選拖曳只搬第一筆。
G8 只移除側欄 ForEach 的 `.onMove`；曲目（PlaylistDetailView）與佇列（QueueColumnView）的排序保留。替代路徑：右鍵移至資料夾…（含根層）。
G9 搬移不觸發 reloadSearchDocuments 與 requestSynthRefresh：簽章為無序集合 `(id, name, count, modifiedAt, isUnreadable, needsUpdate)`，排除 `parentFolderID` 與陣列順序。

## 10 位置語意（只規定可觀測行為）
三套座標系各自獨立，不得互套：
1. `moveSummaries(from source: IndexSet, to destination: Int, in container: UUID? = nil)`：沿用現行 SwiftUI 契約（toOffset 為 0-based、以移除前序列為基準）；`container` 預設 nil（根層）。既有呼叫點與測例不需修改。
2. CLI `playlist move-list` 的 from／to：1-based，to 是**目的序位**；from ∈ 1...N、to ∈ 1...N+1；to == from → no-op。
3. reparent 的 anchor：`.before(nodeID)`／`.end`，一律以「移除被搬節點後的可見序列」解析。
驗收錨點（實作必須讓下列全數成立；T4 逐條寫成測例）：
- N=2、move-list 1 2 → [b, a]
- N=3、move-list 3 1 → [c, a, b]
- N=4、move-list 1 3 → [B, C, A, D]
- N=4、move-list 1 4 → [B, C, D, A]
- N=5、move-list 5 3 → [A, B, E, C, D]
- moveSummaries(from: IndexSet(2), to: 0) → [原本第3個, 第1個, 第2個]
- moveSummaries(from: IndexSet(0), to: 3)（N=3）→ [b, c, a]
- `--at` 與 move-list 的 to 同義（1-based 目的序位）；`--at = N` 與 N+1 皆為尾端。

## 11 CLI／JSON
C1 `playlist list --json`：index = 可見節點前序固定號（1-based；gate 非 ok 或篩選時可斷號）；ghost 的 index 為 null。playlists[] 每項 `index/parentFolderID/effectiveParentFolderID/unassigned`；folders[] 每項 `index/id/name/parentFolderID/effectiveParentFolderID/playlistCount/subfolderCount`（gate 非 ok 時為空陣列）；另輸出 `foldersIndexState/orderState/danglingFolderIDs/unreadable[]/count`（不含 ghost）`/matchedCount/indexDeprecated:true`。篩選只過濾輸出列；gate 非 ok 時 `--root` 仍輸出（附警示）、`--folder` 回 invalid。
C2 數字 ref 停用：`<playlist>` 只接受 id 或 name；純數字 token 先做完整名稱比對，無命中才 invalid。位置參數例外僅限 move-list 的 from/to 與 move-to-folder 的 `--at`。help／skill／執行期錯誤訊息／release notes 同步。
C3 `playlist move-list`：只處理同一容器內移動既有節點；必須帶 `--folder <id>|--root`；超出 → invalid（錯誤訊息附 N）；跨容器 → invalid 並提示 move-to-folder。
C4 新命令：`folder list/create/rename/move/move-list/delete/play`；`move-to-folder <node> --folder <id>|--root [--at N]`；`create --folder`；`list --folder|--root`；`playlist refresh`；`skip-short` 在資料夾來源回 `scope=system`。folder create／move、move-to-folder、create --folder 共用 W1 的 I2/I3 驗證。
C5 duplicate 繼承父層並逐項重發 item id；gate 非 ok 時 duplicate 落根層並 toast；create/import/--from-queue 預設根層（`--folder` 可指定）；create 不寫 order（依 P5 置頂）。
C6 moveSummaries 加 `in container:`（預設 nil）。
C7 `state.playlists[]` 沿用 C1 欄位。

## 12 UI
U1 資料夾列不可選取且 `.selectionDisabled()`；點標頭不得清空 selection。
U2 摺疊狀態 `@State Set<UUID>`，預設展開。
U3 側欄 header「+」→ 新增資料夾（根層）；資料夾右鍵：新增清單／新增子資料夾（僅 L1）／重新命名／移至資料夾…／移出資料夾／上移／下移／移至頂端／移至底部／全部播放／刪除（攤平｜連同 N 份）；候選依 I2 過濾並停用不可用項；gate 非 ok 時停用並附原因。
U4 新建清單落點：header「+」、佇列欄、合成器頁 → 根層；資料夾右鍵 → 該資料夾。
U5 命名沿用 PlaylistNaming（create(items:folderID:)／rename／saveQueue(folderID:)）。
U6 刪除對話框列出子樹清單數並註明「僅最後一份可復原、資料夾不可復原」。

## 13 遷移
M1 index 不存在 → ok；order 缺 folder id 或只含清單 id → 不重排、不補尾端，依 P5 置頂呈現；order 整份 missing → 播種一次（失敗 → 標 degraded）。
M2 降級：舊版會剝除 parentFolderID、可能抹掉 order 的 folder id；升回後依 M1／P5 呈現。README 與 HANDOFF 必須明列：單向降級（會丟歸屬與資料夾順序）、需重裝已安裝的 skill、數字 ref 停用。

## 14 文件
README 三語、`Skills/retro-music-player/SKILL.md`、HANDOFF.md、worklog。不改 `docs/EFFECTS_AND_MIDI.md`（已確認無關）。不自動覆寫 `~/.agents/skills/`。

## 15 已知限制（必須寫進 README/HANDOFF）
1 crash 於 doc 與 order 之間時，落點可能落在目標容器中段，需該 id 再被搬動才自癒。
2 降級會遺失資料夾歸屬與資料夾順序。
3 資料夾不可復原。
4 gate 出口（備份後以空集合繼續）會造成歸屬遺失。
5 order 播種會把當下的 modifiedAt 次序寫成永久。

## 16 明確排除
懸停自動展開、多選拖放、跨程序拖曳、拖到 Finder、檔案拖到資料夾列、資料夾垃圾桶式復原、index 修復子命令、order 改格式、資料夾顏色圖示、TUI 顯示階層、M3U 帶資料夾結構。