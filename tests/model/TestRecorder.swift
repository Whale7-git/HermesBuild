import Foundation

/// 收集式断言：失败记账后继续跑，最后统一报告。
///
/// 取代 `precondition` 作断言用的原因很直接：`precondition` 失败即中止进程，
/// 于是 model 套件 600 多条断言里，一次 CI 只暴露**第一条**失败。修一条、等四分钟、
/// 再暴露下一条——这个循环本身才是效率杀手，不是代码难。
///
/// 现在改完一处，一次 CI 就能拿到全部失败点，一轮修完。
///
/// 仍然保留 `precondition` 的地方：
/// - `preconditionFailure(...)`：表示「不可能到这里」，真到了应该立刻停。
/// - 被 `eventually { ... }` 轮询的**前置条件**（例如等某个状态出现）；
///   那里失败不是断言失败，而是还没到。
enum TestRecorder {
    nonisolated(unsafe) static var failures: [String] = []
    nonisolated(unsafe) static var checks = 0

    static func record(_ condition: Bool, _ label: String,
                       file: StaticString, line: UInt) {
        checks += 1
        guard !condition else { return }
        let location = "\(file):\(line)"
        failures.append(label.isEmpty ? location : "\(location) — \(label)")
    }

    /// 统一收尾：全部通过才返回 0。
    static func finish() -> Never {
        if failures.isEmpty {
            print("MODEL_ALL_PASS (\(checks) checks)")
            exit(0)
        }
        print("MODEL_FAILED \(failures.count) of \(checks) checks")
        for failure in failures {
            print("  FAIL \(failure)")
        }
        exit(1)
    }

    /// 供「前置条件」使用：这些失败要立刻停，否则后续会连锁崩溃。
    static func require(_ condition: Bool, _ label: String) {
        guard condition else {
            print("MODEL_ABORT \(label)")
            exit(2)
        }
    }
}

/// 全局替身，签名与 `precondition` 一致，所以调用点只需改名。
func verify(_ condition: @autoclosure () -> Bool, _ label: String = "",
            file: StaticString = #fileID, line: UInt = #line) {
    TestRecorder.record(condition(), label, file: file, line: line)
}
