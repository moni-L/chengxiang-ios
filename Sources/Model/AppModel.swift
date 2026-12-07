import Foundation
import SwiftUI
import AVFoundation
import UIKit

final class AppModel: ObservableObject {
    @Published var pin: String
    @Published var address: String = "探测中…"
    @Published var log: String = ""
    @Published var connected = false
    @Published var muted = false
    @Published var videoSize = CGSize.zero
    @Published var fpsText = "—"
    /// 屏上诊断：收/丢/入队 + 这一秒里最长的帧间隔。演示时用来判断卡在哪一端。
    @Published var statsText = "—"

    let decoder = H264Decoder()
    private let audio = AudioSink()
    private lazy var server = ReceiverServer(
        pinProvider: { [weak self] in self?.pin ?? "0000" },
        specProvider: { AppModel.screenSpec() }
    )

    private var frameCount = 0
    private var fpsSince = Date()
    private var started = false
    private var watchdog: Timer?

    /// 帧到达间隔统计：上一次到达时刻、这一秒内的最大间隔。
    private var lastFrameAt: Date?
    private var gapMaxMs = 0
    private var gapSumMs = 0
    private var gapCount = 0

    /// 诊断：这一秒内每一帧的到达间隔（毫秒）。网络线程写、定时器读，用锁护着。
    /// 只留最近 180 个样本（60fps 下约 3 秒），够算 P50/P99 又不占内存。
    private let gapLock = NSLock()
    private var gapSamples: [Int] = []
    private var diagTimer: Timer?

    init() {
        let saved = UserDefaults.standard.string(forKey: "cx.pin") ?? ""
        if saved.count == 4 {
            pin = saved
        } else {
            let fresh = String(format: "%04d", Int.random(in: 0...9999))
            pin = fresh
            UserDefaults.standard.set(fresh, forKey: "cx.pin")
        }
    }

    var displayLayer: AVSampleBufferDisplayLayer { decoder.displayLayer }

    func start() {
        guard !started else { return }
        started = true
        server.events = self
        decoder.onVideoSize = { [weak self] size in
            DispatchQueue.main.async { self?.videoSize = size }
        }
        decoder.onLog = { [weak self] text in
            DispatchQueue.main.async { self?.appendLog(text) }
        }
        // 解码统计不进 @Published：那条路每秒会让整个 body 重算一次，连带
        // VideoSurface.updateUIView 也被调用。现在改成两条出口 ——
        // 屏上一条 UILabel 诊断条（DiagOverlay，不参与布局），
        // 加一条每 10 秒回传给素象的日志（DiagLog）。
        audio.onLog = { [weak self] text in
            DispatchQueue.main.async { self?.appendLog(text) }
        }
        address = server.address
        server.start()
        // 诊断日志的回传出口。挂在这里而不是 init：必须等 server 建好。
        DiagLog.shared.attach { [weak self] text in
            self?.server.sendLog(text) ?? false
        }
        startDiag()
        // 等待页/投屏中都不许自动锁屏：iOS 一旦锁屏就把 App 挂起，监听还在但没人
        // accept，手机侧看到的正是「等不到回应」。这是用户不需要去改系统设置的修法。
        UIApplication.shared.isIdleTimerDisabled = true
        startWatchdog()
        appendLog("承象已就绪，在素象里输入上面的地址和密码")
    }

    func stop() {
        stopWatchdog()
        // 先补发尾巴，再关 session —— 顺序反了日志就发不出去了。
        stopDiag()
        DiagLog.shared.flushNow()
        server.stop()
        audio.stop()
        decoder.reset()
        DiagOverlay.shared.hide()
        UIApplication.shared.isIdleTimerDisabled = false
        started = false
    }

