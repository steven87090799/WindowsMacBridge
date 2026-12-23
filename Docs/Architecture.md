# WindowsMacBridge 架構

App 在 macOS 選單列執行。預設由目前登入的使用者啟動 EventTap。進階 HID 在使用者明確選用並安裝之後，才透過授權的本機 XPC 連線，由背景服務擷取指定鍵盤並透過官方 VirtualHID 輸出。

```text
WindowsMacBridge App ── 設定 / 權限 / 前景 App / session
   │
   ├─ 一般模式：BridgePlatform InputEngine → BridgeCore 規則 → AppKit / CGEvent
   │                                      └→ 有界的剪貼簿、Finder、截圖工作
   ├─ 進階 HID：HIDBackendClient → 本機 XPC → WindowsMacBridge --hid-service
   │                                      → HIDRuntime / BridgeCore → VirtualHID
   └─ 輸入法：InputSourceCore → InputSourceSupport → macOS TIS / Carbon
```

## 原始碼入口

| 路徑 | 責任 |
| --- | --- |
| [Sources/WindowsMacBridge](../Sources/WindowsMacBridge) | `AppMain.swift` 選擇 GUI 與命令模式。控制器管理權限、設定、後端和復原，AppKit／SwiftUI 顯示選單、設定與規則預覽。 |
| [Sources/BridgeCore](../Sources/BridgeCore) | Windows 規則、按下／重複／放開配對、來源／目的地策略、Finder、文字導覽、遠端通道、HID 規則和純狀態模型。 |
| [Sources/BridgePlatform](../Sources/BridgePlatform) | EventTap、已驗證的遠端來源、滑鼠與鍵盤事件輸出、輸入監控與輔助使用、Finder／截圖工作及 HID client。 |
| [Sources/BridgeWorkGate](../Sources/BridgeWorkGate) | 跨執行緒的有界工作與撤銷機制。 |
| [Sources/HIDProtocol](../Sources/HIDProtocol) 與 [Tools/HIDBackend](../Tools/HIDBackend) | 本機 XPC 訊息、裝置／生命週期管理、官方 VirtualHID C ABI。root 服務是同一 App 二進位的 `--hid-service` 模式。 |
| [Sources/InputSourceCore](../Sources/InputSourceCore) 與 [Sources/InputSourceSupport](../Sources/InputSourceSupport) | 唯音／ABC 規則，以及 macOS TIS、Carbon 熱鍵和輸入法狀態協調。 |
| [Tools/RecoveryHelper](../Tools/RecoveryHelper) 與 [Resources/Installer](../Resources/Installer) | 異常結束後的有界復原、選配 HID 的安裝與回滾。 |
| [Tests](../Tests) 與 [scripts](../scripts) | Swift、Python 回歸，App 建置、封裝與驗證入口。[Build 指南](Build.md) |

同一份 [Package.swift](../Package.swift) 建置 App、HIDRuntime 和測試。開發 App 包含 FinderSync 擴充，但一般 Finder 快捷鍵無需開啟它。完整 ZIP 與 DMG 在 App 內附加選配的 HID 安裝材料，流程見 [HID 後端](../Tools/HIDBackend/README.md)。

## 輸入事件的處理時機

「照片」的 Ctrl＋左鍵曾出現快顯選單。外接鍵盤實測中，原本在 annotated 階段改寫後，左鍵事件已是 ⌘（補齊左側位元後為 0x100008），但同一刻的 session 狀態仍為 Ctrl（0x40001）。在 session 入口改寫後，兩者均為 0x100008，多選成功。新增規則時需確認決定行為的是哪個處理階段，並以 App 的實際結果驗收。

| 輸入 | 處理位置與約束 |
| --- | --- |
| Ctrl＋左鍵與 Finder 拖曳 | InputEngine 在 cgSessionEventTap 入口接收左鍵按下、拖曳與放開。MouseSelectionRewriter 核對當次來源與接收 PID，按住期間綁定原手勢。缺少可信接收者時原樣通過。右鍵和中鍵不在攔截範圍。 |
| 一般快捷鍵與 Finder 操作 | 鍵盤在 cgAnnotatedSessionEventTap 核對目的地。App 快捷鍵由 EventRewriter 處理，延後的 Finder／AX 操作由 ShortcutActionDispatcher 再確認目標。 |
| 系統快捷鍵與切換器 | NativeSessionEmitter 將須由系統解讀的組合送回 session，附加來源標記以免二次翻譯。新增系統規則時同步檢查 HID 的 transportSystemRule。 |
| 截圖 | ScreenshotKeyListener 在獨立執行緒共用一個 annotated 入口，先篩快捷鍵，再核對來源、接收者與按鍵配對。ScreenshotManager 在主執行緒複核政策版本，啟動一次擷取。Shift＋⌘＋4 也由擷取程式完成，不監看桌面或其他截圖目錄。 |

