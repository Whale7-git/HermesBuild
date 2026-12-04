import SwiftUI

struct UnifiedSessionBrowser: View {
    @EnvironmentObject var app: AppState
    @Environment(\.scenePhase) private var scenePhase
    let onClose: () -> Void
    let backToSingleInstance: Bool
    let backToDrawer: Bool
    let onSingleInstance: () -> Void
    let onOpenCurrentTaskCenter: () -> Void
    let onSelect: (UnifiedSessionRecord) -> Bool

    @ObservedObject var center: UnifiedSessionModel
    @Binding var query: String
    @Binding var taskSearch: String
    @Binding var sessionScrollAnchor: String?
    @Binding var taskScrollAnchor: String?
    @Binding var sessionScrollIndex: Int
    @Binding var taskScrollIndex: Int
    @Binding var filter: Int
    @Binding var section: Int
    @State private var visibleScrollID: String?
    @State private var scrollOwnership = UnifiedBrowserScrollOwnership()
    @State private var navigationError: String?
    @State private var userRefreshing = false
    @State private var otherTaskSnapshots: [UnifiedSessionIdentity: SessionTaskStore.LoadResult] = [:]
    @State private var taskEvidenceNow = Date()

    init(center: UnifiedSessionModel, query: Binding<String>, taskSearch: Binding<String>,
         sessionScrollAnchor: Binding<String?>, taskScrollAnchor: Binding<String?>,
         sessionScrollIndex: Binding<Int>, taskScrollIndex: Binding<Int>,
         filter: Binding<Int>, section: Binding<Int>, onClose: @escaping () -> Void,
         backToSingleInstance: Bool, backToDrawer: Bool,
         onSingleInstance: @escaping () -> Void,
         onOpenCurrentTaskCenter: @escaping () -> Void,
         onSelect: @escaping (UnifiedSessionRecord) -> Bool) {
        self.center = center
        _query = query; _taskSearch = taskSearch; _sessionScrollAnchor = sessionScrollAnchor
        _taskScrollAnchor = taskScrollAnchor; _sessionScrollIndex = sessionScrollIndex
        _taskScrollIndex = taskScrollIndex; _filter = filter; _section = section
        self.onClose = onClose; self.backToSingleInstance = backToSingleInstance
        self.backToDrawer = backToDrawer; self.onSingleInstance = onSingleInstance
        self.onOpenCurrentTaskCenter = onOpenCurrentTaskCenter; self.onSelect = onSelect
    }

    private var scopeStamp: String {
        app.instances.map { instance in
            let identity = identity(instance)
            return [instance.id.uuidString, identity.endpointIdentity, identity.accountScope]
                .map { "\($0.utf8.count):\($0)" }.joined()
        }.joined(separator: "|")
    }

    private func identity(_ instance: HermesInstance) -> UnifiedSessionIdentity {
        let endpoint = ChatHistoryIdentity.instanceID(id: instance.id, baseURL: instance.baseURL)
        return UnifiedSessionIdentity(instanceID: instance.id, endpointIdentity: endpoint,
            accountScope: ChatHistoryIdentity.accountScope(instanceID: endpoint))
    }

    private func sources() -> [UnifiedSessionSource] {
        app.instances.map { instance in
            let id = identity(instance)
            let backend: GatewayBackend
            if instance.id == app.active.id && instance.baseURL == app.active.baseURL {
                backend = app.api
            } else {
                backend = AppState.makeBackend(for: instance)
            }
            let search: (@MainActor (String) async throws -> [SessionSearchHit])?
            if backend.capabilities.searchesFullBody {
                search = { query in
                    try await backend.searchSessions(query: query).hits
                }
            } else {
                search = nil
            }
            var source = UnifiedSessionSource(identity: id, instanceName: instance.name,
                cached: app.unifiedCachedSessions(for: instance),
                load: { try await SessionRefreshLoader.load(api: backend, policy: .standard) },
                searchFullBody: search)
            source.cachedAt = app.unifiedCachedSessionDate(for: instance)
            return source
        }
    }

