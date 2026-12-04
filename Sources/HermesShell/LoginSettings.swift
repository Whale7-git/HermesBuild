import SwiftUI
import UIKit
struct LoginView: View {
    @EnvironmentObject var app: AppState
    @State private var password = ""
    @State private var busy = false
    @State private var loginTask: Task<Void, Never>?
    @State private var loginAttempt = UUID()
    @State private var lastAnnouncedError: String?
    @FocusState private var passwordFocused: Bool

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    VStack(alignment: .leading, spacing: 16) {
                        HermesLogo(size: 56).padding(.bottom, 12)
                        Text("验证网关连接。").font(.system(.largeTitle, design: .default, weight: .semibold)).tracking(-1)
                        Text("更新此实例的 API 密钥，继续连接。").font(.subheadline).foregroundStyle(.secondary)
                    }
                    VStack(alignment: .leading, spacing: 14) {
                        instanceSelector
                        if let baseURL = activeInstance?.baseURL { Text(baseURL).font(.caption).foregroundStyle(.secondary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
                        SecureField("网关 API 密钥", text: $password).font(.body).textContentType(nil).textInputAutocapitalization(.never).autocorrectionDisabled().focused($passwordFocused).submitLabel(.go).onSubmit { submit() }.padding(16).background(
                            AppTheme.softFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        if let error = errorDisplay {
                            VStack(alignment: .leading, spacing: 4) {
                                Label(error.message, systemImage: error.systemImage).font(.footnote.weight(.medium)).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                                if let detail = error.detail { Text(detail).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                            }.accessibilityElement(children: .combine)
                        }
                        Button(action: submit) {
                            HStack(spacing: 10) {
                                if busy { ProgressView().tint(AppTheme.onAction) }
                                Text(busy ? "正在验证…" : "保存并连接")
                                if !busy { Image(systemName: "arrow.right") }
                            }
                        }.buttonStyle(HermesPrimaryButtonStyle()).disabled(password.isEmpty || busy)
                    }
                    Text("网关密钥保存在本机系统钥匙串，不会显示现有密钥。").font(.caption).foregroundStyle(.secondary).lineSpacing(3)
                }.frame(maxWidth: 480, alignment: .leading).padding(.horizontal, 28).padding(.top, 16).padding(.bottom, 32).frame(maxWidth: .infinity)
            }.scrollDismissesKeyboard(.interactively).background(AppTheme.canvas).navigationTitle("网关凭证").navigationBarTitleDisplayMode(.inline).toolbar { ToolbarItem(placement: .topBarLeading) { Button("稍后登录") { app.needsLogin = false }.accessibilityLabel("稍后登录，关闭登录页") } }
                .onChange(of: app.errorText) { _, _ in announceErrorIfNeeded() }.onChange(of: app.active.id) { _, _ in
                    cancelLogin()
                    password = ""
                    lastAnnouncedError = nil
                }.onDisappear { cancelLogin() }
        }
    }
    private var activeInstance: HermesInstance? { app.instances.indices.contains(app.activeIndex) ? app.instances[app.activeIndex] : nil }
    @ViewBuilder private var instanceSelector: some View {
        if app.instances.isEmpty {
            Label("未配置实例", systemImage: "server.rack").font(.footnote).foregroundStyle(.secondary)
        } else {
            Menu {
                ForEach(Array(app.instances.enumerated()), id: \.offset) { index, instance in
                    Button {
                        switchInstance(to: index)
                    } label: {
                        Label("\(instance.name) · \(instance.baseURL)", systemImage: index == app.activeIndex ? "checkmark" : "server.rack")
                    }.accessibilityLabel("\(instance.name)，\(instance.baseURL)").accessibilityAddTraits(index == app.activeIndex ? .isSelected : [])
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "server.rack").foregroundStyle(AppTheme.accent)
                    Text(activeInstance?.name ?? "选择实例").fontWeight(.medium)
                    Image(systemName: "chevron.up.chevron.down").font(.caption2).foregroundStyle(.secondary)
                }.font(.footnote).frame(minHeight: 44, alignment: .leading).contentShape(Rectangle())
            }.accessibilityLabel("切换实例").accessibilityValue("当前 \(activeInstance?.name ?? "未配置实例")").accessibilityHint("展开实例列表，选择要登录的实例")
        }
    }
    private func switchInstance(to index: Int) {
        guard app.instances.indices.contains(index), index != app.activeIndex else { return }
        app.switchTo(index)
        password = ""
        if !app.needsLogin { app.needsLogin = true }
    }
    private struct LoginErrorDisplay {
        let message: String
        let detail: String?
        let systemImage: String
    }

    private static let networkHints = ["网络", "超时", "连接", "断开", "互联网", "network", "timeout", "timed out", "connection", "offline", "internet", "socket", "ssl", "tls"]

    private var errorDisplay: LoginErrorDisplay? {
        guard let raw = app.errorText?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        let looksNetwork = !app.needsLogin || Self.networkHints.contains { raw.range(of: $0, options: .caseInsensitive) != nil }
        return looksNetwork ? LoginErrorDisplay(message: "网络异常，可稍后重试", detail: raw, systemImage: "wifi.exclamationmark") : LoginErrorDisplay(message: raw, detail: nil, systemImage: "exclamationmark.circle")
    }

    private func announceErrorIfNeeded(force: Bool = false) {
        guard UIAccessibility.isVoiceOverRunning, let message = errorDisplay?.message else { return }
        if !force, message == lastAnnouncedError { return }
        lastAnnouncedError = message
        UIAccessibility.post(notification: .announcement, argument: message)
    }

    private func submit() {
        guard !password.isEmpty, !busy else { return }
        let submittedPassword = password
        let instance = app.active.id
        let attempt = UUID()
        loginAttempt = attempt
        passwordFocused = false
        busy = true
        loginTask = Task {
            guard !Task.isCancelled, loginAttempt == attempt, app.active.id == instance else { return }
            await app.updateGatewayAPIKey(submittedPassword)
            guard !Task.isCancelled, loginAttempt == attempt, app.active.id == instance else { return }
            loginTask = nil
            busy = false
            if !app.needsLogin { password = "" } else { announceErrorIfNeeded(force: true) }
        }
    }

    private func cancelLogin() {
        loginAttempt = UUID()
        loginTask?.cancel()
        loginTask = nil
        busy = false
    }
}

