import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@MainActor
protocol GatewayTransport: AnyObject {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
    func events(for request: URLRequest, onFrame: (SSEFrame) async throws -> Bool) async throws
    func uploadData(for request: URLRequest,
                    onProgress: (@Sendable (AttachmentTransferProgress) -> Void)?) async throws -> (Data, HTTPURLResponse)
}

private final class GatewayRedirectPolicy: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor
final class GatewayURLTransport: GatewayTransport {
    private let session: URLSession
    private let uploadSession: URLSession
    private let streamSession: URLSession

    init() {
        func makeSession(requestTimeout: TimeInterval, resourceTimeout: TimeInterval) -> URLSession {
            let config = URLSessionConfiguration.default
            #if !canImport(FoundationNetworking)
            config.waitsForConnectivity = true
            #endif
            config.timeoutIntervalForRequest = requestTimeout
            config.timeoutIntervalForResource = resourceTimeout
            config.httpShouldSetCookies = false
            config.httpCookieStorage = nil
            config.urlCredentialStorage = nil
            config.urlCache = nil
            return URLSession(configuration: config, delegate: GatewayRedirectPolicy(), delegateQueue: nil)
        }
        session = makeSession(requestTimeout: 30, resourceTimeout: 45)
        uploadSession = makeSession(requestTimeout: 120, resourceTimeout: 120)
        streamSession = makeSession(requestTimeout: 60, resourceTimeout: 3600)
    }

    deinit {
        session.invalidateAndCancel()
        uploadSession.invalidateAndCancel()
        streamSession.invalidateAndCancel()
    }

    private func response(for request: URLRequest, session: URLSession) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw APIError.badResponse }
        return (data, http)
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await response(for: request, session: session)
    }

    func uploadData(for request: URLRequest,
                    onProgress: (@Sendable (AttachmentTransferProgress) -> Void)?) async throws -> (Data, HTTPURLResponse) {
        guard let onProgress else { return try await response(for: request, session: uploadSession) }
        let relay = AttachmentUploadProgressRelay()
        let upload = URLSession(configuration: uploadSession.configuration,
                                delegate: relay, delegateQueue: nil)
        defer { upload.finishTasksAndInvalidate() }
        return try await AttachmentUploadTransport.send(request, session: upload,
                                                        relay: relay, onProgress: onProgress)
    }

    func events(for request: URLRequest, onFrame: (SSEFrame) async throws -> Bool) async throws {
        #if canImport(FoundationNetworking)
        throw APIError.http(501, "当前运行环境不支持流式传输")
        #else
        let (bytes, response) = try await streamSession.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse else { throw APIError.badResponse }
        guard http.statusCode == 200 else { throw APIError.http(http.statusCode, "无法连接回复流") }
        guard http.value(forHTTPHeaderField: "Content-Type")?.lowercased()
            .contains("text/event-stream") == true else { throw APIError.badResponse }
        try await Self.parseStream(bytes, onFrame: onFrame)
        #endif
    }

    #if !canImport(FoundationNetworking)
    nonisolated private static func parseStream(_ bytes: URLSession.AsyncBytes,
        onFrame: (SSEFrame) async throws -> Bool) async throws {
        var line = Data()
        var parser = SSEParser()
        var budget = SSEFrameBudget()
        for try await byte in bytes {
            try Task.checkCancellation()
            try budget.consume(byte)
            if byte == 10 {
                let raw = String(decoding: line, as: UTF8.self)
                line.removeAll(keepingCapacity: true)
                if let frame = parser.feed(line: raw), try await onFrame(frame) { return }
            } else {
                guard line.count < 8_388_608 else { throw APIError.http(413, "回复帧过大") }
                line.append(byte)
            }
        }
        if !line.isEmpty, let frame = parser.feed(line: String(decoding: line, as: UTF8.self)),
           try await onFrame(frame) { return }
        if let frame = parser.feed(line: "") { _ = try await onFrame(frame) }
    }
    #endif
}
