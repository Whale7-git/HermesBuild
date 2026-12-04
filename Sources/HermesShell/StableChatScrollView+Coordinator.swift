import SwiftUI
import UIKit
import Textual

extension ChatScrollController {
    func observeInteractionEvents() {
        removeObservers()
        let center = NotificationCenter.default
        let queue = OperationQueue.main
        func observe(_ name: Notification.Name, _ handler: @escaping () -> Void) {
            let token = center.addObserver(forName: name, object: nil, queue: queue) { _ in handler() }
            notificationTokens.append(token)
        }
        observe(UIApplication.didEnterBackgroundNotification) { [weak self] in
            self?.persistReadingPosition()
        }
        observe(UITextView.textDidBeginEditingNotification) { [weak self] in
            self?.interactionEventOccurred()
        }
        observe(UITextView.textDidChangeNotification) { [weak self] in
            self?.interactionEventOccurred()
        }
        observe(UITextField.textDidBeginEditingNotification) { [weak self] in
            self?.interactionEventOccurred()
        }
        observe(Notification.Name("UIMenuControllerWillShowMenuNotification")) { [weak self] in
            self?.interactionEventOccurred()
        }
        observe(Notification.Name("UIMenuControllerDidHideMenuNotification")) { [weak self] in
            self?.interactionEventOccurred()
        }
        observe(TextualSelectionActivity.didChangeNotification) { [weak self] in
            self?.interactionEventOccurred()
        }
    }

    private func removeObservers() {
        for token in notificationTokens { NotificationCenter.default.removeObserver(token) }
        notificationTokens.removeAll()
    }

    @objc private func interactionEventOccurred() {
        interactionDirty = true
        selectionDirty = true
        scheduleFlush()
    }

    func markInteractionDirty() {
        interactionDirty = true
        selectionDirty = true
    }

    func enqueueMeasurement(_ id: String) {
        dirty.insert(id)
        if heights[id] == nil, unmeasured[id] == nil { unmeasured[id] = Date() }
        preparation.enqueue(id)
    }

    private func mount(id: String, content: AnyView, restoring: Bool) {
        generation &+= 1
        let token = generation
        let restoring = heights[id] != nil && (restoring || mounted[id] == nil)
        let rendering = mounted[id]?.rendering ?? ChatRowRenderState()
        rendering.beginMount(token)
        rendering.onReadinessChange = { [weak self] in self?.scheduleWork() }
        rendering.update(ChatRenderContext(priority: interactionHosts.contains(id) ? .interactive
            : (visibleHosts.contains(id) ? .visible : .prefetch), isScrolling: inMotion, isActive: true))
        let root = ChatMeasuredContent(content: content, rendering: rendering, generation: token) { [weak self] height in
            self?.heightChanged(id: id, generation: token, height: height)
        }
        if let existing = mounted[id] {
            existing.generation = token
            existing.restoring = restoring
            existing.host.rootView = root
        } else {
            let sample = ChatPerformanceRecorder.shared.begin()
            defer { ChatPerformanceRecorder.shared.finish(.hostCreate, sample) }
            let host = UIHostingController(rootView: root)
            host.safeAreaRegions = []
            host.view.backgroundColor = .clear
            host.view.clipsToBounds = true
            addChild(host)
            scrollView.addSubview(host.view)
            host.didMove(toParent: self)
            mounted[id] = MountedRow(host: host, rendering: rendering, generation: token, restoring: restoring)
            attached.insert(id)
        }
        ChatPerformanceRecorder.shared.hosts(mounted: mounted.count, attached: attached.count)
        accessClock &+= 1
        mounted[id]?.lastUse = accessClock
        if let row = mounted[id], row.host.view.superview == nil {
            scrollView.addSubview(row.host.view)
            attached.insert(id)
        }
        if frame(for: id) != nil { position(id) }
        else if let row = mounted[id] {
            row.host.view.frame = CGRect(x: 0,
                y: max(scrollView.contentSize.height, scrollView.contentOffset.y + scrollView.bounds.height) + scrollView.bounds.height,
                width: scrollView.bounds.width, height: 1)
        }
        scheduleWork()
    }

    func measureAll() {
        guard scrollView.bounds.width > 0 else { needsMeasurement = true; return }
        pendingHeights.removeAll()
        measurementBand = visibleBandNeighbourhood()
        for id in order { enqueueMeasurement(id) }
        scheduleWork()
        needsMeasurement = false
    }