兩個輸入攔截器分別檢查位置與完整事件遮罩，停用回報要恢復對應的攔截器。新來源加入時只淘汰失效或被取代的手勢。測試入口見 MouseSelectionTests、KeyboardEventTapCoverageTests、NativeSessionEmitterTests 與[實機驗收清單](ReleaseHardwareChecklist.md)。

## 動作的有效期限與交接

### 一般模式的修飾鍵與放鍵復原

原生 Fn／左 Ctrl 映射和 InputEngine 使用同一個 `HardwareModifierGate`。它只讀取 [HID 彙總狀態](https://developer.apple.com/documentation/coregraphics/cgeventsourcestateid)中的五組修飾旗標和對應九個鍵位。電源鍵 127、鎖定鍵和其他字母不參與放行判定。映射範圍仍只限原有的內建實體服務，寫入前再次確認映射和修飾鍵。若暫時不能寫入，輸入執行緒共用原有計時器，在約 0.15、0.5、1.5、3 秒時複查。逾時停止定時複查，保留放鍵通知、生命週期及手動重查入口。映射寫入和還原仍由 MainActor 依最新政策負責。

修飾鍵歸零不能抹除另一顆鍵的按放配對。一般模式在原有固定大小的按鍵紀錄中，僅對已改寫或已接管的快捷鍵安排遺漏放鍵檢查。最後一次按下或連發滿 3 秒後，只查該輸入鍵，未按下的兩次取樣至少相隔 100 毫秒。仍按住時延後檢查。已放開才清理，對仍有效的原收件程序最多補一個改寫後的 key-up，動作型快捷鍵不補事件。舊 repeat／up 不會重新執行。這個檢查不套用到遠端通道、進階 HID 或一般未改寫文字，也不會對系統合成電源或修飾鍵放開。鍵盤回呼只更新狀態，實際查詢放在輸入執行緒的維護階段。

### 來源與動作的交接

- 每次發布實際變動的輸入設定時，先撤銷前一版的原子旗標。鍵盤和滑鼠回呼已持有有效版本時，主程式讀取狀態或發出喚醒不會阻擋當次輸入。版本已失效時才嘗試取鎖，若有競爭，暫停新的改寫並要求維護。合併喚醒仍須鎖定讀取最新版本，停止時撤銷最後一版。
- 已改寫的按壓保留初始修飾組合。若改變組合會改成另一個指令，停止該次連發直到重新按下，保留文字導覽追加 Shift 選取和原生切換器反向的行為。同一按壓有非零單調時間戳時，重送或較早的按下不再生效。過期的放開與連發在同步來源旗標之前排除，無法延長閒置期限。
- 每個輸入通道只在同一鍵位保留最近一次已接管快捷鍵的非零按下時間、放開時間及原修飾組合。相同按下重送、相同放開或該區間的遲到連發都不能再執行操作。新按下會接替紀錄，沒有時間戳的輸入沿用按放配對。一般打字不建立此紀錄。
- 輸入執行緒依來源持有按鍵與放鍵狀態，遠端簽章交由背景工作查驗。政策先撤銷不再有效的授權，再由合併喚醒帶入最新版本。系統 App 的啟動與鍵盤導覽使用不同的派送路徑。
- 控制端 `ChromeRemotePassThrough` 暫時替換同一 Chrome 前景程序的有效模式，沿用單次喚醒與暫停政策，既有 App 規則不變。一般分頁沒有獨立身分。接收端只對已驗證且具有獨立修飾旗標的 Google 新通道與閒置失效通道使用當次旗標。未知來源不補送，切換安全政策仍須等按鍵放開。校準與待處理工作分別綁定來源身分和有效世代，同一主機靜默換人時須明確撤銷。
- 背景辨識期間同一 PID 到達的鍵盤觀察會在發佈前併入。若候選主機身分不完整，首次觀察到鍵盤後額外查驗一次，與一般探索共用單一背景工作。只有同一 PID、啟動時間與執行檔路徑且符合既有簽章規則才可升級。程序名稱或一次滑鼠事件都不能授予轉換資格。
- 收件者快照由主執行緒加上可用的啟動時間。新增 PID 時，用固定 64 格紀錄安排近期程序的再次查驗，並輪替查驗舊項。收到無有效 PID 的結束通知時也會複查。每次最多查三個程序，仍存活的項目即使離開 64 格紀錄也會保留。沒有生命週期訊號時不輪詢。未辨識的面板保留前景 Remote／VM 保護。混合來源的指標手勢須有相符的鍵盤通道狀態。
- 未放開的遠端按鍵沿用 60 秒閒置期限。計時器與下一個輸入共用同一個清理流程，避免遲到的連發先更新時間。已放開的遠端 Finder 剪下不新增計時器。若該鍵盤通道靜默滿 60 秒，下一個事件先撤銷舊工作資格，再處理當次按鍵。此限制不會辨識同一主機背後的使用者，交接仍須主動取消。
- Finder 由前景觀察者在回呼之外預先取得視窗、資料夾、焦點及選取摘要。剪下憑據另外綁定來源、取消世代和剪貼簿版本。檔案 URL 在獨立序列佇列比對，最多一個讀取進行中。只保留路徑摘要，剪下確認與移動前各核對一次。讀完提供者資料後再與按下 V 時的目標比對，送出前再驗版本與期限。整段沿用同一個貼上期限。逾時會取消資格，但無法中斷已阻塞的提供者。實際移動、同名與取消仍由 Finder 處理。
- 截圖監聽限制待處理請求數，MainActor 在擷取前重驗期限、前景與政策，擷取與預覽複製都核對剪貼簿版本。視窗擷取前後核對焦點，視窗清單須能唯一比對。縮圖、預覽、再次複製與清理都核對檔案身分，明確存到桌面時拒絕覆寫。系統剪貼簿沒有跨 App 的原子比較及寫入，切換焦點和第三方同時寫入都要實測。
- 截圖請求排隊滿 600 毫秒即失效。若本機 Esc 先抵達，只撤掉佇列中同焦點、同政策的本機框選，不保留到下一次。框選工具啟動後由原生工具決定是否取消。監聽器另外保留最近四個有時間戳的截圖按下，依來源比對以防重送。
- HID 只傳送原鍵時，Win+Tab 由接收端單獨轉換。收到目前連線與世代的設定確認後才開啟接收端改寫。結束需等待 HID 釋放與輸入執行緒清理，未確認時禁止定時重新接管或自動重開。正式安裝、復原與移除先檢查發行者，再由管理員程序驗證私有副本，三者共用交易鎖。公證與開發包限制見 [Build 指南](Build.md)。

## 修改輸入時要保留的契約

- 輸入執行緒使用最新的設定快照。合併喚醒後必須取到最新 mailbox revision。查詢程序、簽章或 AX 焦點等工作移出鍵盤回呼，晚到結果要確認來源、焦點及狀態仍有效。
- 按下、重複、放開的行為和來源綁定。切換 App、暫停、睡眠、撤權及遠端斷線要取消過時工作並保留安全的放鍵配對。修改規則時也要核對規則預覽和各輸入後端。
- Bridge 只在接收端辨識遠端來源。入站原始 Windows 組合、已是 Command 的組合、未知來源，以及送往 Windows／VM 的按鍵，各有自己的策略。
- 一般模式由使用者執行。進階 HID 服務只從 root 擁有的同簽章 App 副本啟動。切回一般模式需先確認已釋放鍵盤。
- 診斷用規則 ID、事件 metadata 與時間，請勿把實際鍵入文字或剪貼簿內容放進測試或回報。只有使用者觸發的複製、Finder 與截圖等功能使用系統剪貼簿。

Apple 螢幕共享／VNC 的維護規則見 [AGENTS.md](../AGENTS.md) 和[事件紀錄](ScreenSharingVNC-2026-10-24.md)。自動測試、包裝與簽章、系統權限、實體輸入分別驗證。歷史設計可從[原始 0.2 架構紀錄](https://github.com/steven87090799/WindowsMacBridge/blob/5f7089d6335737420c7825edcd90ef1a77d902a5/Docs/Architecture.md)和[歷史驗證](Validation.md)查閱。
