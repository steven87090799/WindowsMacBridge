# WindowsMacBridge 單一 App 安裝

請先確認發行來源、簽章與公證狀態。開發包拒絕安裝、復原及移除等管理員操作。若上次安裝中斷，請先按下方的復原說明處理，避免覆蓋待復原的 App。

正常安裝時使用完整 DMG，將 WindowsMacBridge 拖進「應用程式」，再從那裡開啟。預設一般模式逐項引導輔助功能與輸入監控，不安裝背景元件、不要求管理員密碼，也不連線 HID 服務。

在權限分頁逐項核准輔助功能與輸入監控，返回確認綠燈；首次使用自動複製截圖時，依提示核准螢幕錄製。開機自動啟動與 MacBook Fn／Ctrl 交換由一般設定的開關控制。

只有明確開啟「進階選項」並選 HID，才使用面板的安裝按鈕準備內含背景元件及已簽署的官方 Driver；此時才需要管理員驗證、輸入監控及 Driver 核准。輸入監控只授權 WindowsMacBridge，沒有獨立 HID Helper App。官方 Driver 的系統名稱是 .Karabiner‑VirtualHIDDevice‑Manager；核准／重開機由 macOS 決定，安裝成功不代表已核准。

共享 Driver 不降版、不移除其他軟體使用的服務。未知 ABI 或簽章不符時停止安裝；安裝、復原與移除共用獨占鎖。已有作業時請等它完成。若安裝中途失敗，程式會依已完成的步驟嘗試還原。

## 中斷後復原

- 原 App 還在時，依提示從「安裝進階背景元件」進入復原。原 App 已移走時，從已驗證的完整正式包開啟，選「只復原中斷的安裝」。該按鈕只處理既有交易。確認成功後，手動從「應用程式」開啟還原的 App。
- 遇到未確認狀態，保留 `/Library/Application Support/WindowsMacBridge/.install-recovery` 和相關備份，停止安裝與移除，請管理員確認。不要先覆蓋、手動啟動服務或刪除鎖檔。
- 正常成功或使用者取消不建立安裝記錄。一般失敗在 `~/Library/Logs/WindowsMacBridge/Installer` 最多保留五個輪替摘要，中斷交易的摘要按復原記錄另存。回報時只提供時間、操作、階段與狀態碼。


## 開發者停止與移除

從選單列暫停或正常結束。要移除本 App 的背景元件，請使用進階面板的移除功能。依畫面區分完成、未安裝、取消、拒絕、已回復、仍待清理。若提示待清理，保留資料並依提示重試移除。正常移除保留主 App、使用者設定、共用官方 Driver 與 VirtualHIDService。安裝器也會保留 `/Library/Application Support/WindowsMacBridge/PreviousApplication.*` 下由 root 擁有的舊版 App 備份，正常更新時最多保留兩份可辨識的備份。原始碼中的舊 `.command` 檔案屬於歷史流程，現在的單一 App 安裝從進階面板操作。

root launchd 只執行 root-owned 的同簽章 WindowsMacBridge 副本與 `--hid-service`，不執行可被使用者取代的 Applications 路徑。舊 HIDHelper launchd／Mach label 只保留作內部相容，並非另一個權限 App 身分。更新時保存、還原舊版 Helper 或新版 runtime，成功才移除舊 Helper App。

實體鍵盤、UC、Remote、系統權限重開及資源峰值仍需按驗收指南測試。單元測試與 CI 不替代實機驗收。
