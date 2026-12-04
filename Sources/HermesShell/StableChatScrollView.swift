import SwiftUI
import UIKit
import Textual

struct ChatListSnapshot: Equatable {
    var items: [ChatRowItem]
    var itemsStamp: ChatTimelineItemsStamp? = nil
    var states: [String: ChatCellState]
    var actionsEnabled: Bool
    var capabilities: BackendCapabilities = .gateway
    var status: SessionPresentationState
    var olderOffset: Int
    var loadingOlder: Bool
    var canLoadOlder: Bool
    var olderLimitReached = false
    var dynamicTypeSize: DynamicTypeSize
    var colorScheme: ColorScheme
    var focusedRowID: String? = nil
    var findQuery: String = ""
    var findOrdinal: Int? = nil
    var canResendPending = false
    var pendingMessageID: String? = nil
    var pendingBusy = false

    static func == (lhs: Self, rhs: Self) -> Bool {
        ChatTimelineItemsEquality.equal(lhs.items, stamp: lhs.itemsStamp,
                                        rhs.items, stamp: rhs.itemsStamp)
            && lhs.states == rhs.states
            && lhs.actionsEnabled == rhs.actionsEnabled
            && lhs.capabilities == rhs.capabilities
            && lhs.status == rhs.status
            && lhs.olderOffset == rhs.olderOffset
            && lhs.loadingOlder == rhs.loadingOlder
            && lhs.canLoadOlder == rhs.canLoadOlder
            && lhs.olderLimitReached == rhs.olderLimitReached
            && lhs.dynamicTypeSize == rhs.dynamicTypeSize
            && lhs.colorScheme == rhs.colorScheme
            && lhs.focusedRowID == rhs.focusedRowID
            && lhs.findQuery == rhs.findQuery
            && lhs.findOrdinal == rhs.findOrdinal
            && lhs.canResendPending == rhs.canResendPending
            && lhs.pendingMessageID == rhs.pendingMessageID
            && lhs.pendingBusy == rhs.pendingBusy
    }
}

struct ChatScrollCommand: Equatable {
    var sequence = 0
    var animated = false
    var targetID: String? = nil
    var offsetInRow: Double = 0
    var findOrdinal: Int? = nil
    var focusTurn = false
}

struct StableChatScrollView: UIViewControllerRepresentable {
    @Environment(\.isScrollEnabled) private var isScrollEnabled
    let snapshot: ChatListSnapshot
    let isGenerating: Bool
    let command: ChatScrollCommand
    let row: (ChatRowItem) -> AnyView
    let footer: () -> AnyView
    let onDistance: (Double) -> Void
    let onLoadOlder: () -> Void
    let onBackgroundTap: () -> Void
    let onReadingPosition: (ChatReadingPosition) -> Void
    let onUserScroll: () -> Void
    var onControllerReady: ((ChatScrollController) -> Void)? = nil
    var onFindLocationUnavailable: (() -> Void)? = nil

    func makeUIViewController(context: Context) -> ChatScrollController {
        let controller = ChatScrollController()
        onControllerReady?(controller)
        return controller
    }

    static func dismantleUIViewController(_ controller: ChatScrollController, coordinator: ()) {
        controller.persistReadingPosition()
    }

    func updateUIViewController(_ controller: ChatScrollController, context: Context) {
        if controller.scrollView.isScrollEnabled != isScrollEnabled {
            controller.scrollView.isScrollEnabled = isScrollEnabled
            if isScrollEnabled { controller.horizontalBackPan = false }
        }
        controller.receive(self)
    }
}

struct ChatMeasuredContent: View {
    let content: AnyView
    let rendering: ChatRowRenderState
    let generation: UInt64
    let onHeight: (CGFloat) -> Void

    var body: some View {
        content
            .environment(\.chatRenderState, rendering)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { onHeight($0) }
            .onChange(of: generation, initial: true) { _, token in rendering.didMount(token) }
            .transaction { transaction in
                transaction.animation = nil
                transaction.disablesAnimations = true
            }
    }
}