    private func runEvidence(for record: UnifiedSessionRecord) -> UnifiedRunEvidence {
        UnifiedRunEvidence.evaluate(isStreaming: record.session.isStreaming,
            lastSuccessfulList: center.lastSuccessfulListRefresh(for: record.identity),
            failed: center.failures[record.identity] != nil, now: taskEvidenceNow)
    }

    private var visible: [UnifiedSessionRecord] {
        center.records.filter { record in
            switch filter {
            case 1: return runEvidence(for: record) == .recentlyRunning
            case 2: return record.session.pinned == true
            case 3: return record.session.updatedDate.map {
                taskEvidenceNow.timeIntervalSince($0) <= 7 * 24 * 60 * 60
            } ?? false
            case 4: return runEvidence(for: record) == .historicalRunning
            default: return true
            }
        }
    }

    private var requestQuery: String { section == 1 ? "" : query }

    private func refreshTaskSnapshots() {
        guard section == 1 else { return }
        var next: [UnifiedSessionIdentity: SessionTaskStore.LoadResult] = [:]
        for instance in app.instances where instance.id != app.active.id
            || instance.baseURL != app.active.baseURL {
            next[identity(instance)] = app.unifiedTaskObservations(for: instance)
        }
        otherTaskSnapshots = next
        taskEvidenceNow = Date()
    }

    private var nextEvidenceDeadline: Date? {
        UnifiedTaskWorkspace.nextEvidenceExpiry(
            lastSuccess: app.instances.compactMap {
                center.lastSuccessfulListRefresh(for: identity($0))
            }, after: taskEvidenceNow)
    }

    private var evidenceExpiryKey: String {
        [scopeStamp, String(section),
         nextEvidenceDeadline.map { String($0.timeIntervalSince1970) } ?? "no-expiry"]
            .joined(separator: "|")
    }

    private func taskSnapshot(_ instance: HermesInstance) -> SessionTaskStore.LoadResult {
        instance.id == app.active.id && instance.baseURL == app.active.baseURL
            ? app.unifiedTaskObservations(for: instance)
            : (otherTaskSnapshots[identity(instance)] ?? .missing)
    }

    private var scopedTaskStates: [UnifiedSessionIdentity: UnifiedTaskSourceState] {
        Dictionary(uniqueKeysWithValues: app.instances.map { instance in
            let id = identity(instance)
            let observations: [String: SessionTaskObservation]
            switch taskSnapshot(instance) {
            case .loaded(let rows): observations = rows
            case .missing, .corrupt: observations = [:]
            }
            return (id, UnifiedTaskSourceState(observations: observations,
                lastSuccessfulList: center.lastSuccessfulListRefresh(for: id),
                failed: center.failures[id] != nil))
        })
    }

    private var taskEntries: [UnifiedTaskEntry] {
        let needle = taskSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        return UnifiedTaskWorkspace.entries(records: center.records,
            states: scopedTaskStates, now: taskEvidenceNow).filter {
            needle.isEmpty || $0.record.session.displayTitle.localizedStandardContains(needle)
                || $0.record.instanceName.localizedStandardContains(needle)
                || $0.status.localizedStandardContains(needle)
        }
    }

    private var damagedTaskInstances: [String] {
        app.instances.compactMap { instance in
            if case .corrupt = taskSnapshot(instance) { return instance.name }
            return nil
        }
    }

    private var visibleScrollIDs: [String] {
        section == 1 ? taskEntries.map(\.id) : visible.map(\.id)
    }
    private var failedScrollSources: Set<UnifiedSessionIdentity> { Set(center.failures.keys) }
    private var retainedTaskSourceIDs: Set<String> { Set(center.records.map(\.id)) }
    private var waitingForTaskEvidence: Bool {
        guard section == 1, let anchor = taskScrollAnchor else { return false }
        return !visibleScrollIDs.contains(anchor) && retainedTaskSourceIDs.contains(anchor)
    }
    private var waitingForBookmarkHost: Bool {
        guard let anchor = section == 1 ? taskScrollAnchor : sessionScrollAnchor else { return false }
        return !visibleScrollIDs.contains(anchor)
            && UnifiedBrowserScrollPolicy.onFailedSource(anchor, failures: failedScrollSources)
    }

