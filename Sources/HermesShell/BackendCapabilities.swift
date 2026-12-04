import Foundation

struct BackendCapabilities: Equatable {
    var canArchive: Bool
    var canForkAtMessage: Bool
    var canForkWholeSession: Bool
    var searchesFullBody: Bool
    static let gateway = BackendCapabilities(
        canArchive: false,
        canForkAtMessage: false,
        canForkWholeSession: true,
        searchesFullBody: false)

    func unavailableHint(for key: Key) -> String? {
        switch key {
        case .archive:
            return canArchive ? nil
                : "当前实例不支持归档：网关后端没有归档列表，归档后无法在 App 内查看或恢复。"
        case .forkAtMessage:
            return canForkAtMessage ? nil
                : "当前实例只支持复制完整会话，不能从指定消息处分支。"
        case .forkWholeSession:
            return canForkWholeSession ? nil : "当前实例不支持复制会话。"
        case .searchFullBody:
            return searchesFullBody ? nil : "当前实例只搜索标题与预览，不搜索正文。"
        }
    }

    enum Key {
        case archive, forkAtMessage, forkWholeSession, searchFullBody
    }
}