    /// 每 2 秒看一次监听是否还活着。被系统收掉（切后台回来、端口被抢、
    /// 上一次 stop 没走干净）就自己拉起来，避免「界面正常但连不上」。
    private func startWatchdog() {
        watchdog?.invalidate()
        watchdog = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self = self, self.started else { return }
            guard !self.server.isRunning else { return }
            self.server.start()
            if self.server.isRunning { self.appendLog("监听已恢复") }
        }
    }

    private func stopWatchdog() {
        watchdog?.invalidate()
        watchdog = nil
    }

    // MARK: - 诊断

    /// 每秒把这一秒的到达间隔和解码器快照合成一行，进日志缓冲 + 屏上诊断条。
    ///
    /// 只跑在 Timer 回调里（主线程），不碰 `@Published`，所以不会触发视图重算。
    private func startDiag() {
        diagTimer?.invalidate()
        diagTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.emitDiag()
        }
    }

    private func stopDiag() {
        diagTimer?.invalidate()
        diagTimer = nil
    }

    private func emitDiag() {
        gapLock.lock()
        let gaps = gapSamples
        gapSamples.removeAll(keepingCapacity: true)
        gapLock.unlock()

        guard connected else { return }
        let m = decoder.metrics()
        let sorted = gaps.sorted()
        func pct(_ p: Double) -> Int {
            guard !sorted.isEmpty else { return 0 }
            let i = min(sorted.count - 1, max(0, Int(Double(sorted.count - 1) * p)))
            return sorted[i]
        }
        let gapP50 = pct(0.5)
        let gapP99 = pct(0.99)
        let gapMax = sorted.last ?? 0
        let w = Int(videoSize.width)
        let h = Int(videoSize.height)

        // 这一行是给我看的原始数据，字段顺序固定，方便 grep。
        // 整数一律用插值不用 %d：String(format:) 的 %d 要 32 位，而 Int 是 64 位。
        let line = "[diag] fps=\(Int(m.fps))"
            + " recv=\(m.recv) enq=\(m.enq) drop=\(m.drop) busy=\(m.busy) flush=\(m.flush)"
            + " dec=\(String(format: "%.1f", m.decodeMs))ms"
            + " gap50=\(gapP50) gap99=\(gapP99) gapmax=\(gapMax)"
            + " off=\(String(format: "%+.1f", m.offsetMs))ms"
            + " step=\(m.stepTicks) hz=\(m.panelHz) size=\(w)x\(h)"
        DiagLog.shared.append(line)

        // 屏上那条只留最关键的四个数，一行读得完。
        let brief = "\(Int(m.fps))fps 丢\(m.drop)"
            + " 间隙99=\(gapP99)ms 偏\(String(format: "%+.0f", m.offsetMs))ms 刷\(m.flush)"
        DiagOverlay.shared.update(brief)
    }

    func setMuted(_ value: Bool) {
        muted = value
        audio.setMuted(value)
    }

    func sendTouch(phase: UInt8, x: Float, y: Float) {
        server.sendTouch(phase: phase, x: x, y: y)
    }

    func sendKey(_ code: Int32) {
        server.sendKey(code: code)
    }

    func setPin(_ value: String) {
        let digits = String(value.filter(\.isNumber).prefix(4))
        guard digits.count == 4 else { return }
        pin = digits
        UserDefaults.standard.set(digits, forKey: "cx.pin")
    }

    private func appendLog(_ text: String) {
        let stamp = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        log = "[\(stamp)] \(text)\n" + log
        if log.count > 4000 { log = String(log.prefix(4000)) }
    }

    /// iPad 的物理像素 + xdpi。让手机按这个尺寸建虚拟屏，
    /// dp 正好等于 iPad 的点尺寸，字体比例才和本机一致。
    static func screenSpec() -> ScreenSpec {
        let screen = UIScreen.main
        let native = screen.nativeBounds.size
        let scale = screen.nativeScale
        let xdpi = Int((160 * scale).rounded())
        var w = Int(native.width)
        var h = Int(native.height)
        // UIScreen.nativeBounds 固定是竖屏基准；投屏按横屏报。
        if w < h { swap(&w, &h) }
        // 编码器友好上限，与 PC 端 MAX_LONG_EDGE 一致。
        let maxEdge = 2560
        if max(w, h) > maxEdge {
            let s = CGFloat(maxEdge) / CGFloat(max(w, h))
            w = Int(CGFloat(w) * s) / 2 * 2
            h = Int(CGFloat(h) * s) / 2 * 2
        }
        return ScreenSpec(width: w, height: h, xdpi: xdpi, densityDpi: xdpi, rotation: 0)
    }
}

extension AppModel: ReceiverEvents {
    func onLog(_ text: String) {
        DispatchQueue.main.async { self.appendLog(text) }
    }

    func onSession(_ session: Session?) {
        DispatchQueue.main.async {
            self.connected = session != nil
            if session == nil {
                self.videoSize = .zero
                self.fpsText = "—"
                self.statsText = "—"
                // 断开前把还没发出去的日志尾巴补一把（socket 这时通常已经没了，
                // 所以真正的兜底还是每 10 秒的增量推送）。
                DiagLog.shared.flushNow()
                DiagOverlay.shared.hide()
            }
            self.lastFrameAt = nil
            self.gapMaxMs = 0
            self.gapSumMs = 0
            self.gapCount = 0
            self.gapLock.lock()
            self.gapSamples.removeAll(keepingCapacity: true)
            self.gapLock.unlock()
        }
    }

    func onVideo(_ payload: Data) {
        let now = Date()
        if let last = lastFrameAt {
            let gap = Int(now.timeIntervalSince(last) * 1000)
            if gap > gapMaxMs { gapMaxMs = gap }
            gapSumMs += gap
            gapCount += 1
            gapLock.lock()
            gapSamples.append(gap)
            if gapSamples.count > 180 { gapSamples.removeFirst(gapSamples.count - 180) }
            gapLock.unlock()
        }
        lastFrameAt = now
        decoder.feed(payload)
        frameCount += 1
        let elapsed = now.timeIntervalSince(fpsSince)
        if elapsed >= 1 {
            let fps = Double(frameCount) / elapsed
            frameCount = 0
            fpsSince = now
            let text = String(format: "%.0f fps", fps)
            DispatchQueue.main.async { self.fpsText = text }
        }
    }

    func onHint(_ width: Int32, _ height: Int32, _ rotation: Int32) {
        let size = CGSize(width: Int(width), height: Int(height))
        DispatchQueue.main.async { self.videoSize = size }
    }

    func onAudio(_ rate: Int32, _ channels: Int32, _ pcm: Data) {
        audio.feed(rate: rate, channels: channels, pcm: pcm)
    }
}
