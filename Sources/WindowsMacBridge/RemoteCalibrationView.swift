import SwiftUI
import BridgeCore
import BridgePlatform

struct RemoteCalibrationView: View {
    let sources: [RemoteSourceStatus]
    let status: RemoteCalibrationStatus
    let canCalibrate: Bool
    let preferenceNotice: String?
    var offlinePreferences: [RemoteSourcePreference] = []
    var onRemoveOffline: (String) -> Void = { _ in }
    var onDiscover: () -> Void = {}
    var onOpenSettings: () -> Void = {}
    var onConfirm: () -> Void = {}
    var onCancel: () -> Void = {}
    var onUndo: () -> Void = {}
    var onCalibrate: (RemoteSourceStatus) -> Void = { _ in }
    var onReset: (RemoteSourceStatus) -> Void = { _ in }
    var onEndPendingWork: (RemoteSourceStatus) -> Void = { _ in }
    var onTransport: (RemoteTransport, RemoteSourceStatus) -> Void = { _, _ in }
    var onSemantics: (RemoteSemantics, RemoteSourceStatus) -> Void = { _, _ in }
    var body: some View {
        Form {
            Section("遠端來源校準") {
                Text("校準從其他電腦送入這台 Mac 的按鍵。先在本機文字 App 選取測試文字，再從指定來源按一次 Ctrl+C，確認辨識結果後套用。")
                    .foregroundStyle(.secondary)
                Text("只辨識明確開始後的一次 Ctrl+C；不會自動學習日常打字，也不保存測試文字。")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("重新偵測來源", action: onDiscover)
                    if !canCalibrate {
                        Button("開啟一般設定與權限", action: onOpenSettings)
                    }
                }
                if !canCalibrate {
                    Text("請先開啟 Windows 模式總開關，並核准輔助功能及輸入監控。")
                        .foregroundStyle(.orange)
                }
                if let notice = status.notice {
                    Text(notice).textSelection(.enabled)
                }
                if let notice = preferenceNotice { Text(notice).foregroundStyle(.orange) }
                if let target = status.targetName, status.isActive {
                    LabeledContent("指定來源", value: target)
                }
                if let deadline = status.deadline {
                    let expiry = Date().addingTimeInterval(max(0, deadline - ProcessInfo.processInfo.systemUptime))
                    Text("有效至 \(expiry.formatted(date: .omitted, time: .standard))（最多 60 秒）")
                        .font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    if status.phase == .review {
                        Button(status.candidate == .automatic ? "確認使用逐鍵自動判定" : "確認並套用結果",
                               action: onConfirm).buttonStyle(.borderedProminent)
                    }
                    if status.isActive {
                        Button("取消校準", action: onCancel)
                    }
                    if status.canUndo {
                        Button("還原校準前設定", action: onUndo)
                    }
                }
            }
            if sources.isEmpty {
                Section("尚未觀察到遠端來源") {
                    Text("先連線到這台 Mac，從遠端電腦按一個鍵，再回此頁。只開啟遠端軟體不代表已收到遠端輸入。")
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(sources) { source in
                Section(source.displayName) {
                    LabeledContent("輸入狀態", value: source.observedInput ? "已觀察到此來源的輸入" : "已偵測到軟體，尚未觀察到輸入")
                    Text("來源程序 \(source.processID)").font(.caption).foregroundStyle(.secondary)
                    if source.googleTransportConflict {
                        Text("實際偵測為 Chrome Remote Desktop，與下方設定不同。若快捷鍵失效，可按「恢復自動判定」清除這個來源的手動選擇。")
                            .foregroundStyle(.orange)
                    } else if source.confidence == .known && source.detectedTransport == .googleRemoteDesktop &&
                                source.semantics != .automatic {
                        Text("Google 網頁可能同時送出原始 Ctrl 和已轉換的 ⌘。若部分快捷鍵失效，可按「恢復自動判定」逐鍵處理。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Picker("遠端軟體", selection: Binding(get: { source.transport }, set: { onTransport($0, source) })) {
                        ForEach(RemoteTransport.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    Picker("送到 Mac 的按鍵", selection: Binding(get: { source.semantics }, set: { onSemantics($0, source) })) {
                        ForEach(RemoteSemantics.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    HStack {
                        Button("開始校準") { onCalibrate(source) }
                            .disabled(!source.observedInput || !canCalibrate || status.isActive)
                            .accessibilityLabel("開始校準 \(source.displayName)，程序 \(source.processID)")
                        Button("恢復自動判定") { onReset(source) }
                            .disabled(status.isActive)
                        Text(source.learned ? "已套用校準結果" : "自動／手動設定")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Button("取消此主機的待處理操作") { onEndPendingWork(source) }
                        .help("斷線或更換控制端後，放開所有按鍵再按此按鈕。會撤銷此主機的舊剪下與校準資格，保留已存設定。")
                }
            }
            if !offlinePreferences.isEmpty {
                Section("未連線的已存來源") {
                    ForEach(offlinePreferences, id: \.identity) { preference in
                        HStack {
                            VStack(alignment: .leading) {
                                Text("\(preference.transport.title) · \(preference.identity.prefix(10))")
                                Text(preference.semantics.title).font(.caption)
                            }
                            Spacer()
                            Button("移除偏好") { onRemoveOffline(preference.identity) }.disabled(status.isActive)
                        }
                    }
                }
            }
            Section {
                Text("使用 Chrome 遠端桌面時，在接收按鍵的 Mac 確認 Google 主機已收到輸入。控制端可從選單列開啟「Chrome 網頁遠端直通」，適用所有 Chrome 分頁。先在接收端同一份文件試複製、貼上與復原，再另測跨機剪貼簿同步。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .onAppear(perform: onDiscover)
        .onDisappear { if status.isActive { onCancel() } }
    }
}

extension RemoteCalibrationView {
    init(controller: BridgeController) {
        self.init(sources: controller.remoteSources, status: controller.calibrationStatus,
                  canCalibrate: controller.canCalibrateRemote, preferenceNotice: controller.remotePreferenceNotice)
        onDiscover = controller.discoverRemoteSources
        offlinePreferences = controller.settings.remoteSources.filter { preference in
            !controller.remoteSources.contains { $0.identity == preference.identity }
        }
        onRemoveOffline = controller.removeRemotePreference
        onOpenSettings = { controller.settingsPage = .general }
        onConfirm = controller.confirmRemoteCalibration; onCancel = controller.cancelRemoteCalibration
        onUndo = controller.undoRemoteCalibration; onCalibrate = controller.calibrateRemote
        onReset = controller.resetRemotePreference
        onEndPendingWork = controller.endPendingRemoteWork
        onTransport = { controller.setRemoteTransport($0, source: $1) }
        onSemantics = { controller.setRemoteSemantics($0, source: $1) }
    }
}
