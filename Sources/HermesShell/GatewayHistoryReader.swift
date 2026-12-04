import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@MainActor
final class GatewayRequestBudget {
    private var remaining: Int
    let limit: Int

    init(limit: Int) { self.limit = limit; self.remaining = limit }

    func spend() throws {
        guard remaining > 0 else {
            throw APIError.http(429, "历史内容加载超时，请稍后重试")
        }
        remaining -= 1
    }
}

enum GatewayProbeLimit {
    static let perCalibration = 12
}

enum GatewayAnchorLimits {
    static let sessions = 64
    static let anchorsPerSession = 256
}

@MainActor
final class GatewayHistoryReader {
    private var anchors: [String: [Int: String]] = [:]
    private var sessionOrder: [String] = []
    private var busy: Set<String> = []
    private struct WaitingRead {
        let ticket: UUID
        let continuation: CheckedContinuation<Void, Error>
    }
    private var waiters: [String: [WaitingRead]] = [:]

    private static let requestBudget = 30

    struct Window {
        let data: Data
        let offset: Int
    }

    private func acquire(sessionID: String) async throws {
        try Task.checkCancellation()
        if !busy.contains(sessionID) {
            busy.insert(sessionID)
            return
        }
        let ticket = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                waiters[sessionID, default: []].append(
                    WaitingRead(ticket: ticket, continuation: continuation))
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelWaiting(sessionID: sessionID, ticket: ticket)
            }
        }
        if Task.isCancelled {
            release(sessionID: sessionID)
            throw CancellationError()
        }
    }

    private func cancelWaiting(sessionID: String, ticket: UUID) {
        guard var queue = waiters[sessionID],
              let index = queue.firstIndex(where: { $0.ticket == ticket }) else { return }
        let waiter = queue.remove(at: index)
        waiters[sessionID] = queue.isEmpty ? nil : queue
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func release(sessionID: String) {
        if var queue = waiters[sessionID], !queue.isEmpty {
            let next = queue.removeFirst()
            waiters[sessionID] = queue.isEmpty ? nil : queue
            next.continuation.resume()
        } else {
            busy.remove(sessionID)
        }
    }

    func read(sessionID: String, before: Int?, requests: GatewayRequests,
              load: (URLRequest) async throws -> Data) async throws -> Window {
        try await acquire(sessionID: sessionID)
        defer { release(sessionID: sessionID) }
        try Task.checkCancellation()
        return try await readSerialized(sessionID: sessionID, before: before,
                                        requests: requests, load: load)
    }

    private func readSerialized(sessionID: String, before: Int?, requests: GatewayRequests,
                                load: (URLRequest) async throws -> Data) async throws -> Window {
        let size = GatewayPaging.pageSize()
        let budget = GatewayRequestBudget(limit: Self.requestBudget)
        if let before {
            if before > 0, let anchor = anchors[sessionID]?[before] {
                let start = max(0, before - size)
                let rows = try await page(start: start, limit: before - start + 1,
                                          sessionID: sessionID, requests: requests,
                                          load: load, budget: budget)
                guard rows.list.count == before - start + 1,
                      identifier(rows.list.last) == anchor else {
                    throw GatewayDecodeError.malformed("历史已被修改，请刷新会话后再加载更早消息")
                }
                let list = Array(rows.list.dropLast())
                remember(list, start: start, sessionID: sessionID)
                return try window(root: rows.root, list: list, start: start)
            }

            if before > 0 {
                let start = max(0, before - size)
                let rows = try await page(start: start, limit: before - start,
                                          sessionID: sessionID, requests: requests,
                                          load: load, budget: budget)
                if rows.list.count == before - start {
                    remember(rows.list, start: start, sessionID: sessionID)
                    return try window(root: rows.root, list: rows.list, start: start)
                }
            }
        }

        try budget.spend()
        let metadata = try await load(requests.session(sessionID: sessionID))
        let root = try object(metadata)
        guard let session = root["session"] as? [String: Any],
              let number = session["message_count"] as? NSNumber,
              number.doubleValue.isFinite, number.doubleValue >= 0,
              number.doubleValue <= 16_777_216 else { throw APIError.badResponse }
        var total = number.intValue
        var servedTotalUsed = false
        for _ in 0..<3 {
            let start = max(0, total - size)
            let rows = try await page(start: start, limit: size + 1,
                                      sessionID: sessionID, requests: requests,
                                      load: load, budget: budget)
            if rows.list.count <= size && (start == 0 || rows.list.count == size) {
                remember(rows.list, start: start, sessionID: sessionID)
                var response = rows.root
                response["model"] = session["model"]
                response["model_provider"] = session["model_provider"]
                return try window(root: response, list: rows.list, start: start)
            }
            if !servedTotalUsed, let served = Self.servedTotal(rows.root), served != total {
                servedTotalUsed = true
                total = served
                continue
            }
            if !rows.list.isEmpty && rows.list.count < size {
                total = start + rows.list.count
            } else {
                total = try await count(hint: total, sessionID: sessionID, requests: requests,
                                        load: load, budget: budget)
            }
        }
        throw GatewayDecodeError.malformed("历史正在变化，请稍后刷新")
    }

    private static func servedTotal(_ root: [String: Any]) -> Int? {
        let candidates: [Any?] = [
            (root["pagination"] as? [String: Any])?["total"],
            root["total"]
        ]
        for raw in candidates {
            guard let raw, !(raw is NSNull) else { continue }
            let double: Double?
            if let number = raw as? NSNumber { double = number.doubleValue }
            else if let text = raw as? String { double = Double(text) }
            else { double = nil }
            guard let value = double, value.isFinite, value >= 0, value <= 16_777_216 else { continue }
            return Int(value)
        }
        return nil
    }

    private func count(hint: Int, sessionID: String, requests: GatewayRequests,
                       load: (URLRequest) async throws -> Data,
                       budget: GatewayRequestBudget) async throws -> Int {
        let anchor = max(0, hint)
        guard anchor > 0 else { return 0 }

        if try await exists(at: anchor, sessionID: sessionID, requests: requests,
                            load: load, budget: budget) {
            var low = anchor + 1
            var high = min(16_777_216, anchor * 2)
            while try await exists(at: high, sessionID: sessionID, requests: requests,
                                   load: load, budget: budget) {
                guard high < 16_777_216 else {
                    throw APIError.http(413, "会话历史超出分页范围")
                }
                low = high + 1
                high = min(16_777_216, high * 2)
            }
            return try await binarySearch(low: low, high: high, sessionID: sessionID,
                                          requests: requests, load: load, budget: budget)
        }

        if try await exists(at: anchor - 1, sessionID: sessionID, requests: requests,
                            load: load, budget: budget) {
            return anchor
        }
        return try await binarySearch(low: 0, high: anchor - 1, sessionID: sessionID,
                                      requests: requests, load: load, budget: budget)
    }

    private func binarySearch(low: Int, high: Int, sessionID: String, requests: GatewayRequests,
                              load: (URLRequest) async throws -> Data,
                              budget: GatewayRequestBudget) async throws -> Int {
        var low = low
        var high = high
        var steps = 0
        while low < high, steps < GatewayProbeLimit.perCalibration {
            steps += 1
            let middle = low + (high - low) / 2
            if try await exists(at: middle, sessionID: sessionID, requests: requests,
                                load: load, budget: budget) {
                low = middle + 1
            } else { high = middle }
        }
        return low
    }

    private func exists(at index: Int, sessionID: String, requests: GatewayRequests,
                        load: (URLRequest) async throws -> Data,
                        budget: GatewayRequestBudget) async throws -> Bool {
        try await !page(start: index, limit: 1, sessionID: sessionID, requests: requests,
                        load: load, budget: budget).list.isEmpty
    }

    private func page(start: Int, limit: Int, sessionID: String, requests: GatewayRequests,
                      load: (URLRequest) async throws -> Data,
                      budget: GatewayRequestBudget) async throws -> (root: [String: Any], list: [[String: Any]]) {
        try Task.checkCancellation()
        try budget.spend()
        let data = try await load(requests.messages(sessionID: sessionID, limit: limit, offset: start, order: "oldest"))
        let root = try object(data)
        guard let list = root["data"] as? [[String: Any]] else { throw APIError.badResponse }
        return (root, list)
    }

    private func remember(_ rows: [[String: Any]], start: Int, sessionID: String) {
        sessionOrder.removeAll { $0 == sessionID }
        sessionOrder.append(sessionID)
        while sessionOrder.count > GatewayAnchorLimits.sessions {
            anchors.removeValue(forKey: sessionOrder.removeFirst())
        }
        if let first = identifier(rows.first) { anchors[sessionID, default: [:]][start] = first }
        if let bucket = anchors[sessionID], bucket.count > GatewayAnchorLimits.anchorsPerSession,
           let discard = bucket.keys.sorted().first(where: { $0 != start }) {
            anchors[sessionID]?.removeValue(forKey: discard)
        }
    }

    func anchorSnapshotForTesting() -> (sessions: [String], anchorCounts: [String: Int]) {
        (sessionOrder, anchors.mapValues { $0.count })
    }

    func anchorOffsetsForTesting(sessionID: String) -> [Int] {
        (anchors[sessionID]?.keys).map { Array($0).sorted() } ?? []
    }

    private func identifier(_ row: [String: Any]?) -> String? {
        guard let value = row?["id"] ?? row?["message_id"] else { return nil }
        if let text = value as? String { return text }
        return (value as? NSNumber)?.stringValue
    }

    private func object(_ data: Data) throws -> [String: Any] {
        guard let value = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw APIError.badResponse
        }
        return value
    }

    private func window(root: [String: Any], list: [[String: Any]], start: Int) throws -> Window {
        var root = root
        root["data"] = list
        return Window(data: try JSONSerialization.data(withJSONObject: root), offset: start)
    }
}