    private func reconcileScrollBookmark() {
        guard !scrollOwnership.userOwnsScroll, center.hasResolvedSnapshot,
              center.loading.isEmpty else { return }
        let task = section == 1
        let next: String?
        if task {
            next = UnifiedBrowserScrollPolicy.reconcile(
                anchor: taskScrollAnchor, index: taskScrollIndex,
                available: visibleScrollIDs, resolved: true,
                failedSources: failedScrollSources,
                retainedSourceIDs: retainedTaskSourceIDs)
        } else {
            next = UnifiedBrowserScrollPolicy.reconcile(
                anchor: sessionScrollAnchor, index: sessionScrollIndex,
                available: visibleScrollIDs, resolved: true,
                failedSources: failedScrollSources)
        }
        if task { taskScrollAnchor = next } else { sessionScrollAnchor = next }
        if let next, visibleScrollIDs.contains(next), visibleScrollID != next {
            visibleScrollID = next
        }
    }

    private func restoreScrollBookmark() {
        scrollOwnership.reset()
        let task = section == 1
        visibleScrollID = UnifiedBrowserScrollPolicy.reconcile(
            anchor: task ? taskScrollAnchor : sessionScrollAnchor,
            index: task ? taskScrollIndex : sessionScrollIndex,
            available: visibleScrollIDs,
            resolved: center.hasResolvedSnapshot && center.loading.isEmpty,
            failedSources: failedScrollSources,
            retainedSourceIDs: task ? retainedTaskSourceIDs : [])
    }

    private func handleScrollEvent(_ event: UnifiedBrowserScrollEvent) {
        if case .idle = event, scrollOwnership.userOwnsScroll {
            rememberScrollBookmark(visibleScrollID)
        }
        if scrollOwnership.receive(event) { reconcileScrollBookmark() }
    }

    private func rememberScrollBookmark(_ id: String?, in target: Int? = nil) {
        let target = target ?? section
        let ids = target == 1 ? taskEntries.map(\.id) : visible.map(\.id)
        guard UnifiedBrowserScrollPolicy.shouldCapture(
            userOwnsScroll: scrollOwnership.userOwnsScroll, id: id, available: ids),
              let id, let index = ids.firstIndex(of: id) else { return }
        if target == 1 { taskScrollAnchor = id; taskScrollIndex = index }
        else { sessionScrollAnchor = id; sessionScrollIndex = index }
    }

    private func select(_ record: UnifiedSessionRecord) {
        navigationError = nil
        if !onSelect(record) { navigationError = "实例或账号已变化，请刷新后重新选择。" }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Button(action: onClose) { Image(systemName: "chevron.left").frame(width: 44, height: 44) }
                .accessibilityLabel(backToSingleInstance ? "返回当前实例会话"
                    : (backToDrawer ? "返回侧栏" : "返回聊天"))
            VStack(alignment: .leading, spacing: 2) {
                Text("全部实例").font(.title2.weight(.semibold))
                Text("跨 \(app.instances.count) 个 Hermes 实例").font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            Menu {
                Button("当前实例会话", systemImage: "server.rack", action: onSingleInstance)
                Button("刷新全部实例", systemImage: "arrow.clockwise") {
                    guard !userRefreshing else { return }
                    userRefreshing = true
                    Task {
                        let run = center.start(sources: sources(), query: requestQuery)
                        await run.value
                        userRefreshing = false
                    }
                }
            } label: {
                Group { if userRefreshing { ProgressView().controlSize(.small) }
                        else { Image(systemName: "ellipsis") } }.frame(width: 44, height: 44)
            }.accessibilityLabel("切换浏览范围与刷新")
        }.buttonStyle(.plain).padding(.horizontal, 12).padding(.top, 10)
    }

