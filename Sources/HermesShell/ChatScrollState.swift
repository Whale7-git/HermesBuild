import Foundation

struct ChatScrollState: Equatable {
    private(set) var following = true
    private(set) var hasUnreadContent = false

    static let resumeThreshold: Double = 40
    static let detachThreshold: Double = 80

    static func geometryReportedDistance(_ distance: Double,
                                         following: Bool,
                                         navigationDetached: Bool) -> Double {
        guard distance.isFinite else { return detachThreshold + 1 }
        return !following || navigationDetached
            ? max(detachThreshold + 1, distance)
            : min(resumeThreshold - 1, max(0, distance))
    }

    static func isUserScroll(tracking: Bool, dragging: Bool, decelerating: Bool,
                             horizontalBackPan: Bool, animatedJump: Bool,
                             resizingViewport: Bool) -> Bool {
        !horizontalBackPan && !animatedJump && !resizingViewport
            && (tracking || dragging || decelerating)
    }

    @discardableResult
    mutating func update(distanceFromBottom distance: Double) -> Bool {
        guard distance.isFinite else { return false }
        let before = self
        if distance < Self.resumeThreshold {
            following = true
            hasUnreadContent = false
        } else if distance > Self.detachThreshold {
            following = false
        }
        return self != before
    }

    @discardableResult
    mutating func receivedAssistantUpdate() -> Bool {
        guard !following, !hasUnreadContent else { return false }
        hasUnreadContent = true
        return true
    }

    @discardableResult
    mutating func beginManualReading() -> Bool {
        let previous = self
        following = false
        return self != previous
    }

    @discardableResult
    mutating func updateDuringManualDrag(distanceFromBottom distance: Double,
                                         movingTowardLatest: Bool) -> Bool {
        guard distance.isFinite else { return false }
        let previous = self
        if movingTowardLatest && distance < Self.resumeThreshold {
            following = true
            hasUnreadContent = false
        } else if distance > Self.detachThreshold {
            following = false
        }
        return self != previous
    }

    mutating func jumpToLatest() {
        following = true
        hasUnreadContent = false
    }
}

struct ChatPaginationOwnership {
    private var activeTicket: UUID?

    mutating func begin() -> UUID {
        let ticket = UUID()
        activeTicket = ticket
        return ticket
    }

    func owns(_ ticket: UUID) -> Bool { activeTicket == ticket }

    mutating func retire() { activeTicket = nil }
}

enum ChatPaginationGate {

    static let unmeasuredGraceSeconds: Double = 3

    static func allowsAutoLoad(unmeasured: [String: Date], now: Date,
                               canLoadOlder: Bool, loadingOlder: Bool,
                               olderOffset: Int, requestedPage: Int?) -> Bool {
        guard canLoadOlder, !loadingOlder, olderOffset > 0 else { return false }
        guard requestedPage != olderOffset else { return false }
        guard unmeasured.isEmpty || unmeasured.values.allSatisfy({
            now.timeIntervalSince($0) >= unmeasuredGraceSeconds
        }) else { return false }
        return true
    }
}

enum ChatOffsetCommitPolicy {
    static let tolerance: Double = 0.5

    static func shouldAssign(current: Double, target: Double, interacting: Bool) -> Bool {
        guard current.isFinite, target.isFinite, !interacting else { return false }
        return abs(target - current) > tolerance
    }
}

enum ChatBackAxisPolicy {
    static func claimsReturn(horizontal: Double, vertical: Double) -> Bool {
        guard horizontal.isFinite, vertical.isFinite else { return false }
        return horizontal > 0 && horizontal > abs(vertical) * 1.65
    }
}

enum ChatDrawerInteraction {
    static func reveal(width: Double, open: Bool, translation: Double) -> Double {
        guard width.isFinite, width > 0, translation.isFinite else { return 0 }
        let start = open ? width : 0
        return min(width, max(0, start + (open ? min(0, translation) : max(0, translation))))
    }

    static func shouldTrack(startX: Double, translationX: Double,
                            translationY: Double, open: Bool, width: Double,
                            allowFullCard: Bool = false) -> Bool {
        guard startX.isFinite, translationX.isFinite, translationY.isFinite,
              width.isFinite, width > 0, startX >= 0 else { return false }
        let validOrigin = open ? startX >= width - 12 :
            (allowFullCard || startX < 24)
        let validDirection = open
            ? translationX < 0 && -translationX > abs(translationY) * 1.65
            : ChatBackAxisPolicy.claimsReturn(
                horizontal: translationX, vertical: translationY)
        return validOrigin && validDirection
    }