    func trimGeometryCache(keeping limit: Int = 400) {
        guard order.count > limit * 2 else { return }
        let keep = Set(order.suffix(limit))
        for id in costs.keys where !keep.contains(id) && !attached.contains(id) {
            costs.removeValue(forKey: id)
        }
    }

    private func visibleBandNeighbourhood() -> Set<String> {
        let offset = Double(scrollView.contentOffset.y)
        let viewport = max(1, Double(scrollView.bounds.height))
        let visible = ChatViewportLayout.intersecting(in: frames, lower: offset, upper: offset + viewport)
            .map { frames[$0].id }
        guard let first = visible.first, let last = visible.last,
              let low = indexByID[first], let high = indexByID[last] else { return [] }
        let lower = max(0, low - 2)
        let upper = min(order.count - 1, high + 2)
        guard lower <= upper else { return [] }
        return Set((lower...upper).map { order[$0] })
    }

    private func fittedHeight(_ row: MountedRow, width: CGFloat) -> CGFloat {
        let sample = ChatPerformanceRecorder.shared.begin()
        defer { ChatPerformanceRecorder.shared.finish(.rowMeasure, sample) }
        return roundedHeight(row.host.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height)
    }

    func roundedHeight(_ height: CGFloat) -> CGFloat {
        guard height.isFinite else { return 1 }
        let scale = view.window?.screen.scale ?? traitCollection.displayScale
        return max(1, ceil(height * max(1, scale)) / max(1, scale))
    }

    private func heightChanged(id: String, generation: UInt64, height: CGFloat) {
        guard attached.contains(id), let row = mounted[id], row.generation == generation,
              height.isFinite, height > 0 else { return }
        let height = roundedHeight(height)
        if preparation.active.contains(id) || dirty.contains(id) || !row.rendering.isReadyForMeasurement {
            scheduleWork()
            return
        }
        guard abs((pendingHeights[id] ?? heights[id] ?? 1) - height) > 0.25 else { return }
        pendingHeights[id] = height
        scheduleFlush()
    }