struct SettingsView: View {
    @EnvironmentObject var app: AppState
    @Environment(\.scenePhase) private var scenePhase
    @State private var historyBytes: Int64 = 0
    @State private var historyEntries = 0
    @State private var localDataFiles = 0
    @State private var localDataBytes: Int64 = 0
    @State private var localDataCorruptFiles = 0
    @State private var localDataDirectoryUnreadable = false
    @State private var localDataStatisticsReady = false
    @State private var localDataStatisticsTicket = UUID()
    @State private var exportedLogText = ""
    @State private var activeSheet: SettingsSheet?
    @State private var logEmptyReason: String?
    @State private var logScopes: [RuntimeLogRecorder.ScopeSummary] = []
    @State private var selectedLogScope: String?
    @State private var localLogFiles: [URL] = []
    @State private var pendingRemoval: UUID?
    @State private var showClearHistoryConfirm = false
    @State private var notificationAuthStatus: TaskNotificationAuthorization = .notDetermined
    @AppStorage("chatReturnSends") private var returnSends = true
    @AppStorage("hermesAppearance") private var appearance = "system"
    @AppStorage(NotificationPreference.Key.approval.rawValue) private var notifyApproval = true
    @AppStorage(NotificationPreference.Key.finished.rawValue) private var notifyFinished = true
    @AppStorage(NotificationPreference.Key.recovery.rawValue) private var notifyRecovery = true
    @AppStorage(NotificationPreference.Key.sound.rawValue) private var notifySound = false

    private var localDataHealthy: Bool { localDataStatisticsReady && !localDataDirectoryUnreadable && localDataCorruptFiles == 0 }

    private var notificationPreferenceValues: [Bool] { [notifyApproval, notifyFinished, notifyRecovery] }
    private var notificationAuthorizationLabel: String {
        switch notificationAuthStatus {
        case .notDetermined: return "尚未申请"
        case .denied: return "未授权"
        case .authorized: return "已授权"
        case .provisional: return "临时授权"
        }
    }

    private func settingsSection<Content: View>(_ header: String, footer: String, @ViewBuilder content: () -> Content) -> some View {
        Section {
            content()
        } header: {
            Text(header)
        } footer: {
            Text(footer)
        }
    }

