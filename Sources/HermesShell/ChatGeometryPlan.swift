import Foundation

enum ChatGeometryPlan: Equatable {
    case unchanged
    case rebuild
    case applyDeltas

    static func plan(structureChanged: Bool, bottomPadding: Double,
                     pendingIDs: [String], maxIncrementalRows: Int,
                     isCommitted: (String) -> Bool) -> ChatGeometryPlan {
        if structureChanged || bottomPadding > 0 { return .rebuild }
        guard !pendingIDs.isEmpty else { return .unchanged }
        guard pendingIDs.count <= maxIncrementalRows,
              pendingIDs.allSatisfy(isCommitted) else { return .rebuild }
        return .applyDeltas
    }

    static func plan(structureChanged: Bool,
                     viewport: Double,
                     bottomPadding: Double,
                     pendingDeltas: [String: Double],
                     committedHeights: [String: Double],
                     contentBottom: Double,
                     maxIncrementalRows: Int) -> ChatGeometryPlan {
        if structureChanged || bottomPadding > 0 { return .rebuild }
        guard !pendingDeltas.isEmpty else { return .unchanged }
        guard pendingDeltas.count <= maxIncrementalRows else { return .rebuild }
        guard pendingDeltas.keys.allSatisfy({ committedHeights[$0] != nil }) else { return .rebuild }
        return .applyDeltas
    }
}
