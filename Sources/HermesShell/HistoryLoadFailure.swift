import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

protocol HTTPStatusProviding {
    var httpStatusHint: Int? { get }
}

enum HistoryLoadFailure: Equatable {
    case transient
    case permanent

    static func classify(_ error: Error) -> HistoryLoadFailure {
        if let code = (error as? HTTPStatusProviding)?.httpStatusHint {
            return isTransientStatus(code) ? .transient : .permanent
        }
        if let url = error as? URLError {
            return classify(urlCode: url.code)
        }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            #if canImport(FoundationNetworking)
            if let code = URLError.Code(rawValue: ns.code) {
                return classify(urlCode: code)
            }
            return .permanent
            #else
            return classify(urlCode: URLError.Code(rawValue: ns.code))
            #endif
        }
        return .permanent
    }

    private static func isTransientStatus(_ code: Int) -> Bool {
        code == 408 || code == 429 || (500...599).contains(code)
    }

    static func isRunTransportGone(_ error: Error) -> Bool {
        guard let code = (error as? HTTPStatusProviding)?.httpStatusHint else { return false }
        return code == 404 || code == 410
    }

    private static func classify(urlCode: URLError.Code) -> HistoryLoadFailure {
        switch urlCode {
        case .timedOut,
             .networkConnectionLost,
             .notConnectedToInternet,
             .cannotConnectToHost,
             .cannotFindHost,
             .dnsLookupFailed,
             .secureConnectionFailed,
             .dataNotAllowed,
             .callIsActive,
             .internationalRoamingOff,
             .resourceUnavailable,
             .cannotLoadFromNetwork:
            return .transient
        default:
            return .permanent
        }
    }
}