    static func finishOpen(width: Double, wasOpen: Bool, predictedTranslation: Double,
                           actualTranslation: Double? = nil) -> Bool {
        guard width.isFinite, width > 0, predictedTranslation.isFinite else { return wasOpen }
        if let actualTranslation {
            guard actualTranslation.isFinite else { return wasOpen }
            let minimumTravel = max(72, width * 0.22)
            if abs(actualTranslation) < minimumTravel { return wasOpen }
        }
        let destination = reveal(width: width, open: wasOpen, translation: predictedTranslation)
        return wasOpen ? destination >= width * 0.56 : destination > width * 0.44
    }
}

struct ChatDrawerGestureState {
    private(set) var claimed = false
    private(set) var translation: Double = 0

    mutating func update(startX: Double, horizontal: Double, vertical: Double,
                         open: Bool, width: Double, allowFullCard: Bool = false) {
        guard horizontal.isFinite, vertical.isFinite else { return }
        if !claimed {
            guard ChatDrawerInteraction.shouldTrack(
                startX: startX, translationX: horizontal, translationY: vertical,
                open: open, width: width, allowFullCard: allowFullCard) else { return }
            claimed = true
        }
        translation = horizontal
    }
}

enum RootNavigationModalPolicy {
    static func allowsGesture(taskCenterPresented: Bool,
                              settingsPresented: Bool,
                              needsLogin: Bool) -> Bool {
        !taskCenterPresented && !settingsPresented && !needsLogin
    }
}

enum RootTaskSheetNavigation {
    static func canOpen(pendingScope: String,
                        currentScope: String,
                        sessionAvailable: Bool) -> Bool {
        !pendingScope.isEmpty && pendingScope == currentScope && sessionAvailable
    }
}

struct RootDrawerGestureOwnership: Equatable {
    private(set) var claimed = false

    mutating func changed(open: Bool, startX: Double, horizontal: Double,
                          vertical: Double, width: Double, textSelecting: Bool = false) {
        if textSelecting { claimed = false; return }
        guard !claimed else { return }
        claimed = ChatDrawerInteraction.shouldTrack(
            startX: startX, translationX: horizontal, translationY: vertical,
            open: open, width: width, allowFullCard: true)
    }

    mutating func ended(open: Bool, width: Double,
                        predictedTranslation: Double, actualTranslation: Double? = nil,
                        textSelecting: Bool = false) -> Bool? {
        defer { claimed = false }
        guard claimed, !textSelecting else { return nil }
        return ChatDrawerInteraction.finishOpen(
            width: width, wasOpen: open, predictedTranslation: predictedTranslation,
            actualTranslation: actualTranslation)
    }

    mutating func cancelled() { claimed = false }
}

struct RootPageGestureState {
    private(set) var claimed = false
    private(set) var translation: Double = 0

    mutating func update(startX: Double, horizontal: Double, vertical: Double) {
        guard horizontal.isFinite, vertical.isFinite else { return }
        if !claimed {
            guard ChatPageBackInteraction.shouldTrack(
                startX: startX, horizontal: horizontal, vertical: vertical,
                allowFullCard: true) else { return }
            claimed = true
        }
        translation = max(0, horizontal)
    }
}

struct RootPageGestureOwnership: Equatable {
    private(set) var claimed = false

    mutating func changed(startX: Double, horizontal: Double, vertical: Double) {
        guard !claimed else { return }
        claimed = ChatPageBackInteraction.shouldTrack(
            startX: startX, horizontal: horizontal, vertical: vertical,
            allowFullCard: true)
    }

    mutating func ended(width: Double, predictedTranslation: Double) -> Bool {
        defer { claimed = false }
        return claimed && ChatPageBackInteraction.shouldDismiss(
            width: width, predictedTranslation: predictedTranslation)
    }

    mutating func cancelled() { claimed = false }
}

enum ChatCardPresentation {
    struct Style {
        let cornerRadius: Double
        let shadowRadius: Double
        let shadowOpacity: Double
        let drawerParallax: Double
        let cardDim: Double
    }

    static func style(progress: Double, reduceMotion: Bool = false) -> Style {
        let p = progress.isFinite ? min(1, max(0, progress)) : 0
        return Style(cornerRadius: 44 * p,
                     shadowRadius: 20 * p,
                     shadowOpacity: 0.17 * p,
                     drawerParallax: reduceMotion ? 0 : -14 * (1 - p),
                     cardDim: 0.08 * p)
    }
}

