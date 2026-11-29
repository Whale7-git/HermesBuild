import Foundation

/// Session operations exposed by the Gateway HTTP client.
struct BackendCapabilities: Equatable {
    /// 能否把会话移入归档。网关没有归档列表接口，归档即不可找回。
    var canArchive: Bool
    /// 能否从指定消息处分支。网关只支持整会话复制。
    var canForkAtMessage: Bool
    /// 能否复制完整会话。与上一条**独立**：网关
    /// `canForkWholeSession == true` 但 `canForkAtMessage == false`。
    var canForkWholeSession: Bool
    /// 搜索是否覆盖正文，还是只匹配标题与预览。
    var searchesFullBody: Bool
    /// HTTP offers whole-session copy. Archive listing, partial fork and
    /// full-body search are unavailable through the current client contract.
    static let gateway = BackendCapabilities(
        canArchive: false,
        canForkAtMessage: false,
        canForkWholeSession: true,
        searchesFullBody: false)

    /// 某能力不可用时的说明。返回 nil 表示该能力可用，界面不需要解释。
    ///
    /// 这些句子存在的理由是「静默消失让用户无法区分『不支持』与『坏了』」：
    /// 能力缺失时菜单项仍然显示但禁用，并把原因挂在无障碍提示上。
    /// 文案与 `GatewayBackend` 里那几句 501 提示保持一致口径，但**不共用**——
    /// 那些是请求失败后的解释，这些是操作前的预告，出现时机不同。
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

    /// 能力名。用枚举而不是字符串，避免调用点各写一份拼写。
    enum Key {
        case archive, forkAtMessage, forkWholeSession, searchFullBody
    }
}
