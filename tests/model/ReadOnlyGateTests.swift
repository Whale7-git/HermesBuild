import Foundation

extension ModelTests {
    /// `readOnly` 的「未确认 ≠ 只读」契约。
    ///
    /// 这是长回合结束后发不出消息的**另一半**原因，和 `uncertain` 无关：
    /// `readOnly` 的初始值是 `true`（防御性默认），而三个发送谓词都拿它当闸门。
    /// 只要历史没成功加载过——缓存可见、联网刷新失败——它就永远是 true。
    @MainActor static func readOnlyGateTests() async throws {
        var checks = 0
        func expect(_ condition: @autoclosure () -> Bool, _ label: String) {
            checks += 1
            precondition(condition(), label)
        }

        let service = PendingRecoveryService()
        let model = NativeChatModel(sessionID: "test", api: service)

        // 构造完成、尚未联网：readOnly 是默认值 true，但没被服务端确认过
        expect(model.readOnly, "the defensive default is still true")
        expect(!model.serverWritableConfirmed, "nothing is confirmed before the first snapshot")
        expect(!model.facts.readOnly,
               "an unconfirmed readOnly must not gate sending")

        // 让历史读取失败：这正是「缓存能看、刷新失败」的真实形态
        service.failHistory = true
        await model.load()
        expect(!model.serverWritableConfirmed,
               "a failed load confirms nothing")
        expect(!model.facts.readOnly,
               "a failed history load must not turn the default into a lock")

        // 服务端明确说只读时，它必须继续挡住
        service.failHistory = false
        service.readOnly = true
        await model.load()
        expect(model.serverWritableConfirmed,
               "an authoritative snapshot confirms writability")
        expect(model.facts.readOnly,
               "a server-declared read-only session still blocks")

        // 服务端明确说可写
        service.readOnly = false
        await model.load()
        expect(!model.facts.readOnly, "a writable snapshot unblocks")

        model.disconnect()
        print("PASS readonlygate (\(checks) checks)")
    }
}