enum ChatPageBackInteraction {
    static func shouldTrack(startX: Double, horizontal: Double, vertical: Double,
                            allowFullCard: Bool = false) -> Bool {
        guard startX.isFinite, horizontal.isFinite, vertical.isFinite else { return false }
        return startX >= 0 && (allowFullCard || startX < 32)
            && ChatBackAxisPolicy.claimsReturn(horizontal: horizontal, vertical: vertical)
    }
    static func offset(width: Double, translation: Double) -> Double {
        guard width.isFinite, width > 0, translation.isFinite else { return 0 }
        return min(width, max(0, translation))
    }

    static func shouldDismiss(width: Double, predictedTranslation: Double) -> Bool {
        guard width.isFinite, width > 0, predictedTranslation.isFinite else { return false }
        return predictedTranslation > width * 0.4
    }
}

enum UnifiedBrowserPresentation {
    static func canOpenSidebar(browserOpen: Bool, browserSessionOpen: Bool) -> Bool {
        !browserOpen || browserSessionOpen
    }

    static func shouldRetireBrowserForNewDraft(browserOpen: Bool,
                                               browserSessionOpen: Bool,
                                               currentSessionID: String?) -> Bool {
        browserOpen && browserSessionOpen && currentSessionID == nil
    }

    static func conversationVisible(active: Bool, sidebarOpen: Bool,
                                    browserOpen: Bool, browserSessionOpen: Bool,
                                    modalOpen: Bool, hasSession: Bool) -> Bool {
        active && !sidebarOpen && (!browserOpen || browserSessionOpen)
            && !modalOpen && hasSession
    }
}

enum UnifiedBrowserPage: Equatable { case single, all }
enum UnifiedBrowserSource: Equatable { case chat, drawer }

enum UnifiedBrowserBackNavigation {
    enum Destination: Equatable { case chat, drawer, singleInstance }

    static func destination(route: [UnifiedBrowserPage],
                            source: UnifiedBrowserSource) -> Destination {
        if route.count > 1 { return .singleInstance }
        return source == .drawer ? .drawer : .chat
    }
}

enum ChatTurnViewport {
    static func contentHeight(baseBottom: Double, anchorTop: Double?, viewport: Double) -> Double {
        guard viewport.isFinite, viewport > 0 else { return max(0, baseBottom) }
        guard let anchorTop, anchorTop.isFinite, anchorTop >= 0 else {
            return max(viewport, baseBottom)
        }
        return max(viewport, baseBottom, anchorTop + viewport)
    }

    static func offset(baseBottom: Double, anchorTop: Double, viewport: Double) -> Double {
        guard baseBottom.isFinite, anchorTop.isFinite, viewport.isFinite,
              viewport > 0, anchorTop >= 0 else { return 0 }
        return max(anchorTop, baseBottom - viewport)
    }
}

enum ChatDrawerRailLayout {
    static func readableChipWidth(for label: String) -> Double {
        let units = label.unicodeScalars.reduce(0) { partial, scalar in
            partial + (scalar.value >= 0x2E80 ? 2 : 1)
        }
        return min(180, max(76, 34 + Double(units) * 7))
    }

    static func chipWidth(availableWidth: Double, instanceCount: Int,
                          minimum: Double = 76, preferred: Double = 108,
                          gap: Double = 7, horizontalInsets: Double = 40) -> Double {
        guard availableWidth.isFinite, availableWidth > 0,
              instanceCount > 0 else { return preferred }
        let usable = max(0, availableWidth - horizontalInsets
                         - gap * Double(max(0, instanceCount - 1)))
        return min(preferred, max(minimum, usable / Double(instanceCount)))
    }

    static func totalWidth(instanceCount: Int, chipWidth: Double = 90,
                           gap: Double = 7, horizontalInsets: Double = 40) -> Double {
        let count = max(0, instanceCount)
        return horizontalInsets + chipWidth * Double(count)
            + gap * Double(max(0, count - 1))
    }
}

enum ChatManualTurnAnchor {
    static func target(rowTop: Double, screenTop: Double,
                       contentHeight: Double, viewport: Double) -> Double? {
        guard rowTop.isFinite, rowTop >= 0, screenTop.isFinite,
              contentHeight.isFinite, contentHeight >= 0,
              viewport.isFinite, viewport > 0 else { return nil }
        return min(max(0, contentHeight - viewport), max(0, rowTop - screenTop))
    }
}