final class ChatScrollController: UIViewController, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    final class MountedRow {
        let host: UIHostingController<ChatMeasuredContent>
        let rendering: ChatRowRenderState
        var generation: UInt64
        var restoring: Bool
        var lastUse: UInt64 = 0
        init(host: UIHostingController<ChatMeasuredContent>, rendering: ChatRowRenderState,
             generation: UInt64, restoring: Bool) {
            self.host = host
            self.rendering = rendering
            self.generation = generation
            self.restoring = restoring
        }
    }

    let scrollView = UIScrollView()
    var mounted: [String: MountedRow] = [:]
    var heights: [String: CGFloat] = [:]
    var itemByID: [String: ChatRowItem] = [:]
    var costs: [String: Int] = [:]
    var order: [String] = []
    private var itemIDs: [String] = []
    private var orderLeading: [String] = []
    private var orderTrailing: [String] = []
    var indexByID: [String: Int] = [:]
    var frames: [ChatViewportLayout.Frame] = []
    var frameIndexByID: [String: Int] = [:]
    var bottomPadding: Double = 0
    var geometryViewportHeight: Double = 0
    var geometryStructureVersion: UInt64 = 0
    var committedGeometryVersion: UInt64 = .max
    var pendingGeometryDeltas: [String: CGFloat] = [:]
    nonisolated(unsafe) var notificationTokens: [NSObjectProtocol] = []
    var attached = Set<String>()
    var preparation = ChatPreparationQueue(pendingLimit: 6)
    var preparationIndex = ChatPreparationIndex()
    var dirty = Set<String>()
    var unmeasured: [String: Date] = [:]
    var committed = Set<String>()
    var wantedHosts = Set<String>()
    var visibleHosts = Set<String>()
    var interactionHosts = Set<String>()
    var interactionDirty = false
    var selectionDirty = false
    var cachedInteractionHosts = Set<String>()
    var cachedSelectionActive = false
    var measurementBand = Set<String>()
    var workScheduled = false
    var current: StableChatScrollView?
    var pending: StableChatScrollView?
    var policy = ChatScrollState()
    var horizontalBackPan = false
    private var lastCommand = 0
    var navigationTarget: ChatScrollCommand?
    var navigationDetached = false
    var turnReading = ChatTurnReadingState()
    var manualTurnAnchor: (id: String, screenTop: Double)?
    var resizingViewport = false
    var findRetryScheduled = false
    var findRetries = 0
    var applying = false
    var scheduled = false
    var pendingHeights: [String: CGFloat] = [:]
    var windowContentVersion: UInt64 = 0
    var lastWindowSignature: ChatScrollWindowSignature?
    private var lastSize = CGSize.zero
    var needsMeasurement = false
    private var viewportDirty = false
    var animatedJump = false
    nonisolated(unsafe) var animatedJumpWatchdog: DispatchWorkItem?
    static let animatedJumpTimeout: TimeInterval = 1.0
    var hasInteracted = false
    var requestedPage: Int?
    var publishingDistance = false
    var accessClock: UInt64 = 0
    var generation: UInt64 = 0
    var memoryConstrained = false
    var publishSample: ChatPerformanceRecorder.Sample?
    var commitPassSample: ChatPerformanceRecorder.Sample?
    var firstPaintSample: ChatPerformanceRecorder.Sample?
    var hasReportedFirstPaint = false
    var paginationSample: ChatPerformanceRecorder.Sample?
    var loadedMessageCount = 0

    static let footerID = "__chat_status"
    static let historyID = "__chat_history"
    var inMotion: Bool {
        scrollView.isTracking || scrollView.isDragging || scrollView.isDecelerating || animatedJump
    }

    private let scrollTraceLabel = UILabel()
    var scrollTraceEnabled: Bool {
        ProcessInfo.processInfo.arguments.contains("--hermes-scroll-trace")
    }

    func publishScrollTrace(reason: String, resolvedTarget: Double? = nil,
                            anchorID: String? = nil, beforeOffset: Double? = nil,
                            offsetAfterResize: Double? = nil) {
        guard scrollTraceEnabled else { return }
        let selectedID = turnReading.rowID ?? anchorID ?? navigationTarget?.targetID
        let contentFrame = selectedID.flatMap { frame(for: $0) }
        let userFrame: CGRect?
        if let selectedID, let host = mounted[selectedID]?.host.view {
            userFrame = host.convert(host.bounds, to: nil)
        } else {
            userFrame = nil
        }
        let transcriptFrame = scrollView.convert(scrollView.bounds, to: nil)
        func number(_ value: Double?) -> String {
            guard let value, value.isFinite else { return "none" }
            return String(format: "%.2f", value)
        }
        func rect(_ value: CGRect?) -> String {
            guard let value else { return "none" }
            return String(format: "(%.2f,%.2f,%.2f,%.2f)",
                          Double(value.minX), Double(value.minY),
                          Double(value.width), Double(value.height))
        }
        let rowContent = contentFrame.map {
            String(format: "(top=%.2f,height=%.2f,bottom=%.2f)", $0.top, $0.height, $0.bottom)
        } ?? "none"
        let focusApplied = turnReading.rowID != nil && navigationTarget == nil
        scrollTraceLabel.accessibilityValue = [
            "reason=\(reason)",
            "focus=\(focusApplied ? "applied" : "pending")",
            "offset=\(number(Double(scrollView.contentOffset.y)))",
            "target=\(number(resolvedTarget))",
            "turnTarget=\(number(turnReading.targetOffset))",
            "turnAnchor=\(turnReading.rowID ?? "none")",
            "viewportAnchor=\(anchorID ?? "none")",
            "rowContent=\(rowContent)",
            "userFrame=\(rect(userFrame))",
            "transcriptFrame=\(rect(transcriptFrame))",
            "contentSize=\(number(Double(scrollView.contentSize.height)))",
            "viewport=\(number(Double(scrollView.bounds.height)))",
            "inMotion=\(inMotion)",
            "phase=\(String(describing: turnReading.phase))",
            "navigationTarget=\(navigationTarget?.targetID ?? "none")",
            "beforeCommitOffset=\(number(beforeOffset))",
            "offsetAfterResize=\(number(offsetAfterResize))",
            "following=\(policy.following)"
        ].joined(separator: ";")
    }

    override func loadView() {
        view = UIView()
        view.backgroundColor = .clear
        view.clipsToBounds = true
        scrollView.backgroundColor = .clear
        scrollView.delegate = self
        scrollView.alwaysBounceVertical = true
        scrollView.isDirectionalLockEnabled = true
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.automaticallyAdjustsScrollIndicatorInsets = false
        scrollView.keyboardDismissMode = .interactive
        view.addSubview(scrollView)
        if scrollTraceEnabled {
            scrollTraceLabel.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
            scrollTraceLabel.alpha = 0.1
            scrollTraceLabel.isAccessibilityElement = true
            scrollTraceLabel.accessibilityIdentifier = "HermesScrollTrace"
            scrollTraceLabel.accessibilityLabel = "Hermes scroll trace"
            scrollTraceLabel.isUserInteractionEnabled = false
            view.addSubview(scrollTraceLabel)
        }

        let tap = UITapGestureRecognizer(target: self, action: #selector(backgroundTapped))
        tap.cancelsTouchesInView = false
        tap.delegate = self
        scrollView.addGestureRecognizer(tap)
        observeInteractionEvents()
    }

    deinit {
        for token in notificationTokens { NotificationCenter.default.removeObserver(token) }
        animatedJumpWatchdog?.cancel()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !hasReportedFirstPaint else { return }
        if frames.isEmpty {
            if firstPaintSample == nil { firstPaintSample = ChatPerformanceRecorder.shared.begin() }
        } else {
            hasReportedFirstPaint = true
        }
    }

    func receive(_ input: StableChatScrollView) {
        loadViewIfNeeded()
        if ChatPerformanceRecorder.shared.isRecording {
            publishSample = ChatPerformanceRecorder.shared.begin()
        }
        if !hasReportedFirstPaint, firstPaintSample == nil,
           ChatPerformanceRecorder.shared.isRecording {
            firstPaintSample = ChatPerformanceRecorder.shared.begin()
        }
        if current?.isGenerating == true && !input.isGenerating {
            turnReading.replyCompleted()
        }
        pending = input
        if input.command.sequence != lastCommand {
            manualTurnAnchor = nil
            if !input.command.focusTurn { turnReading.reset() }
            findRetries = 0
            endAnimatedJump()
            scrollView.setContentOffset(scrollView.contentOffset, animated: false)
            navigationTarget = input.command.targetID == nil ? nil : input.command
            navigationDetached = navigationTarget != nil
            if navigationTarget != nil {
                policy.update(distanceFromBottom: ChatScrollState.detachThreshold + 1)
            }
            flush(force: true)
            lastCommand = input.command.sequence
            if input.command.targetID != nil {
                applyNavigationIfReady()
                scheduleWork()
            } else {
                navigationTarget = nil
                turnReading.reset()
                policy.jumpToLatest()
                let bottom = max(0, scrollView.contentSize.height - scrollView.bounds.height)
                let needsAnimation = input.command.animated && abs(scrollView.contentOffset.y - bottom) > 1
                if needsAnimation {
                    beginAnimatedJump()
                }
                scrollView.setContentOffset(CGPoint(x: 0, y: bottom), animated: needsAnimation)
                flush(force: true)
            }
            publishDistance()
        } else if !inMotion {
            flush()
        }
    }

    func beginAnimatedJump() {
        animatedJump = true
        animatedJumpWatchdog?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.animatedJump else { return }
            self.animatedJump = false
            self.animatedJumpWatchdog = nil
            self.markInteractionDirty()
            self.flush()
            self.publishDistance()
            self.persistReadingPosition()
        }
        animatedJumpWatchdog = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.animatedJumpTimeout, execute: work)
    }

    func endAnimatedJump() {
        animatedJumpWatchdog?.cancel()
        animatedJumpWatchdog = nil
        animatedJump = false
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard !applying else { return }
        let size = view.bounds.size
        guard size.width > 0, size.height > 0 else { return }
        if ChatViewportSizePolicy.changed(
            previousWidth: Double(lastSize.width), previousHeight: Double(lastSize.height),
            width: Double(size.width), height: Double(size.height),
            scale: Double(view.traitCollection.displayScale)) {
            let anchors = captureAnchors()
            let previous = scrollView.contentOffset.y
            let widthChanged = abs(size.width - lastSize.width) > 0.5
            ChatPerformanceRecorder.shared.recordViewportChange(
                from: Double(lastSize.height), to: Double(size.height),
                offset: Double(previous), moving: inMotion)
            lastSize = size
            applying = true
            withoutAnimations {
                scrollView.frame = view.bounds
                if inMotion {
                    needsMeasurement = needsMeasurement || widthChanged
                    viewportDirty = true
                } else {
                    resizingViewport = true
                    if widthChanged || needsMeasurement { measureAll() }
                    commitLayout(anchors: anchors, previous: previous)
                    resizingViewport = false
                    viewportDirty = false
                }
            }
            applying = false
            publishDistance()
        }
        if !inMotion { flush() }
    }

    func flush(force: Bool = false) {
        guard !applying, force || !inMotion else { return }
        let input = pending ?? current
        guard let input else { return }
        let old = current?.snapshot
        let changed = old != input.snapshot
        guard changed || !pendingHeights.isEmpty || needsMeasurement || viewportDirty else {
            current = input // Refresh action closures without touching hosted views.
            pending = nil
            publishSample = nil
            updateWindow() // Resume normal pacing after a scroll with no data changes.
            return
        }
        let anchors = captureAnchors()
        let previous = scrollView.contentOffset.y
        applying = true
        withoutAnimations {
            current = input
            pending = nil
            if changed { reconcile(input, previous: old) }
            for (id, height) in pendingHeights {
                if indexByID[id] != nil {
                    let rounded = roundedHeight(height)
                    let previousHeight = heights[id]
                    heights[id] = rounded
                    unmeasured.removeValue(forKey: id)
                    if previousHeight == nil {
                        geometryStructureVersion &+= 1
                    } else if rounded != previousHeight {
                        pendingGeometryDeltas[id] = rounded
                    }
                }
            }
            pendingHeights.removeAll()
            let wasResizing = viewportDirty
            resizingViewport = wasResizing
            if needsMeasurement { measureAll() }
            commitLayout(anchors: anchors, previous: previous)
            resizingViewport = false
            viewportDirty = false
        }
        applying = false
        publishDistance()
        checkPagination()
    }

    private func reconcile(_ input: StableChatScrollView, previous: ChatListSnapshot?) {
        let sample = ChatPerformanceRecorder.shared.begin()
        defer { ChatPerformanceRecorder.shared.finish(.reconcile, sample) }
        let snapshot = input.snapshot
        if reconcileSingleChangedItem(snapshot, previous: previous) {
            return
        }
        let environmentChanged = previous?.dynamicTypeSize != snapshot.dynamicTypeSize
            || previous?.colorScheme != snapshot.colorScheme
        var newIDs: [String] = []
        newIDs.reserveCapacity(snapshot.items.count)
        var duplicated = false
        var seen = Set<String>(minimumCapacity: snapshot.items.count)
        for item in snapshot.items {
            if seen.insert(item.id).inserted { newIDs.append(item.id) } else { duplicated = true }
        }
        let leading = snapshot.olderOffset > 0 ? [Self.historyID] : []
        let trailing = snapshot.status.showsTranscriptFooter ? [Self.footerID] : []
        let delta = applyOrder(newIDs, leading: leading, trailing: trailing)
        if delta.structureChanged {
            committed = committed.filter { indexByID[$0] != nil }
            preparation.retain(Set(order))
            geometryStructureVersion &+= 1
        }
        for id in delta.removed {
            dirty.remove(id); unmeasured.removeValue(forKey: id)
            releaseHost(id)
            heights.removeValue(forKey: id)
            pendingHeights.removeValue(forKey: id)
            costs.removeValue(forKey: id)
            itemByID.removeValue(forKey: id)
            geometryStructureVersion &+= 1
            pendingGeometryDeltas.removeValue(forKey: id)
        }
        if delta.structureChanged {
            preparationIndex.update(order: order)
        }
        if snapshot.olderOffset != previous?.olderOffset { requestedPage = nil }
        var visited = Set<String>()
        var messages = 0
        let recording = ChatPerformanceRecorder.shared.isRecording
        for item in snapshot.items {
            if duplicated, !visited.insert(item.id).inserted { continue }
            let contentChanged = itemByID[item.id] != item
            if contentChanged {
                itemByID[item.id] = item
                windowContentVersion &+= 1
            }
            if recording, case .message = item.row.kind { messages += 1 }
            if costs[item.id] == nil || contentChanged { costs[item.id] = renderCost(item) }
            let geometryChanged = heights[item.id] == nil || contentChanged
                || previous?.states[item.id] != snapshot.states[item.id]
                || previous?.dynamicTypeSize != snapshot.dynamicTypeSize
            let findChanged = previous?.findQuery != snapshot.findQuery
                || ((item.id == previous?.focusedRowID || item.id == snapshot.focusedRowID)
                    && (previous?.findOrdinal != snapshot.findOrdinal || previous?.focusedRowID != snapshot.focusedRowID))
            let deliveryChanged = item.row.delivery == .unconfirmed
                && (previous?.canResendPending != snapshot.canResendPending
                    || previous?.pendingMessageID != snapshot.pendingMessageID
                    || previous?.pendingBusy != snapshot.pendingBusy)
            if geometryChanged || (mounted[item.id] != nil && (findChanged || deliveryChanged)) {
                enqueueMeasurement(item.id)
            } else if mounted[item.id] != nil,
                      previous?.actionsEnabled != snapshot.actionsEnabled
                          || previous?.capabilities != snapshot.capabilities || environmentChanged
                        || (previous?.focusedRowID != snapshot.focusedRowID
                            && (item.id == previous?.focusedRowID || item.id == snapshot.focusedRowID)) {
                preparation.enqueue(item.id)
            }
        }
        if snapshot.status.showsTranscriptFooter,
           heights[Self.footerID] == nil || previous?.status != snapshot.status || environmentChanged {
            costs[Self.footerID] = 65_536 + snapshot.status.reasoning.utf8.count * 8
            enqueueMeasurement(Self.footerID)
        }
        if snapshot.olderOffset > 0,
           heights[Self.historyID] == nil || previous?.loadingOlder != snapshot.loadingOlder
            || previous?.canLoadOlder != snapshot.canLoadOlder || environmentChanged {
            costs[Self.historyID] = 65_536
            enqueueMeasurement(Self.historyID)
        }
        loadedMessageCount = recording ? messages : 0
        trimGeometryCache()
        scheduleWork()
    }

    private func reconcileSingleChangedItem(_ snapshot: ChatListSnapshot,
                                            previous: ChatListSnapshot?) -> Bool {
        guard let previous,
              let before = previous.itemsStamp,
              let after = snapshot.itemsStamp,
              before.owner == after.owner,
              before.structureVersion == after.structureVersion,
              after.version > before.version,
              let id = after.changedItemID,
              let index = after.changedItemIndex,
              snapshot.items.indices.contains(index),
              snapshot.items[index].id == id,
              previous.items.count == snapshot.items.count,
              itemIDs.indices.contains(index),
              itemIDs[index] == id,
              (snapshot.olderOffset > 0) == !orderLeading.isEmpty,
              snapshot.status.showsTranscriptFooter == !orderTrailing.isEmpty,
              previous.states == snapshot.states,
              previous.actionsEnabled == snapshot.actionsEnabled,
              previous.capabilities == snapshot.capabilities,
              previous.status == snapshot.status,
              previous.olderOffset == snapshot.olderOffset,
              previous.loadingOlder == snapshot.loadingOlder,
              previous.canLoadOlder == snapshot.canLoadOlder,
              previous.olderLimitReached == snapshot.olderLimitReached,
              previous.dynamicTypeSize == snapshot.dynamicTypeSize,
              previous.colorScheme == snapshot.colorScheme,
              previous.focusedRowID == snapshot.focusedRowID,
              previous.findQuery == snapshot.findQuery,
              previous.findOrdinal == snapshot.findOrdinal,
              previous.canResendPending == snapshot.canResendPending,
              previous.pendingMessageID == snapshot.pendingMessageID,
              previous.pendingBusy == snapshot.pendingBusy else {
            return false
        }
        let item = snapshot.items[index]
        guard itemByID[id] != item else { return true }
        itemByID[id] = item
        costs[id] = renderCost(item)
        windowContentVersion &+= 1
        enqueueMeasurement(id)
        scheduleWork()
        return true
    }

    private func applyOrder(_ newIDs: [String], leading: [String],
                            trailing: [String]) -> (removed: [String], structureChanged: Bool) {
        let wrapperChanged = leading != orderLeading || trailing != orderTrailing
        let change = ChatRowOrderChange(previous: itemIDs, next: newIDs, wrappersChanged: wrapperChanged)
        guard change.structureChanged else { return ([], false) }
        let start = change.firstChangedIndex
        let removed = change.removed
        for id in removed { indexByID.removeValue(forKey: id) }
        itemIDs = newIDs
        orderLeading = leading
        orderTrailing = trailing
        order = leading + itemIDs + trailing
        if wrapperChanged {
            indexByID = ChatPreparationQueue.indices(for: order)
        } else {
            let offset = leading.count
            if start < newIDs.count {
                for index in start..<newIDs.count { indexByID[newIDs[index]] = offset + index }
            }
            for (index, id) in orderTrailing.enumerated() {
                indexByID[id] = offset + newIDs.count + index
            }
        }
        return (removed, true)
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        memoryConstrained = true
        let viewport = Double(scrollView.bounds.height)
        let offset = Double(scrollView.contentOffset.y)
        let visible = Set(frames[ChatViewportLayout.intersecting(in: frames,
            lower: offset, upper: offset + viewport)].map(\.id))
        for id in Array(mounted.keys) where !visible.contains(id) {
            guard let row = mounted[id], row.host.presentedViewController == nil,
                  !hasActiveInteraction(row.host.view) else { continue }
            releaseHost(id, requeue: dirty.contains(id))
        }
    }

}