    private var controls: some View {
        Group {
            Picker("浏览内容", selection: $section) {
                Text("会话").tag(0)
                Text("任务").tag(1)
            }.pickerStyle(.segmented).padding(.horizontal, AppTheme.pagePadding).padding(.top, 5)
            if section == 1 {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("筛选任务或实例", text: $taskSearch).autocorrectionDisabled()
                        .textInputAutocapitalization(.never).submitLabel(.search)
                    if !taskSearch.isEmpty {
                        Button { taskSearch = "" } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                                .frame(width: 40, height: 44)
                        }.accessibilityLabel("清除任务筛选")
                    }
                }.padding(.leading, 12).frame(height: 44)
                    .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: AppTheme.radiusS))
                    .padding(.horizontal, AppTheme.pagePadding).padding(.vertical, 8)
            } else {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("搜索所有实例", text: $query).autocorrectionDisabled()
                        .textInputAutocapitalization(.never).submitLabel(.search)
                        .accessibilityHint("搜索会话标题和摘要")
                    if !query.isEmpty {
                        Button { query = "" } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                                .frame(width: 40, height: 44)
                        }.accessibilityLabel("清除搜索")
                    }
                }.padding(.leading, 12).frame(height: 44)
                    .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: AppTheme.radiusS))
                    .padding(.horizontal, AppTheme.pagePadding).padding(.vertical, 8)
                Picker("筛选", selection: $filter) {
                    Text("全部").tag(0); Text("最近运行").tag(1); Text("置顶").tag(2)
                    Text("近7天").tag(3); Text("待更新").tag(4)
                }.pickerStyle(.segmented).padding(.horizontal, AppTheme.pagePadding).padding(.bottom, 10)
            }
        }
    }

    @ViewBuilder private var notices: some View {
        if waitingForBookmarkHost {
            notice("原浏览位置所在实例暂不可用；已保留位置，重试后尝试恢复。",
                   symbol: "arrow.uturn.backward.circle", color: AppTheme.warning)
        }
        if waitingForTaskEvidence {
            notice("原任务条目暂不符合当前证据或筛选条件；已保留位置，不代表任务结束。",
                   symbol: "clock.badge.questionmark")
        }
        if let navigationError {
            notice(navigationError, symbol: "exclamationmark.triangle",
                   color: .orange, footnote: true)
        }
    }

    private func notice(_ text: String, symbol: String, color: Color = .secondary,
                        footnote: Bool = false) -> some View {
        Label(text, systemImage: symbol).font(footnote ? .footnote : .caption).foregroundStyle(color)
            .padding(.horizontal, AppTheme.pagePadding).padding(.vertical, 6)
    }

    @ViewBuilder private var sourceFailures: some View {
        if !center.loading.isEmpty && !center.hasResolvedSnapshot && center.records.isEmpty {
            HStack(spacing: 8) { ProgressView().controlSize(.small); Text("首次读取会话…") }
                .font(.footnote).foregroundStyle(.secondary)
                .padding(.horizontal, AppTheme.pagePadding).padding(.vertical, 8)
        }
        ForEach(app.instances) { instance in
            let id = identity(instance)
            if let error = center.failures[id] {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Image(systemName: "wifi.exclamationmark")
                        Text(instance.name).fontWeight(.medium).lineLimit(1)
                        Spacer(minLength: 0)
                        Button("重试") {
                            guard let source = sources().first(where: { $0.identity == id }) else { return }
                            Task { await center.retry(source: source, query: requestQuery) }
                        }.font(.caption.weight(.semibold)).frame(minWidth: 44, minHeight: 44)
                            .disabled(center.loading.contains(id))
                            .accessibilityLabel("重试实例 \(instance.name)")
                    }
                    Text(error).lineLimit(2)
                    Text("其他实例仍可浏览，重试仅重新请求此实例。").foregroundStyle(.secondary)
                }.font(.caption).foregroundStyle(.orange)
                    .padding(.horizontal, AppTheme.pagePadding).padding(.vertical, 6)
            }
        }
    }

    @ViewBuilder private var taskResults: some View {
        let entries = taskEntries
        let activeAttention = app.visibleTaskSummaries.filter(\.needsAttention).count
        Text("跨实例视图仅展示已关联到已加载会话的任务证据。此处没有条目，不代表本实例没有待处理事项；不会推测网关未知的运行状态。")
            .font(.caption).foregroundStyle(.secondary)
            .padding(.horizontal, AppTheme.pagePadding).padding(.vertical, 8)
        if activeAttention > 0 {
            Button(action: onOpenCurrentTaskCenter) {
                HStack(spacing: 10) {
                    Image(systemName: "checklist.checked").foregroundStyle(AppTheme.warning)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("本实例有 \(activeAttention) 项待处理").font(.subheadline.weight(.semibold))
                        Text("打开本实例任务中心，查看当前列表以外的会话")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                }.padding(12).background(AppTheme.softFill, in: RoundedRectangle(cornerRadius: AppTheme.radiusM))
                    .contentShape(Rectangle())
            }.buttonStyle(.plain).padding(.horizontal, AppTheme.pagePadding)
                .accessibilityLabel("本实例有 \(activeAttention) 项待处理，打开任务中心")
        }
        if !damagedTaskInstances.isEmpty {
            Label("部分实例的本机任务记录损坏，已保留原始数据："
                + damagedTaskInstances.joined(separator: "、"),
                systemImage: "externaldrive.badge.exclamationmark").font(.caption)
                .foregroundStyle(AppTheme.warning).padding(.horizontal, AppTheme.pagePadding).padding(.vertical, 8)
        }
        if entries.isEmpty && center.loading.isEmpty {
            HermesEmptyState(symbol: "checklist",
                title: center.failures.isEmpty ? "跨实例暂无可确认的任务" : "跨实例任务状态尚未全部确认",
                message: "可下拉刷新各实例。未在此设备打开过的回复可能无法显示在列表中，App 不会猜测它是否仍在进行。")
                .padding(.top, 44)
        }
        ForEach(UnifiedTaskEntry.Group.allCases, id: \.rawValue) { group in
            let grouped = entries.filter { $0.group == group }
            if !grouped.isEmpty {
                Text("\(group.title) · \(grouped.count)").font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, AppTheme.pagePadding).padding(.top, 15).padding(.bottom, 5)
                ForEach(grouped) { entry in
                    Button { select(entry.record) } label: {
                        SessionRowContent(title: entry.record.session.displayTitle,
                            context: entry.status + " · " + entry.record.instanceName + " · " + entry.evidence,
                            running: entry.group == .running,
                            task: app.taskSummary(for: entry.record.session.sessionId))
                            .accessibilityLabel("\(entry.record.session.displayTitle)，"
                                + "\(entry.record.instanceName)，\(entry.status)，\(entry.evidence)")
                            .accessibilityHint("打开此实例中的会话，查看并处理任务")
                    }.buttonStyle(.plain).id(entry.id)
                    Divider().padding(.horizontal, AppTheme.pagePadding)
                }
            }
        }
    }

    @ViewBuilder private var sessionResults: some View {
        if visible.isEmpty && center.loading.isEmpty {
            if !app.instances.isEmpty && center.failures.count == app.instances.count {
                HermesEmptyState(symbol: "wifi.exclamationmark", title: "所有实例读取失败",
                    message: "尚未确认会话是否为空。可分别重试失败实例。").padding(.top, 44)
            } else if !center.failures.isEmpty {
                HermesEmptyState(symbol: "wifi.exclamationmark", title: "部分实例不可用",
                    message: "其余实例暂无匹配结果；失败实例尚未完成查询。").padding(.top, 44)
            } else {
                HermesEmptyState(symbol: "square.stack", title: query.isEmpty ? "暂无会话" : "没有匹配的会话",
                    message: "可下拉刷新；网关只搜索会话标题与摘要。").padding(.top, 44)
            }
        }
        ForEach(visible) { record in
            Button { select(record) } label: {
                SessionRowContent(title: record.session.displayTitle, preview: record.excerpt,
                    context: record.instanceName + (record.matchedFullBody ? " · 正文匹配" : ""),
                    date: record.session.updatedDate, pinned: record.session.pinned == true,
                    running: runEvidence(for: record) == .recentlyRunning)
                    .accessibilityLabel("\(record.session.displayTitle)，实例 \(record.instanceName)")
            }.buttonStyle(.plain).id(record.id)
            Divider().padding(.horizontal, AppTheme.pagePadding)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            controls
            SessionRefreshList(scrollID: $visibleScrollID, onUserScroll: handleScrollEvent,
                refresh: {
                    let run = center.start(sources: sources(), query: requestQuery)
                    await run.value
                }) {
                notices
                sourceFailures
                if section == 1 { taskResults } else { sessionResults }
            }
        }.frame(maxWidth: 640).frame(maxWidth: .infinity).background(AppTheme.canvas)
        .task(id: scopeStamp + "\u{0}" + requestQuery + "\u{0}" + String(section)) {
            if section == 0 && !requestQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                do { try await Task.sleep(nanoseconds: 350_000_000) } catch { return }
            }
            guard !Task.isCancelled else { return }
            navigationError = nil
            if let run = center.refreshIfNeeded(sources: sources(), query: requestQuery,
                maxAge: section == 1 ? UnifiedTaskWorkspace.freshnessWindow : nil) { await run.value }
        }
        .task(id: scopeStamp + "|task|" + String(section) + "|host|" + String(app.activeChangeToken)) {
            refreshTaskSnapshots()
        }
        .task(id: evidenceExpiryKey) {
            guard let deadline = nextEvidenceDeadline else { return }
            do { try await Task.sleep(nanoseconds: UInt64(max(0, deadline.timeIntervalSinceNow) * 1_000_000_000)) }
            catch { return }
            guard !Task.isCancelled else { return }
            taskEvidenceNow = Date()
        }
        .onAppear { restoreScrollBookmark() }
        .onChange(of: visibleScrollID) { _, value in rememberScrollBookmark(value) }
        .onChange(of: section) { old, _ in rememberScrollBookmark(visibleScrollID, in: old); restoreScrollBookmark() }
        .onChange(of: query) { _, _ in
            resetScroll(session: true)
        }
        .onChange(of: taskSearch) { _, _ in
            resetScroll(task: true)
        }
        .onChange(of: filter) { _, _ in
            resetScroll(session: true)
        }
        .onChange(of: visibleScrollIDs) { _, _ in if scrollOwnership.datasetChanged() { reconcileScrollBookmark() } }
        .onChange(of: failedScrollSources) { _, _ in if scrollOwnership.datasetChanged() { reconcileScrollBookmark() } }
        .onChange(of: center.loading) { _, loading in
            if loading.isEmpty { taskEvidenceNow = Date(); if scrollOwnership.datasetChanged() { reconcileScrollBookmark() } }
        }
        .onChange(of: scenePhase) { old, phase in
            guard phase == .active, old != .active else { return }
            taskEvidenceNow = Date(); refreshTaskSnapshots()
            if let run = center.refreshIfNeeded(sources: sources(), query: requestQuery,
                maxAge: ForegroundListRefreshPolicy.freshnessWindow) { Task { await run.value } }
        }
        .onDisappear { center.cancel() }
    }

    private func resetScroll(session: Bool = false, task: Bool = false) {
        scrollOwnership.reset()
        if session {
            sessionScrollAnchor = nil; sessionScrollIndex = 0
            if section == 0 { visibleScrollID = nil }
        }
        if task {
            taskScrollAnchor = nil; taskScrollIndex = 0
            if section == 1 { visibleScrollID = nil }
        }
    }
}
