import Foundation

enum APIError: LocalizedError, HTTPStatusProviding {
    case badResponse
    case http(Int, String)

    /// 让 `HistoryLoadFailure` 不必认识本类型就能判断「这是不是暂时性故障」。
    var httpStatusHint: Int? {
        if case let .http(code, _) = self { return code }
        return nil
    }

    var errorDescription: String? {
        switch self {
        case .badResponse:
            return "服务器响应异常"
        case let .http(code, _):
            // Keep protocol details in the typed error, never render an
            // arbitrary server body (which may contain sensitive data).
            switch code {
            case 401: return "登录已失效，请重新登录"
            case 403: return "当前账号没有此操作的权限"
            case 404: return "找不到请求的内容"
            case 408: return "请求超时，请稍后重试"
            case 409: return "服务端状态已变化，请重新同步"
            case 413: return "发送的内容过大，请缩减后重试"
            case 429: return "请求过于频繁，请稍后重试"
            case 500...599: return "服务暂时不可用，请稍后重试"
            default: return "服务未能处理这次请求，请稍后重试"
            }
        }
    }
}

extension APIError: HermesErrorPresentationProviding {
    var userFacingMessage: String {
        errorDescription ?? HermesErrorPresentation.serverFailure
    }

    var diagnosticCategory: String {
        switch self {
        case .badResponse: return "gateway:invalid-response"
        case .http(let status, _): return "gateway:http-\(status)"
        }
    }
}