    private var connectionSettings: some View {
        settingsSection("连接的实例", footer: "点选切换实例；右侧菜单可编辑名称、地址及网关密钥，或移除实例。至少保留一个。") {
            ForEach(Array(app.instances.enumerated()), id: \.offset) { index, instance in
                HStack(spacing: 4) {
                    Button {
                        app.switchTo(index)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "server.rack").font(.body).foregroundStyle(index == app.activeIndex ? AppTheme.accent : Color.secondary).frame(width: 24)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(instance.name).font(.subheadline.weight(.medium)).foregroundStyle(.primary)
                                Text(instance.baseURL).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                            Spacer(minLength: 4)
                            if index == app.activeIndex { Image(systemName: "checkmark.circle.fill").foregroundStyle(AppTheme.accent) }
                        }.padding(.vertical, 4).frame(minHeight: 52)
                    }.accessibilityAddTraits(index == app.activeIndex ? .isSelected : [])

                    Menu {
                        Button {
                            activeSheet = .editInstance(instance.id)
                        } label: {
                            Label("编辑实例", systemImage: "pencil")
                        }
                        Button(role: .destructive) {
                            pendingRemoval = instance.id
                        } label: {
                            Label("移除实例", systemImage: "trash")
                        }.disabled(!app.canDeleteInstance)
                        if !app.canDeleteInstance { Text("至少保留一个实例") }
                    } label: {
                        Image(systemName: "ellipsis.circle").font(.body).foregroundStyle(.secondary).frame(width: 44, height: 44).contentShape(Rectangle())
                    }.accessibilityLabel("「\(instance.name)」的更多操作").accessibilityHint(app.canDeleteInstance ? "可编辑或移除该实例" : "可编辑该实例；至少保留一个实例").confirmationDialog("移除「\(instance.name)」？", isPresented: removalBinding(for: instance), titleVisibility: .visible) {
                        Button("移除实例", role: .destructive) { removeInstance(id: instance.id) }
                        Button("取消", role: .cancel) { pendingRemoval = nil }
                    } message: {
                        Text("会同时删除该实例的本地历史缓存、草稿与消息队列。此操作无法撤销，只有服务端会话不受影响。")
                    }
                }
            }
            Button {
                activeSheet = .addInstance
            } label: {
                Label("添加实例", systemImage: "plus.circle")
            }.frame(minHeight: 44)
        }
    }

    private var inputSettings: some View { settingsSection("输入", footer: "关闭后回车键换行，仍可点输入栏箭头发送。") { Toggle("回车键发送消息", isOn: $returnSends) } }

    private var historySettings: some View {
        settingsSection("历史缓存", footer: "再次打开会话时先显示已保存的历史，再联网同步。清除入口在页面底部的「危险操作」。") {
            LabeledContent("本地历史", value: "\(historyEntries) 个会话")
            LabeledContent("占用空间", value: ByteCountFormatter.string(fromByteCount: historyBytes, countStyle: .file))
        }
    }

    private var localSettings: some View {
        settingsSection("本地数据", footer: "草稿和消息队列保存在受保护的应用数据目录，排除系统备份；正文不会写入诊断日志。") {
            HStack(spacing: 12) {
                Image(systemName: localDataStatisticsReady ? (localDataHealthy ? "checkmark.shield.fill" : "exclamationmark.triangle.fill") : "clock").foregroundStyle(localDataStatisticsReady ? (localDataHealthy ? AppTheme.success : AppTheme.warning) : Color.secondary)
                VStack(alignment: .leading, spacing: 3) {
                    Text(localDataStatisticsReady ? (localDataHealthy ? "草稿与队列已保护" : "本地数据需要检查") : "正在检查本地数据").font(.subheadline.weight(.medium))
                    Text(localDataStatus).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }.padding(.vertical, 3)
            LabeledContent("本地草稿与队列", value: ByteCountFormatter.string(fromByteCount: localDataBytes, countStyle: .file))
        }
    }

    private var localDataStatus: String {
        if !localDataStatisticsReady { return "正在读取当前账号的本地记录。" }
        if localDataDirectoryUnreadable { return "存储目录暂不可读，不能确认记录完整性。" }
        if localDataHealthy { return "当前账号 \(localDataFiles) 个文件；写入后会回读验证。" }
        return "发现 \(localDataCorruptFiles) 个无法验证的文件。进入会话的恢复中心查看。"
    }

    private var accountSettings: some View {
        Section("账号") {
            LabeledContent("网关认证") { Text(app.needsInstanceSetup ? "需要配置 Gateway" : (app.needsLogin ? "需要更新密钥" : "使用 API 密钥")).foregroundStyle(app.needsLogin ? Color.secondary : AppTheme.success) }
            Button {
                app.needsLogin = true
            } label: {
                Label("更新网关密钥", systemImage: "key")
            }
            Button {
                Task { await app.refresh() }
            } label: {
                Label("刷新会话", systemImage: "arrow.clockwise")
            }
            Button {
                app.clearAllCompletions()
            } label: {
                Label("清除会话完成标记", systemImage: "checkmark.circle")
            }.disabled(app.completedSessionIDs.isEmpty)
            if let warning = app.credentialWarning { Label(warning, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(AppTheme.warning).fixedSize(horizontal: false, vertical: true) }
        }
    }

    private var diagnosticSettings: some View {
        settingsSection("诊断", footer: "体验诊断默认关闭，只记录有上限的性能数字，不记录正文、会话标识、地址或凭据；报告不会自动上传。日志只保存在本机，导出后由你决定是否分享。开启后会周期采样帧耗时，采样本身会略微影响流畅度。") {
            NavigationLink("体验诊断") { ChatPerformanceView() }
            if logScopes.isEmpty {
                Text("暂无日志。发一条消息或上传附件后回来查看。").font(.caption).foregroundStyle(.secondary)
            } else {
                Picker("日志分区", selection: Binding(get: { selectedLogScope ?? logScopes[0].key }, set: { selectedLogScope = $0 })) { ForEach(logScopes) { scope in Text("\(scope.label)（\(scope.entryCount)）").tag(scope.key) } }.pickerStyle(.menu)
            }
            Button {
                showSelectedLog()
            } label: {
                Label("查看所选日志", systemImage: "doc.text.magnifyingglass")
            }.disabled(logScopes.isEmpty)
            Button {
                exportLogFile()
            } label: {
                Label("导出日志文件…", systemImage: "square.and.arrow.up")
            }.disabled(logScopes.isEmpty)
            if !localLogFiles.isEmpty {
                Button {
                    shareLocalSnapshot(localLogFiles[0])
                } label: {
                    Label("分享失败留底（最近 \(localLogFiles.count) 份）", systemImage: "tray.and.arrow.up")
                }
            }
        }
    }

    private var cleanupSettings: some View {
        settingsSection("危险操作", footer: "移除实例会同时删除该实例的本地历史缓存、草稿与消息队列。这些都无法撤销，只有服务端会话不受影响。") {
            if app.clearingHistory {
                ProgressView().frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).accessibilityElement(children: .ignore).accessibilityLabel("正在清除本地历史缓存")
            } else {
                Button(role: .destructive) {
                    showClearHistoryConfirm = true
                } label: {
                    Text("清除本地历史缓存").foregroundStyle(AppTheme.danger)
                }.frame(minHeight: 44)
            }
        }
    }

    private var appearanceSettings: some View {
        Section("显示") {
            Picker("外观", selection: $appearance) {
                Text("跟随系统").tag("system")
                Text("浅色").tag("light")
                Text("深色").tag("dark")
            }
        }
    }

    private var notificationSettings: some View {
        Section {
            if notificationAuthStatus == .denied { Label("iOS 系统通知已关闭；下面的偏好仍会保存，但暂时无法发出提醒。", systemImage: "bell.slash.fill").font(.footnote).foregroundStyle(AppTheme.warning).fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isStaticText) }
            Toggle("等待你确认", isOn: $notifyApproval)
            Toggle("后台处理完成", isOn: $notifyFinished)
            Toggle("后台恢复需处理", isOn: $notifyRecovery)
            Toggle("声音", isOn: $notifySound)
        } header: {
            Text("通知")
        } footer: {
            VStack(alignment: .leading, spacing: 8) {
                Text("只在本机观察到事实时提醒。App 被系统结束后不会再收到——那需要服务端推送。")
                Text("系统授权：" + notificationAuthorizationLabel)
                if notificationAuthStatus == .notDetermined { Button("启用系统通知权限") { Task { await updateNotificationAuthorization(requestIfNeeded: true) } }.font(.footnote.weight(.semibold)) }
                if notificationAuthStatus == .denied { Button("通知权限未开启，前往系统设置") { openNotificationSystemSettings() }.font(.footnote.weight(.semibold)) }
            }
        }.task { await updateNotificationAuthorization() }.onChange(of: notificationPreferenceValues) { old, new in
            guard zip(old, new).contains(where: { !$0.0 && $0.1 }) else { return }
            Task { await updateNotificationAuthorization(requestIfNeeded: true) }
        }
    }

    private func updateNotificationAuthorization(requestIfNeeded: Bool = false) async {
        var status = await SystemNotificationDeliverer.shared.authorizationStatus()
        if requestIfNeeded && status == .notDetermined { status = await SystemNotificationDeliverer.shared.requestAuthorization() }
        notificationAuthStatus = status
    }

    private func openNotificationSystemSettings() {
        #if canImport(UIKit)
            guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
            UIApplication.shared.open(url)
        #endif
    }

    private func settingsPage<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        Form { content() }.scrollContentBackground(.hidden).background(AppTheme.canvas).navigationTitle(title).navigationBarTitleDisplayMode(.inline).toolbar {
            ToolbarItem(placement: .topBarTrailing) { Button("完成") { app.showSettings = false }.fontWeight(.medium).accessibilityIdentifier("HermesSettingsDismiss") }
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 14) {
                        HermesLogo(size: 48)
                        VStack(alignment: .leading, spacing: 5) {
                            Text("Hermes").font(.title3.weight(.semibold))
                            Text("版本 \(AppTheme.version) · \(AppTheme.build)").font(.caption).foregroundStyle(.secondary)
                        }
                    }.padding(.vertical, 8)
                } header: {
                    Text("关于")
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("更新时直接覆盖安装，保留本地登录状态。")
                        Text("清晰、可靠、顺手。")
                    }
                }
                Section {
                    settingsLink("连接与账号", symbol: "server.rack") {
                        connectionSettings
                        accountSettings
                    }
                    settingsLink("外观与输入", symbol: "paintpalette") {
                        appearanceSettings
                        inputSettings
                    }
                    settingsLink("通知", symbol: "bell") { notificationSettings }
                    settingsLink("本地数据", symbol: "externaldrive") {
                        historySettings
                        localSettings
                        cleanupSettings
                    }
                    settingsLink("诊断与日志", symbol: "stethoscope") { diagnosticSettings }
                }
            }.scrollContentBackground(.hidden).onAppear { reloadLogScopes() }.onChange(of: app.activeChangeToken) { _, _ in resetScopedState() }.background(AppTheme.canvas).navigationTitle("设置").navigationBarTitleDisplayMode(.inline).task(id: [
                app.historyInstanceID, app.historyAccountScope,
            ]) { await updateHistoryStatistics() }.onChange(of: scenePhase) { _, phase in
                guard phase == .active else { return }
                Task { await updateNotificationAuthorization() }
            }.toolbar { ToolbarItem(placement: .topBarTrailing) { Button("完成") { app.showSettings = false }.fontWeight(.medium).accessibilityIdentifier("HermesSettingsDismiss") } }.sheet(item: $activeSheet) { sheet in
                switch sheet {
                case .logPreview:
                    NavigationStack {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 12) {
                                if let logEmptyReason { Text(logEmptyReason).font(.caption).foregroundStyle(.secondary) }
                                if !exportedLogText.isEmpty { Text(exportedLogText).font(.system(.caption, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                            }.frame(maxWidth: .infinity, alignment: .leading).padding()
                        }.navigationTitle("所选日志").navigationBarTitleDisplayMode(.inline).toolbar { ToolbarItem(placement: .topBarTrailing) { Button("完成") { activeSheet = nil } } }
                    }
                case .addInstance: AddInstanceView(app: app) { activeSheet = nil }
                case .editInstance(let id): if let item = app.instances.first(where: { $0.id == id }) { AddInstanceView(app: app, editing: item) { activeSheet = nil }.id(id) } else { Text("该实例已被移除").padding() }
                case .share(let url): ShareSheet(items: [url]) { if url.deletingLastPathComponent().standardizedFileURL == FileManager.default.temporaryDirectory.standardizedFileURL { try? FileManager.default.removeItem(at: url) } }
                }
            }.confirmationDialog("清除本地历史缓存？", isPresented: $showClearHistoryConfirm, titleVisibility: .visible) {
                Button("清除", role: .destructive) {
                    Task {
                        await app.clearCachedHistory()
                        await updateHistoryStatistics()
                    }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("会删除 \(historyEntries) 个会话的本地缓存（\(ByteCountFormatter.string(fromByteCount: historyBytes, countStyle: .file))）。服务端会话不受影响，此操作无法撤销。")
            }
        }
    }

    private func settingsLink<Content: View>(_ title: String, symbol: String, @ViewBuilder content: () -> Content) -> some View {
        NavigationLink {
            settingsPage(title, content: content)
        } label: {
            Label(title, systemImage: symbol)
        }
    }

    private func resetScopedState() {
        activeSheet = nil
        exportedLogText = ""
        logEmptyReason = nil
        selectedLogScope = nil
        pendingRemoval = nil
        showClearHistoryConfirm = false
        reloadLogScopes()
    }

    private func removalBinding(for instance: HermesInstance) -> Binding<Bool> { Binding(get: { pendingRemoval == instance.id }, set: { if !$0 { pendingRemoval = nil } }) }

    private func removeInstance(id: UUID) {
        pendingRemoval = nil
        guard let index = app.instances.firstIndex(where: { $0.id == id }) else { return }
        app.deleteInstance(at: IndexSet(integer: index))
    }

    private func reloadLogScopes() {
        logScopes = RuntimeLogRecorder.shared.recentScopes()
        if let selected = selectedLogScope, !logScopes.contains(where: { $0.key == selected }) { selectedLogScope = nil }
        if selectedLogScope == nil { selectedLogScope = logScopes.first?.key }
        localLogFiles = RuntimeLogRecorder.shared.localSnapshots()
    }

    private func showLogPreview(_ text: String, reason: String? = nil) {
        exportedLogText = text
        logEmptyReason = reason
        activeSheet = .logPreview
    }

    private func shareLocalSnapshot(_ url: URL) {
        guard RuntimeLogRecorder.shared.localSnapshots().contains(url) else {
            reloadLogScopes()
            showLogPreview("", reason: "这份留底已不属于当前账号或已被清理，请重新选择。")
            return
        }
        activeSheet = .share(url)
    }

    private func showSelectedLog() {
        reloadLogScopes()
        let resolved = selectedLogScope.flatMap { key in logScopes.first(where: { $0.key == key }) } ?? logScopes.first
        guard let resolved else {
            showLogPreview("", reason: "没有可用的日志分区。先在会话里发一条消息，再回到这里查看。")
            return
        }
        selectedLogScope = resolved.key
        let text = RuntimeLogRecorder.shared.snapshot(scopeKey: resolved.key)
        showLogPreview(text, reason: text.isEmpty ? "「\(resolved.label)」分区存在但没有记录。日志只保留本次启动后的内容，重启 App 会清空。" : nil)
    }

    private func exportLogFile() {
        reloadLogScopes()
        guard let key = selectedLogScope ?? logScopes.first?.key, let exported = RuntimeLogRecorder.shared.export(scopeKey: key) else {
            showLogPreview("", reason: "该分区没有可导出的日志内容。")
            return
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(exported.filename)
        do {
            try Data(exported.text.utf8).write(to: url, options: .atomic)
            activeSheet = .share(url)
        } catch { showLogPreview(String(decoding: Data(exported.text.utf8), as: UTF8.self), reason: "写入临时文件失败，以下为内存中的日志内容。") }
    }

    private func updateHistoryStatistics() async {
        let ticket = UUID()
        localDataStatisticsTicket = ticket
        localDataStatisticsReady = false
        let instance = app.historyInstanceID
        let account = app.historyAccountScope
        let root = LocalDataFileStore.defaultRoot
        async let history = ChatHistoryStore.statistics()
        let local = await Task.detached(priority: .utility) { LocalDataFileStore.statistics(instanceID: instance, accountScope: account, rootDirectory: root) }.value
        let value = await history
        guard !Task.isCancelled, localDataStatisticsTicket == ticket, app.historyInstanceID == instance, app.historyAccountScope == account else { return }
        historyBytes = value.bytes
        historyEntries = value.entries
        localDataFiles = local.files
        localDataBytes = local.payloadBytes
        localDataCorruptFiles = local.corruptFiles
        localDataDirectoryUnreadable = local.directoryUnreadable
        localDataStatisticsReady = true
    }
}

private enum SettingsSheet: Identifiable {
    case logPreview, addInstance
    case share(URL)
    case editInstance(UUID)

    var id: String {
        switch self {
        case .logPreview: return "logPreview"
        case .share(let url): return "share-" + url.absoluteString
        case .addInstance: return "addInstance"
        case .editInstance(let id): return "editInstance-" + id.uuidString
        }
    }
}
