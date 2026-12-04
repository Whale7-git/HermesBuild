import Foundation

struct ChatScrollWindowSignature: Equatable {
    let offset: Double
    let viewport: Double
    let visibleRange: Range<Int>
    let range: Range<Int>
    let contentVersion: UInt64
    let memoryConstrained: Bool
    let interactionDirty: Bool
}

enum ChatViewportLayout {
    struct Row: Equatable {
        let id: String
        let height: Double
    }

    struct Frame: Equatable {
        let id: String
        let top: Double
        let height: Double
        var bottom: Double { top + height }
    }

    struct Anchor {
        let id: String
        let offsetInRow: Double
    }

    static func maximumOffset(contentHeight: Double, viewport: Double) -> Double {
        guard contentHeight.isFinite, viewport.isFinite, viewport > 0 else { return 0 }
        return max(0, contentHeight - viewport)
    }

    static func frames(for rows: [Row]) -> [Frame] {
        var top = 0.0
        return rows.map { row in
            let height = row.height.isFinite ? max(1, row.height) : 1
            defer { top += height }
            return Frame(id: row.id, top: top, height: height)
        }
    }

    static func applyHeightDeltas(to frames: inout [Frame],
                                  sortedChanges: [(index: Int, delta: Double)]) {
        guard let first = sortedChanges.first else { return }
        precondition(first.index >= 0 && first.index < frames.count)
        var change = 0
        var precedingShift = 0.0
        for index in first.index..<frames.count {
            let old = frames[index]
            var ownDelta = 0.0
            if change < sortedChanges.count && sortedChanges[change].index == index {
                ownDelta = sortedChanges[change].delta
                change += 1
            }
            frames[index] = Frame(id: old.id, top: old.top + precedingShift,
                                  height: old.height + ownDelta)
            precedingShift += ownDelta
        }
        precondition(change == sortedChanges.count,
                     "geometry deltas must have unique, ascending committed indices")
    }

    static func anchors(in frames: [Frame], offset: Double, viewport: Double) -> [Anchor] {
        frames[intersecting(in: frames, lower: offset, upper: offset + viewport)]
            .map { Anchor(id: $0.id, offsetInRow: offset - $0.top) }
    }

    static func intersecting(in frames: [Frame], lower: Double, upper: Double) -> Range<Int> {
        guard lower.isFinite, upper.isFinite, upper > lower else { return 0..<0 }
        var low = 0
        var high = frames.count
        while low < high {
            let middle = low + (high - low) / 2
            if frames[middle].bottom <= lower { low = middle + 1 }
            else { high = middle }
        }
        let start = low
        high = frames.count
        while low < high {
            let middle = low + (high - low) / 2
            if frames[middle].top < upper { low = middle + 1 }
            else { high = middle }
        }
        return start..<low
    }

    static func navigationOffset(in frames: [Frame], id: String, offsetInRow: Double,
                                 viewport: Double, measurementPending: Bool) -> Double? {
        let frameByID = index(for: frames)
        guard viewport.isFinite, viewport > 0, offsetInRow.isFinite,
              let frame = frameByID[id] else { return nil }
        let within = min(max(0, offsetInRow), max(0, frame.height - 1))
        if measurementPending && (frames.last?.bottom ?? 0) < frame.top + within + viewport { return nil }
        return offset(after: frames, frameByID: frameByID, anchors: [.init(id: id, offsetInRow: within)],
            previous: frame.top, viewport: viewport, following: false)
    }

    static func index(for frames: [Frame]) -> [String: Frame] {
        Dictionary(frames.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    static func offset(after frames: [Frame], frameByID: [String: Frame], anchors: [Anchor],
                       previous: Double, viewport: Double, following: Bool) -> Double {
        readingOffset(anchors: anchors, previous: previous,
                      contentHeight: frames.last?.bottom ?? 0, viewport: viewport,
                      following: following, frameForID: { frameByID[$0] })
    }

    static func readingOffset(anchors: [Anchor], previous: Double,
                              contentHeight: Double, viewport: Double,
                              following: Bool, frameForID: (String) -> Frame?) -> Double {
        let maximum = maximumOffset(contentHeight: contentHeight, viewport: viewport)
        if following { return maximum }
        for anchor in anchors {
            if let frame = frameForID(anchor.id),
               frame.top.isFinite, frame.height.isFinite, anchor.offsetInRow.isFinite {
                let within = min(anchor.offsetInRow, max(0, frame.height - 1))
                return min(maximum, max(0, frame.top + within))
            }
        }
        return previous.isFinite ? min(maximum, max(0, previous)) : 0
    }

    static func offset(after frames: [Frame], anchors: [Anchor], previous: Double,
                       viewport: Double, following: Bool) -> Double {
        offset(after: frames, frameByID: index(for: frames), anchors: anchors,
               previous: previous, viewport: viewport, following: following)
    }
}
