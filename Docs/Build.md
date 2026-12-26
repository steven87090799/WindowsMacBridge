# 在 Apple Silicon Mac 建置 WindowsMacBridge

專案以 Apple M 系列晶片（`arm64`）為主要開發與發行平台。App 的最低執行版本是 macOS 14。執行 App 所需的系統版本和安裝 Xcode 所需的版本不同。

## 準備環境

- 使用 Apple Silicon Mac 的原生終端機。`uname -m` 應顯示 `arm64`。
- 準備 Git、Python 3，以及含 macOS SDK 的 Xcode 或相容的 Command Line Tools。現行 CI 使用 Xcode 26.3 及 Xcode 27，Swift 的實際修訂版請查看該次工作記錄的 `swift --version`。請依 [Apple 的工具鏈需求](https://developer.apple.com/xcode/system-requirements/) 選擇可在建置機上安裝的版本。
- 第一次建置需連線下載固定版本的 Karabiner VirtualHID SDK。封裝完整安裝包時，還會下載固定版本的官方 Driver 回滾套件。腳本會驗證 SHA-256，建置時無需安裝 Driver 或授予輸入權限。

準備 SDK 時，腳本會在 `Tools/HIDBackend` 留下不納入 Git 的 `.SDK.wmb-link` 與 `.SDKOverride.wmb-link`，供同一份工作區切換 HOME 時核對連結。舊版工作區若仍指向另一個存在的 HOME 且沒有紀錄，請先在原 HOME 準備一次 SDK，或改用全新工作區。若出現 `points elsewhere`，請先核對兩個連結，保留不明來源的目標檔案。

如果有多套 Xcode，可在目前終端分頁用 `export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer` 指定已安裝的版本。以下指令可確認目前使用的工具和 SDK。

```sh
uname -m
xcrun swift --version
xcrun --sdk macosx --show-sdk-version
python3 --version
```

## 建立 App

```sh
git clone https://github.com/steven87090799/WindowsMacBridge.git
cd WindowsMacBridge
bash scripts/build-app.sh
```

也可以使用 GitHub 的 **Code → Download ZIP**。解壓後進入包含 `Package.swift` 的目錄，執行相同建置指令。沒有 `.git` 的來源會標為 `archive`。Git checkout 建出的 App 會記錄提交與工作樹狀態。

建好的 Release App 位於本機快取，完整路徑寫在 `build/APP_PATH.txt`。可用 `BRIDGE_BUILD_DIR` 指定本機非同步資料夾，以免檔案同步工具在 App 加入會影響簽章驗證的 Finder metadata。

```sh
app="$(cat build/APP_PATH.txt)"
lipo -archs "$app/Contents/MacOS/WindowsMacBridge"
codesign --verify --deep --strict "$app"
"$app/Contents/MacOS/WindowsMacBridge" --self-check
```

應看到 `arm64`。這個 App 已可做離線檢查。要取得含進階 HID 安裝材料的 App，請繼續封裝。

## 封裝 ZIP 和 DMG

預設 `BRIDGE_DISTRIBUTION=development`。在同一份來源建好 App 後，可執行以下指令。開發版可以進行一般模式測試，無法啟動需要管理員授權的安裝、復原或移除。已安裝的共用服務不會因此被移除。

```sh
export BRIDGE_RELEASE_VERSION=1.0.4-local.1
bash scripts/package-single-app.sh
bash scripts/package-app-dmg.sh
zip="$(cat build/SINGLE_APP_RELEASE_PATH.txt)"
dmg="$(cat build/DMG_PATH.txt)"
(cd build/download && shasum -a 256 -c "$(basename "$zip").sha256" "$(basename "$dmg").sha256")
hdiutil verify "$dmg"
```

`BRIDGE_RELEASE_VERSION` 可省略，或用目前短版號加上 `-local.1` 等後綴。重複打包需換標籤。檔名包含版本、build、提交前 12 碼或 archive、發行種類和架構。封裝會保留已存在的檔案。`build/SINGLE_APP_PATH.txt` 記錄內含 HID 安裝材料的 App。

### 正式散布與簽署

公開發行使用乾淨、已提交的來源，先確認 build 編號唯一。由授權發行人從獨立可信的設定取得 `BRIDGE_PUBLISHER_TEAM_ID`（十碼大寫英數）和 `CODE_SIGN_IDENTITY`（同一 Team 的 Developer ID Application），另以 `BRIDGE_NOTARY_PROFILE` 指定既有的鑰匙圈公證設定名稱。請勿在倉庫、CI 輸出或回報中附上密碼、憑證或金鑰。不要從待驗安裝包取得預期的 Team ID。

僅在已獲准把正式候選提交給 Apple 公證的環境執行 `BRIDGE_DISTRIBUTION=public bash scripts/build-release.sh`。流程會分別將 App 壓縮檔及 DMG 送交 Apple，核對 Accepted、附加並驗證票據，檢查系統評估與指定發行者。缺少設定或驗證未通過即中止。腳本不會建立 GitHub Release 或替換已安裝 App。

CI 使用開發版，正式包由授權發行人另行驗證。兩者都透過 `scripts/verify-packages.py` 分開解開 ZIP、唯讀掛載 DMG，核對完整提交、clean 狀態、主程式與擴充版本、資源、啟動腳本、Mach-O 的 arm64／SDK／最低版本與簽章，並比較兩份 App 的檔案摘要及離線自檢。請保留相應的 `*-build-info.json` 和兩份 SHA-256。開發產物、歷史 ad hoc 包與正式公證包須分開記錄。

## 驗證改動

| 要驗證的範圍 | 指令或步驟 |
| --- | --- |
| Swift Debug、Release 與獨立記憶體回歸 | `bash scripts/test.sh` 和 `bash scripts/test.sh -c release` |
| 安裝、回滾、背景復原、資源監測 | 分別執行 `python3 -m unittest discover -s Tests/InstallerTests`、`python3 -m unittest discover -s Tests/RecoveryTests`、`python3 -m unittest discover -s Tests/MonitoringTests` |
| 精確提交的建置、簽章與介面檢查 | [GitHub Actions](https://github.com/steven87090799/WindowsMacBridge/actions) 依[工作流程](../.github/workflows/macos.yml)執行並保存產物 |
| 鍵盤、系統權限、進階 HID 與遠端桌面 | 依[功能驗收](../Resources/AcceptanceGuide.md)及[雙機驗收](../Resources/TwoMacAcceptance.md)各自測試 |

請使用 `scripts/test.sh` 作為完整測試入口。它會先準備固定版本 SDK，再分開執行一般測試、程序記憶體回歸及 HID 交接測試。要在其他分支自行移植 Intel，請依 [Intel 移植指南](IntelPorting.md)調整建置和封裝。
