import Foundation

struct ChatPerformanceCapture {
    private(set) var generation: UInt64 = 0
    private(set) var isRecording = false
    private(set) var requestedFrameRate: Double?

    mutating func start(requestedFrameRate: Double) {
        generation &+= 1
        isRecording = true
        self.requestedFrameRate = requestedFrameRate.isFinite && requestedFrameRate > 0 ? requestedFrameRate : nil
    }
    mutating func stop() { isRecording = false }
    func accepts(_ generation: UInt64?) -> Bool { isRecording && generation == self.generation }
}

struct ChatPerformanceStatistics {
    enum Metric: String, CaseIterable, Sendable {
        case queue = "解析排队", parse = "解析调用（含内部等待）", publish = "主线程发布"
        case hostCreate = "行Host创建", rowMeasure = "行尺寸测量", geometryLayout = "消息几何布局"
        case highlight = "代码分词", window = "视口窗口更新", frame = "显示回调间隔"
        case firstPaint = "首屏提交（页出现→首次非空帧）", reconcile = "差异协调"
        case commitLayout = "提交布局（含逐行 layoutIfNeeded）", pagination = "翻页端到端"
        case publishToCommit = "发布→提交"
        case timelineProjection = "时间线投影"
        case historyWarmup = "本地历史预热"
        static var measure: Metric { .rowMeasure }
    }
    struct Samples {
        private(set) var count = 0
        private(set) var total = 0.0
        private(set) var maximum = 0.0
        private(set) var recent: [Double] = []
        private var cursor = 0
        mutating func add(_ value: Double) {
            guard value.isFinite, value >= 0 else { return }
            count += 1; total += value; maximum = max(maximum, value)
            if recent.count < 128 { recent.append(value) }
            else { recent[cursor] = value; cursor = (cursor + 1) % 128 }
        }
        func percentile(_ fraction: Double) -> Double {
            guard !recent.isEmpty else { return 0 }
            let sorted = recent.sorted()
            let safe = fraction.isFinite ? min(1, max(0, fraction)) : 0
            return sorted[Int((Double(sorted.count - 1) * safe).rounded(.up))]
        }
    }
    private(set) var samples: [Metric: Samples] = [:]
    private(set) var peakMounted = 0
    private(set) var peakAttached = 0
    private(set) var frameIntervals = 0
    private(set) var extendedIntervals = 0
    private var lastFrame: Double?
    private var lastExpected = 0.0

    mutating func record(_ metric: Metric, milliseconds: Double) {
        samples[metric, default: Samples()].add(milliseconds)
    }
    mutating func hosts(mounted: Int, attached: Int) {
        peakMounted = max(peakMounted, mounted); peakAttached = max(peakAttached, attached)
    }
    mutating func frame(timestamp: Double, expectedInterval: Double) {
        guard timestamp.isFinite, expectedInterval.isFinite, expectedInterval > 0 else {
            pauseFrames(); return
        }
        defer { lastFrame = timestamp; lastExpected = expectedInterval }
        guard let previous = lastFrame else { return }
        let elapsed = timestamp - previous
        guard elapsed > 0, elapsed < 0.5 else { return }
        record(.frame, milliseconds: elapsed * 1_000)
        frameIntervals += 1
        if elapsed > max(lastExpected, expectedInterval) * 1.5 { extendedIntervals += 1 }
    }
    mutating func pauseFrames() { lastFrame = nil; lastExpected = 0 }

    func displaySummary(deviceMaximumRate: Int, requestedFrameRate: Double?, lowPowerMode: Bool) -> String {
        let requested = requestedFrameRate.flatMap { value -> String? in
            value.isFinite && value > 0 ? String(format: "%.0fHz", value) : nil
        } ?? "尚未采样"
        let medianInterval = samples[.frame]?.percentile(0.5) ?? 0
        let callbackRate = medianInterval > 0 ? String(format: "%.1fHz", 1_000 / medianInterval) : "样本不足"
        return "设备标称刷新上限：\(deviceMaximumRate)Hz；当前低电量：\(lowPowerMode ? "开" : "关")；"
            + "link 请求（本轮）：\(requested)；回调间隔换算频率：\(callbackRate)（非屏幕 FPS）"
    }
}
