import Foundation
import UIKit

/// 诊断日志：环形缓冲 + 定期回传 + 落盘。
///
/// ## 为什么不是「结束投屏时一次性发」
///
/// 投屏有三种结束方式，只有「用户在 iPad 上主动点断开」那一刻 socket 还在：
///
/// | 结束方式 | 能否发出 |
/// |---|---|
/// | 用户主动断开 | 能 |
/// | 手机端断开 / 熄屏 / Wi-Fi 掉 | 不能，socket 已经没了 |
/// | App 崩溃 / 被系统挂起 | 不能，代码没跑到 |
///
/// 而最需要日志的恰恰是后两种。所以改成**每 10 秒推一次增量**，
/// 异常退出最多丢 10 秒；结束时再补一把尾巴，那是额外的收益。
///
/// ## 为什么还要落盘
///
/// 手机端现在没接这个类型（素象那份改动还没编进去），日志发出去会被丢掉。
/// 落一份到 Documents/cx-diag.log，至少能从「文件」App 里导出来看。
final class DiagLog {
    static let shared = DiagLog()

    /// 返回 true 表示这一批真的写进 socket 了。写不进去就留着，下一轮再试。
    typealias Sink = (String) -> Bool

    private let queue = DispatchQueue(label: "cx.diag", qos: .utility)
    private var pending: [String] = []
    private var lastFlush = Date()
    private var sink: Sink?

    /// 10 秒一批。再短就太吵，再长崩溃时丢的数据太多。
    private let flushInterval: TimeInterval = 10
    /// 发送端一直不在时别无限攒，只留最近这么多行。
    private let maxPending = 240
    /// 一条记录别超过这个字节数。发送端要按行拆，太大不好处理。
    private let maxChunkBytes = 6 * 1024
    /// 落盘文件超过这个大小就重开，避免长期开着无限长。
    private let maxFileBytes = 1 * 1024 * 1024

    private lazy var fileURL: URL = {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent("cx-diag.log")
    }()

    private lazy var stamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    func attach(_ sink: @escaping Sink) {
        queue.async {
            self.sink = sink
            self.rotateFileIfNeeded()
        }
    }

    func append(_ line: String) {
        queue.async { [weak self] in
            guard let self = self else { return }
            let stamped = "\(self.stamp.string(from: Date())) \(line)"
            self.pending.append(stamped)
            if self.pending.count > self.maxPending {
                self.pending.removeFirst(self.pending.count - self.maxPending)
            }
            self.writeFile(stamped)
            self.flushIfDue()
        }
    }

    /// 会话结束时补一把，把还没发出去的尾巴推掉。
    func flushNow() {
        queue.async { [weak self] in
            self?.flushIfDue(force: true)
        }
    }

    /// 同步版本。`stop()` 里必须用它：先 flush 再关 session，顺序反了日志就发不出去。
    /// 只在主线程调用，不会和 diag 队列自己死锁。
    func flushSync() {
        queue.sync { [weak self] in
            self?.flushIfDue(force: true)
        }
    }

    private func flushIfDue(force: Bool = false) {
        let now = Date()
        guard force || now.timeIntervalSince(lastFlush) >= flushInterval else { return }
        lastFlush = now
        guard let sink = sink, !pending.isEmpty else { return }

        // 按 maxChunkBytes 切块，每块一条 TYPE_LOG 记录。
        var chunk = ""
        var allSent = true
        for line in pending {
            if !chunk.isEmpty && chunk.utf8.count + line.utf8.count + 1 > maxChunkBytes {
                if !sink(chunk) { allSent = false }
                chunk = ""
            }
            chunk += line + "\n"
        }
        if !chunk.isEmpty, !sink(chunk) { allSent = false }

        // 没送出去就留着（已被 maxPending 截断过，不会无限涨）。
        if allSent { pending.removeAll(keepingCapacity: true) }
    }

    private func writeFile(_ line: String) {
        guard let data = (line + "\n").data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: fileURL) {
            defer { try? handle.close() }
            if let end = try? handle.seekToEnd(), end > UInt64(maxFileBytes) {
                try? handle.truncate(atOffset: 0)
            }
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: fileURL)
        }
    }

    private func rotateFileIfNeeded() {
        let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path)
        if let size = attrs?[.size] as? Int, size > maxFileBytes {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }
}
