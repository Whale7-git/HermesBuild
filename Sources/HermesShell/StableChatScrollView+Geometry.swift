import SwiftUI
import UIKit

extension ChatScrollController {
    func captureAnchors() -> [ChatViewportLayout.Anchor] {
        ChatViewportLayout.anchors(in: frames, offset: Double(scrollView.contentOffset.y),
                                   viewport: Double(scrollView.bounds.height))
    }

    func commitLayout(anchors: [ChatViewportLayout.Anchor], previous: CGFloat) {
        let beforeCommitOffset = Double(scrollView.contentOffset.y)
        let geometrySample = ChatPerformanceRecorder.shared.begin()
        let commitSample = commitPassSample ?? geometrySample
        commitPassSample = nil
        let publish = publishSample
        publishSample = nil
        refreshGeometry()
        for id in attached { position(id) }
        let viewport = Double(scrollView.bounds.height)
        let baseBottom = frames.last?.bottom ?? 0
        if let id = turnReading.rowID, itemByID[id] == nil {
            turnReading.reset()
        }
        let focusedTop = turnReading.rowID.flatMap { frame(for: $0)?.top }
        let turnTarget = turnReading.target(
            contentBottom: baseBottom, rowTop: focusedTop, viewport: viewport,
            allowGrowth: !resizingViewport)
        scrollView.contentSize = CGSize(width: scrollView.bounds.width,
            height: turnReading.contentHeight(contentBottom: baseBottom, viewport: viewport))
        let selecting = hasSelectionInVisibleBand()
        let offset: Double
        if let turnTarget, !inMotion && !selecting {
            offset = turnTarget
        } else if !inMotion && !selecting && !policy.following
                    && turnReading.phase == .manualReading,
                  let anchor = manualTurnAnchor,
                  let frame = frame(for: anchor.id),
                  let retained = ChatManualTurnAnchor.target(
                      rowTop: frame.top, screenTop: anchor.screenTop,
                      contentHeight: Double(scrollView.contentSize.height), viewport: viewport) {
            offset = retained
        } else {
            offset = resolvedOffset(anchors: anchors, previous: Double(previous),
                following: policy.following && navigationTarget == nil && !inMotion && !selecting)
        }
        let offsetAfterResize = Double(scrollView.contentOffset.y)
        publishScrollTrace(reason: "commit.beforeOffsetAssignment", resolvedTarget: offset,
                           anchorID: anchors.first?.id, beforeOffset: beforeCommitOffset,
                           offsetAfterResize: offsetAfterResize)
        if ChatOffsetCommitPolicy.shouldAssign(
            current: offsetAfterResize, target: offset, interacting: inMotion) {
            ChatPerformanceRecorder.shared.recordScrollAdjustment(
                reason: "commit", from: offsetAfterResize, to: offset,
                viewport: Double(scrollView.bounds.height),
                following: policy.following && navigationTarget == nil, moving: inMotion)
            scrollView.contentOffset = CGPoint(x: 0, y: offset)
        }
        publishScrollTrace(reason: "commit.afterOffsetAssignment", resolvedTarget: offset,
                           anchorID: anchors.first?.id, beforeOffset: beforeCommitOffset,
                           offsetAfterResize: offsetAfterResize)
        if !hasReportedFirstPaint, !frames.isEmpty {
            hasReportedFirstPaint = true
            ChatPerformanceRecorder.shared.finish(.firstPaint, firstPaintSample)
            firstPaintSample = nil
        }
        lastWindowSignature = nil
        ChatPerformanceRecorder.shared.finish(.geometryLayout, geometrySample)
        updateWindow()
        applyNavigationIfReady()
        ChatPerformanceRecorder.shared.finish(.commitLayout, commitSample)
        if let publish, CACurrentMediaTime() - publish.time <= 1 {
            ChatPerformanceRecorder.shared.finish(.publishToCommit, publish)
        }
        ChatPerformanceRecorder.shared.sampleMemory()
    }

    private func refreshGeometry() {
        let viewport = Double(scrollView.bounds.height)
        let plan = ChatGeometryPlan.plan(
            structureChanged: committedGeometryVersion != geometryStructureVersion,
            bottomPadding: bottomPadding,
            pendingIDs: Array(pendingGeometryDeltas.keys),
            maxIncrementalRows: Self.maxIncrementalRows,
            isCommitted: { id in
                guard let index = frameIndexByID[id], index < frames.count else { return false }
                return frames[index].id == id
            })
        switch plan {
        case .unchanged: return
        case .rebuild: rebuildGeometry()
        case .applyDeltas: applyGeometryDeltas()
        }
    }

    private static let maxIncrementalRows = 8

    private func rebuildGeometry() {
        let admitted = ChatPreparationQueue.admitted(order: order, measured: Set(heights.keys),
                                                     committed: committed)
        committed = Set(admitted)
        var rows: [ChatViewportLayout.Row] = []
        rows.reserveCapacity(admitted.count)
        for id in admitted {
            guard let height = heights[id] else { continue }
            rows.append(.init(id: id, height: Double(height)))
        }
        let raw = ChatViewportLayout.frames(for: rows)
        let viewport = Double(scrollView.bounds.height)
        geometryViewportHeight = viewport
        bottomPadding = 0
        frames = raw
        frameIndexByID = Dictionary(frames.enumerated().map { ($0.element.id, $0.offset) },
                                    uniquingKeysWith: { first, _ in first })
        committedGeometryVersion = geometryStructureVersion
        pendingGeometryDeltas.removeAll(keepingCapacity: true)
    }

    private func applyGeometryDeltas() {
        let changed = pendingGeometryDeltas.compactMap { id, height -> (Int, Double)? in
            guard let index = frameIndexByID[id], index < frames.count,
                  frames[index].id == id else { return nil }
            let delta = Double(height) - frames[index].height
            guard abs(delta) > 0.01 else { return nil }
            return (index, delta)
        }.sorted { $0.0 < $1.0 }
        pendingGeometryDeltas.removeAll(keepingCapacity: true)
        guard !changed.isEmpty else { return }
        ChatViewportLayout.applyHeightDeltas(
            to: &frames, sortedChanges: changed.map { (index: $0.0, delta: $0.1) })
    }

    private func resolvedOffset(anchors: [ChatViewportLayout.Anchor], previous: Double,
                                following: Bool) -> Double {
        return ChatViewportLayout.readingOffset(anchors: anchors, previous: previous,
            contentHeight: Double(scrollView.contentSize.height),
            viewport: Double(scrollView.bounds.height), following: following,
            frameForID: { self.frame(for: $0) })
    }

    func position(_ id: String) {
        guard let frame = frame(for: id), let row = mounted[id] else { return }
        let rect = CGRect(x: 0, y: frame.top, width: Double(scrollView.bounds.width), height: frame.height)
        if row.host.view.frame != rect { row.host.view.frame = rect }
    }

    func frame(for id: String) -> ChatViewportLayout.Frame? {
        guard let index = frameIndexByID[id], index < frames.count, frames[index].id == id else { return nil }
        return frames[index]
    }
}
