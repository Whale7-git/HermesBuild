import Foundation

enum APIError: LocalizedError, HTTPStatusProviding {
    case badResponse
    case http(Int, String)
    case serverHTTP(status: Int, code: String?, message: String)

    var httpStatusHint: Int? {
        switch self {
        case .badResponse: nil
        case .http(let status, _), .serverHTTP(let status, _, _): status
        }
    }

    var serverCode: String? {
        guard case .serverHTTP(_, let code, _) = self else { return nil }
        return code
    }

    var errorDescription: String? {
        switch self {
        case .badResponse: return "服务器响应异常"
        case .http(let code, let message), .serverHTTP(let code, _, let message):
            if serverCode == "permission_denied" {
                return "当前会话属于其他端，不能直接写入；请从当前会话创建分支后继续。"
            }
            switch code {
            case 401: return "登录已失效，请重新登录"
            case 403: return "当前账号没有此操作的权限"
            case 404: return "找不到请求的内容"
            case 408: return "请求超时，请稍后重试"
            case 409: return "服务端状态已变化，请重新同步"
            case 413: return "发送的内容过大，请缩减后重试"
            case 429: return "请求过于频繁，请稍后重试"
            case 500...599: return "服务暂时不可用，请稍后重试"
            default:
                let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? "服务未能处理这次请求，请稍后重试" : trimmed
            }
        }
    }
}

extension APIError: HermesErrorPresentationProviding {
    var userFacingMessage: String { errorDescription ?? HermesErrorPresentation.serverFailure }

    var diagnosticCategory: String {
        switch self {
        case .badResponse: return "gateway:invalid-response"
        case .http(let status, _): return "gateway:http-\(status)"
        case .serverHTTP(let status, let code, _):
            return "gateway:http-\(status)\(code.map { ":\($0)" } ?? "")"
        }
    }
}