    private func scheduleFlush() {
        guard !scheduled else { return }
        scheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.scheduled = false
            self.flush()
        }
    }

    func scheduleWork() {
        guard !workScheduled else { return }
        workScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { [weak self] in
            guard let self else { return }
            self.workScheduled = false
            self.prepareBatch()
        }
    }

    private func preparationPriority() -> [String] {
        let pivot = navigationTarget?.targetID ?? (policy.following ? nil : captureAnchors().first?.id)
        if !measurementBand.isEmpty { measurementBand = measurementBand.filter { heights[$0] == nil } }
        var local = wantedHosts.union(visibleHosts).union(interactionHosts).union(measurementBand)
        if let target = navigationTarget?.targetID { local.insert(target) }
        let localPriority = preparationIndex.priority(candidates: local, pivot: pivot)
        if inMotion { return localPriority }
        let remainder = preparationIndex.priority(
            candidates: preparation.queued.union(preparation.active).subtracting(local), pivot: pivot)
        return localPriority + remainder
    }

    func prepareBatch() {
        guard current != nil, scrollView.bounds.width > 0 else { return }
        let priorities = preparationPriority()
        for id in preparation.take(prioritized: priorities, limit: 2) {
            recreate(id, restoring: heights[id] != nil)
        }
        let ready = priorities.filter {
            preparation.active.contains($0) && !preparation.queued.contains($0)
                && attached.contains($0) && mounted[$0]?.rendering.isReadyForMeasurement == true
        }
        if inMotion {
            for id in ready where !dirty.contains(id) { preparation.finish(id) }
        } else {
            var layoutTimingStarted = false
            for id in ready.prefix(2) {
                guard let row = mounted[id] else { continue }
                if !layoutTimingStarted {
                    layoutTimingStarted = true
                    commitPassSample = ChatPerformanceRecorder.shared.begin()
                }
                row.host.view.setNeedsLayout()
                row.host.view.layoutIfNeeded()
                guard row.rendering.isReadyForMeasurement else { continue }
                pendingHeights[id] = fittedHeight(row, width: scrollView.bounds.width)
                dirty.remove(id)
                row.restoring = false
                preparation.finish(id)
            }
            if !pendingHeights.isEmpty { flush() }
            if commitPassSample != nil {
                ChatPerformanceRecorder.shared.finish(.commitLayout, commitPassSample)
                commitPassSample = nil
            }
        }
        let moreReady = !inMotion && preparation.active.contains {
            !preparation.queued.contains($0) && attached.contains($0)
                && mounted[$0]?.rendering.isReadyForMeasurement == true
        }
        if moreReady || preparation.canTake(from: preparationPriority()) { scheduleWork() }
    }

    func updateWindow() {
        let sample = ChatPerformanceRecorder.shared.begin()
        defer { ChatPerformanceRecorder.shared.finish(.window, sample) }
        let viewport = Double(scrollView.bounds.height)
        guard viewport > 0 else { return }
        let offset = Double(scrollView.contentOffset.y)
        let visibleRange = ChatViewportLayout.intersecting(in: frames,
            lower: offset, upper: offset + viewport)
        let range = ChatViewportLayout.intersecting(in: frames,
            lower: offset - viewport * 1.5, upper: offset + viewport * 2.5)
        let windowSignature = ChatScrollWindowSignature(
            offset: offset, viewport: viewport,
            visibleRange: visibleRange, range: range,
            contentVersion: windowContentVersion,
            memoryConstrained: memoryConstrained,
            interactionDirty: interactionDirty)
        if windowSignature == lastWindowSignature {
            publishGauges()
            return
        }
        lastWindowSignature = windowSignature
        let visible = Set(frames[visibleRange].map(\.id))
        let interacting = activeInteractionHosts()
        let required = visible.union(interacting)
        let centre = offset + viewport / 2
        let candidates = frames[range].sorted {
            abs(($0.top + $0.bottom) / 2 - centre) < abs(($1.top + $1.bottom) / 2 - centre)
        }.map { budgetEntry($0.id) }
        let wanted = ChatRenderBudget.window(required: required.map(budgetEntry), candidates: candidates,
            limits: .init(count: memoryConstrained ? 16 : 32, cost: memoryConstrained ? 4_194_304 : 12_582_912))
        wantedHosts = wanted
        visibleHosts = visible
        interactionHosts = interacting
        for id in Array(preparation.active) where inMotion && !wanted.contains(id) {
            releaseHost(id, requeue: dirty.contains(id))
        }
        let attachedIDs = wanted.union(preparation.active)
        for id in attached.subtracting(attachedIDs) {
            guard let row = mounted[id] else { continue }
            row.host.view.removeFromSuperview()
            attached.remove(id)
        }
        for id in wanted {
            if mounted[id] == nil { preparation.enqueue(id); continue }
            guard let row = mounted[id] else { continue }
            if !attached.contains(id) {
                position(id)
                scrollView.addSubview(row.host.view)
                attached.insert(id)
            }
            if visible.contains(id) {
                accessClock &+= 1
                row.lastUse = accessClock
            }
        }
        for (id, row) in mounted {
            row.rendering.update(ChatRenderContext(
                priority: interacting.contains(id) ? .interactive : (visible.contains(id) ? .visible : .prefetch),
                isScrolling: inMotion, isActive: attachedIDs.contains(id)))
        }
        let evictions = ChatRenderBudget.victims(in: mounted.map { id, _ in budgetEntry(id) },
            keeping: attachedIDs,
            limits: .init(count: memoryConstrained ? 24 : 48, cost: memoryConstrained ? 8_388_608 : 16_777_216))
        for id in evictions { releaseHost(id) }
        ChatPerformanceRecorder.shared.hosts(mounted: mounted.count, attached: attached.count)
        publishGauges()
        resumePreparationIfNeeded()
    }

    private func publishGauges() {
        let recorder = ChatPerformanceRecorder.shared
        guard recorder.isRecording else { return }
        recorder.gauges(loadedRows: order.count, loadedMessages: loadedMessageCount,
                        measuredHeights: heights.count)
    }

    private func resumePreparationIfNeeded() {
        guard !inMotion else { return }
        if !preparation.queued.isEmpty || preparation.active.contains(where: { dirty.contains($0) }) {
            scheduleWork()
        }
    }

    private func budgetEntry(_ id: String) -> ChatRenderBudget.Entry {
        let cost: Int
        if let cached = costs[id] {
            cost = cached
        } else if let item = itemByID[id] {
            cost = renderCost(item)
            costs[id] = cost
        } else {
            cost = 65_536
        }
        return .init(id: id, cost: cost, lastUse: mounted[id]?.lastUse ?? 0)
    }

    func renderCost(_ item: ChatRowItem) -> Int {
        let bytes: Int
        switch item.row.kind {
        case .message(let message): bytes = message.content.utf8.count
        case .tools(let tools): bytes = tools.reduce(0) { $0 + $1.args.utf8.count + $1.result.utf8.count }
        case .process(let group):
            bytes = group.messages.reduce(0) { $0 + $1.content.utf8.count }
                + group.tools.reduce(0) { $0 + $1.args.utf8.count + $1.result.utf8.count }
        case .notice(let notice): bytes = notice.message.utf8.count
        case .day, .time: bytes = 0
        }
        return 65_536 + bytes * 8
    }

    private func historyLabel(_ snapshot: ChatListSnapshot) -> String {
        if snapshot.loadingOlder { return "加载更早的消息…" }
        if snapshot.olderLimitReached {
            return "已到本地历史窗口上限，更早内容可用「导出 Markdown」查看"
        }
        return "加载更早的消息"
    }

    func recreate(_ id: String, restoring: Bool) {
        guard let input = current else { return }
        if let item = itemByID[id] {
            mount(id: id, content: input.row(item), restoring: restoring)
        } else if id == Self.footerID {
            mount(id: id, content: input.footer(), restoring: restoring)
        } else if id == Self.historyID {
            let snapshot = input.snapshot
            mount(id: id, content: AnyView(
                Button { [weak self] in self?.current?.onLoadOlder() } label: {
                    HStack(spacing: 8) {
                        if snapshot.loadingOlder { ProgressView().controlSize(.small) }
                        Text(historyLabel(snapshot))
                            .font(.caption).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity, minHeight: 44)
                }.buttonStyle(.plain).disabled(!snapshot.canLoadOlder || snapshot.loadingOlder)
            ), restoring: restoring)
        }
    }

    func releaseHost(_ id: String, requeue: Bool = false) {
        guard let row = mounted.removeValue(forKey: id) else { return }
        row.rendering.onReadinessChange = nil
        row.rendering.update(ChatRenderContext(priority: .background, isActive: false))
        row.host.willMove(toParent: nil)
        row.host.view.removeFromSuperview()
        row.host.removeFromParent()
        attached.remove(id)
        if requeue || dirty.contains(id) { preparation.suspend(id) }
        else { preparation.remove(id) }
    }

    private func hasSelectedText(_ candidate: UIView) -> Bool {
        if let text = candidate as? any UITextInput, let range = text.selectedTextRange, !range.isEmpty { return true }
        return candidate.subviews.contains { hasSelectedText($0) }
    }

    func hasActiveInteraction(_ candidate: UIView) -> Bool {
        if candidate.isFirstResponder { return true }
        if let text = candidate as? any UITextInput, let range = text.selectedTextRange, !range.isEmpty { return true }
        if candidate.interactions.contains(where: {
            ($0 as? UIContextMenuInteraction).map { $0.menuAppearance != .unknown } ?? false
        }) { return true }
        if candidate.gestureRecognizers?.contains(where: { $0.state == .began || $0.state == .changed }) == true {
            return true
        }
        return candidate.subviews.contains(where: hasActiveInteraction)
    }

    private func activeInteractionHosts() -> Set<String> {
        var result = Set<String>()
        for id in attached where mounted[id]?.host.presentedViewController != nil {
            result.insert(id)
        }
        if interactionDirty {
            interactionDirty = false
            var found = Set<String>()
            for id in visibleHosts.union(interactionHosts).union(result) {
                guard let row = mounted[id], hasActiveInteraction(row.host.view) else { continue }
                found.insert(id)
            }
            cachedInteractionHosts = found
        }
        return result.union(cachedInteractionHosts.intersection(attached))
    }

    func hasSelectionInVisibleBand() -> Bool {
        guard selectionDirty else { return cachedSelectionActive }
        selectionDirty = false
        cachedSelectionActive = visibleHosts.union(interactionHosts).contains { id in
            guard let row = mounted[id] else { return false }
            return hasSelectedText(row.host.view)
        }
        return cachedSelectionActive
    }

    func withoutAnimations(_ action: () -> Void) {
        UIView.performWithoutAnimation {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            action()
            CATransaction.commit()
        }
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        let velocity = scrollView.panGestureRecognizer.velocity(in: scrollView)
        horizontalBackPan = ChatBackAxisPolicy.claimsReturn(
            horizontal: Double(velocity.x), vertical: Double(velocity.y))
        if horizontalBackPan { return }
        endAnimatedJump()
        navigationTarget = nil
        navigationDetached = false
        manualTurnAnchor = nil
        turnReading.userBeganReading()
        policy.beginManualReading()
        publishScrollTrace(reason: "pan.begin", anchorID: captureAnchors().first?.id)
        publishDistance()
        current?.onUserScroll()
        hasInteracted = true
        markInteractionDirty()
        updateWindow()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !applying, !horizontalBackPan else { return }
        updateWindow()
        let distance = max(0, scrollView.contentSize.height - scrollView.bounds.height - scrollView.contentOffset.y)
        if navigationTarget == nil && !navigationDetached,
           ChatScrollState.isUserScroll(
               tracking: scrollView.isTracking, dragging: scrollView.isDragging,
               decelerating: scrollView.isDecelerating,
               horizontalBackPan: horizontalBackPan,
               animatedJump: animatedJump, resizingViewport: resizingViewport) {
            let fingerTravel = scrollView.panGestureRecognizer.translation(in: scrollView).y
            let hadReadingOwnership = !policy.following
            policy.updateDuringManualDrag(
                distanceFromBottom: Double(distance),
                movingTowardLatest: fingerTravel < -12
            )
            if hadReadingOwnership && policy.following {
                turnReading.reset()
                manualTurnAnchor = nil
            }
        }
        publishDistance()
        checkPagination()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if horizontalBackPan {
            horizontalBackPan = false
            return
        }
        markInteractionDirty()
        if !decelerate {
            captureManualTurnAnchor()
            scheduleFlush(); persistReadingPosition()
        }
        publishScrollTrace(reason: decelerate ? "pan.end.decelerating" : "pan.end",
                           anchorID: captureAnchors().first?.id)
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        horizontalBackPan = false
        markInteractionDirty()
        captureManualTurnAnchor()
        scheduleFlush(); persistReadingPosition()
        publishScrollTrace(reason: "pan.decelerationEnded",
                           anchorID: captureAnchors().first?.id)
    }
    func captureManualTurnAnchor() {
        guard turnReading.phase == .manualReading,
              let id = turnReading.rowID, let row = frame(for: id) else {
            manualTurnAnchor = nil
            return
        }
        let viewport = Double(scrollView.bounds.height)
        let screenTop = row.top - Double(scrollView.contentOffset.y)
        guard viewport > 0, screenTop < viewport,
              screenTop + row.height > 0 else {
            manualTurnAnchor = nil
            return
        }
        manualTurnAnchor = (id: id, screenTop: screenTop)
        publishScrollTrace(reason: "manualAnchor.captured", anchorID: id)
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        endAnimatedJump()
        markInteractionDirty()
        flush()
        publishDistance()
        persistReadingPosition()
    }

    func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool {
        guard scrollView.contentOffset.y > 0 else { return false }
        beginAnimatedJump()
        navigationTarget = nil
        navigationDetached = false
        manualTurnAnchor = nil
        turnReading.userBeganReading()
        policy.update(distanceFromBottom: ChatScrollState.detachThreshold + 1)
        current?.onUserScroll()
        hasInteracted = true
        markInteractionDirty()
        return true
    }

    func scrollViewDidScrollToTop(_ scrollView: UIScrollView) {
        endAnimatedJump()
        scheduleFlush()
        checkPagination()
        persistReadingPosition()
    }

    func publishDistance() {
        guard !publishingDistance else { return }
        publishingDistance = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.publishingDistance = false
            guard self.navigationTarget == nil else { return }
            let distance = max(0, self.scrollView.contentSize.height - self.scrollView.bounds.height
                               - self.scrollView.contentOffset.y)
            let reported = ChatScrollState.geometryReportedDistance(
                Double(distance), following: self.policy.following,
                navigationDetached: self.navigationDetached)
            self.policy.update(distanceFromBottom: reported)
            self.current?.onDistance(reported)
        }
    }

    func checkPagination() {
        guard let snapshot = current?.snapshot, hasInteracted else { return }
        if scrollView.contentOffset.y > 300 { requestedPage = nil; return }
        guard scrollView.contentOffset.y < 180,
              ChatPaginationGate.allowsAutoLoad(unmeasured: unmeasured, now: Date(),
                                                canLoadOlder: snapshot.canLoadOlder,
                                                loadingOlder: snapshot.loadingOlder,
                                                olderOffset: snapshot.olderOffset,
                                                requestedPage: requestedPage) else { return }
        requestedPage = snapshot.olderOffset
        DispatchQueue.main.async { [weak self] in self?.current?.onLoadOlder() }
    }

    // MARK: - 翻页端到端埋点（由视图层成对调用）

    func notePaginationBegan() {
        guard paginationSample == nil else { return }
        paginationSample = ChatPerformanceRecorder.shared.begin()
    }

    func notePaginationEnded() {
        guard let sample = paginationSample else { return }
        paginationSample = nil
        ChatPerformanceRecorder.shared.finish(.pagination, sample)
    }

    func applyNavigationIfReady() {
        guard let command = navigationTarget, let id = command.targetID,
              let frame = frame(for: id), !dirty.contains(id), !inMotion else { return }
        if command.focusTurn {
            manualTurnAnchor = nil
            let viewport = Double(scrollView.bounds.height)
            guard viewport > 0 else { return }
            turnReading.focus(rowID: id, rowTop: frame.top,
                              contentBottom: frames.last?.bottom ?? 0,
                              viewport: viewport)
            navigationTarget = nil
            navigationDetached = false
            policy.jumpToLatest()
            let bottom = frames.last?.bottom ?? 0
            scrollView.contentSize = CGSize(width: scrollView.bounds.width,
                height: turnReading.contentHeight(contentBottom: bottom, viewport: viewport))
            let targetOffset = turnReading.target(
                contentBottom: bottom, rowTop: frame.top, viewport: viewport) ?? frame.top
            scrollView.setContentOffset(CGPoint(x: 0, y: targetOffset), animated: false)
            publishScrollTrace(reason: "focus.applied", resolvedTarget: targetOffset, anchorID: id)
            updateWindow()
            publishDistance()
            return
        }
        var within = command.offsetInRow
        if let ordinal = command.findOrdinal {
            guard let row = mounted[id], row.rendering.isReadyForMeasurement else {
                retryFind(command); return
            }
            row.host.view.layoutIfNeeded()
            guard let (text, rect) = ChatFindGeometry.occurrence(ordinal, in: row.host.view) else {
                retryFind(command); return
            }
            ChatFindGeometry.revealHorizontally(rect, in: text, stoppingAt: row.host.view)
            let local = text.convert(rect, to: row.host.view)
            within = min(max(0, Double(local.minY) - Double(scrollView.bounds.height) * 0.25),
                         max(0, frame.height - 1))
        }
        guard
              let offset = ChatViewportLayout.navigationOffset(in: frames, id: id,
                offsetInRow: within, viewport: Double(scrollView.bounds.height),
                measurementPending: !unmeasured.isEmpty) else { return }
        navigationTarget = nil
        scrollView.setContentOffset(CGPoint(x: 0, y: offset), animated: false)
        updateWindow()
        publishDistance()
    }

    private func retryFind(_ command: ChatScrollCommand) {
        guard !findRetryScheduled else { return }
        guard findRetries < 40 else {
            navigationTarget = nil
            current?.onFindLocationUnavailable?()
            return
        }
        findRetries += 1
        findRetryScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self else { return }
            self.findRetryScheduled = false
            guard self.navigationTarget != nil else { return }
            self.applyNavigationIfReady()
        }
    }

    func cancelFindNavigation() {
        if navigationTarget?.findOrdinal != nil { navigationTarget = nil }
    }

    func captureCurrentReadingPosition() -> ChatReadingPosition? {
        guard navigationTarget == nil, let anchor = captureAnchors().first(where: {
            itemByID[$0.id] != nil
        }) else { return nil }
        return ChatReadingPosition(rowID: anchor.id,
            offsetInRow: max(0, anchor.offsetInRow),
            following: policy.following && !navigationDetached)
    }

    @objc func persistReadingPosition() {
        guard let position = captureCurrentReadingPosition() else { return }
        current?.onReadingPosition(position)
    }

    @objc func backgroundTapped() { current?.onBackgroundTap() }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        markInteractionDirty()
        var target = touch.view
        while let candidate = target, candidate !== scrollView {
            if candidate is UIControl || candidate is any UITextInput { return false }
            target = candidate.superview
        }
        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        true
    }
}