struct ChatTurnReadingState {
    enum Phase: Equatable {
        case idle
        case focusingTurn
        case streamingFollowing
        case settled
        case manualReading
    }

    private(set) var phase: Phase = .idle
    private(set) var rowID: String?
    private(set) var focusViewport: Double = 0
    private(set) var lastContentBottom: Double = 0
    private(set) var targetOffset: Double = 0
    private(set) var anchorTop: Double = 0

    mutating func focus(rowID: String, rowTop: Double,
                        contentBottom: Double, viewport: Double) {
        guard !rowID.isEmpty, rowTop.isFinite, rowTop >= 0,
              contentBottom.isFinite, viewport.isFinite, viewport > 0 else {
            reset()
            return
        }
        phase = .focusingTurn
        self.rowID = rowID
        anchorTop = rowTop
        focusViewport = viewport
        lastContentBottom = contentBottom
        targetOffset = rowTop
    }

    mutating func target(contentBottom: Double, rowTop: Double?,
                         viewport: Double, allowGrowth: Bool = true) -> Double? {
        guard rowID != nil else { return nil }
        if phase == .manualReading { return nil }
        guard contentBottom.isFinite, contentBottom >= 0,
              viewport.isFinite, viewport > 0 else {
            reset()
            return nil
        }
        guard let rowTop else { return nil }
        guard rowTop.isFinite, rowTop >= 0 else {
            reset()
            return nil
        }
        let displacement = rowTop - anchorTop
        if abs(displacement) > 0.5 {
            targetOffset = max(0, targetOffset + displacement)
            anchorTop = rowTop
            lastContentBottom += displacement
        }
        if !allowGrowth {
            lastContentBottom = contentBottom
            return targetOffset
        }
        if phase == .focusingTurn || phase == .streamingFollowing {
            if contentBottom > lastContentBottom + 0.5 {
                targetOffset = max(targetOffset, contentBottom - focusViewport)
                if targetOffset > anchorTop + 0.5 {
                    phase = .streamingFollowing
                }
            }
            lastContentBottom = max(lastContentBottom, contentBottom)
        }
        return targetOffset
    }

    func contentHeight(contentBottom: Double, viewport: Double) -> Double {
        guard contentBottom.isFinite, viewport.isFinite, viewport > 0 else { return 0 }
        guard rowID != nil else { return max(viewport, contentBottom) }
        return max(viewport, contentBottom, targetOffset + viewport)
    }

    mutating func replyCompleted() {
        if phase == .focusingTurn || phase == .streamingFollowing {
            phase = .settled
        }
    }

    mutating func userBeganReading() {
        phase = .manualReading
    }

    mutating func reset() {
        rowID = nil
        phase = .idle
        focusViewport = 0
        lastContentBottom = 0
        targetOffset = 0
        anchorTop = 0
    }
}

enum ChatDraftWidthPolicy {
    static func canonical(_ width: Double, scale: Double) -> Double {
        guard width.isFinite, width > 0, scale.isFinite, scale > 0 else { return 0 }
        return (width * scale).rounded(.toNearestOrAwayFromZero) / scale
    }
}

enum ChatDraftHeightPolicy {
    static func lines(naturalHeight: Double, lineHeight: Double,
                      accessibility: Bool) -> Int {
        guard naturalHeight.isFinite, lineHeight.isFinite,
              naturalHeight > 0, lineHeight > 0 else { return 1 }
        let maximum = accessibility ? 3 : 6
        let count = Int(min(Double(maximum),
            max(1, ((naturalHeight / lineHeight) - 1e-6).rounded(.up))))
        return min(maximum, max(1, count))
    }

    static func height(lines: Int, lineHeight: Double) -> Double {
        guard lineHeight.isFinite, lineHeight > 0 else { return 22 }
        return Double(max(1, lines)) * lineHeight
    }
}

enum ChatViewportSizePolicy {
    static func changed(previousWidth: Double, previousHeight: Double,
                        width: Double, height: Double, scale: Double) -> Bool {
        guard previousWidth > 0, previousHeight > 0 else { return true }
        guard [previousWidth, previousHeight, width, height, scale].allSatisfy(\.isFinite),
              scale > 0 else { return true }
        func pixels(_ value: Double) -> Int { Int((value * scale).rounded()) }
        return pixels(previousWidth) != pixels(width) ||
               pixels(previousHeight) != pixels(height)
    }
}
