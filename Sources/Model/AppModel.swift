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
        decoder.onStats = { [weak self] recv, drop, enq, flush, busy in
            guard let self else { return }
            let gap = self.gapMaxMs
            let avg = self.gapCount > 0 ? self.gapSumMs / self.gapCount : 0
            self.gapMaxMs = 0
            self.gapSumMs = 0
            self.gapCount = 0
            // 收 42/s 丢 0 入 42 | 间隔 24/146ms
            // flush 次数只在非 0 时显示，免得平时占地方。
            let extra = (flush > 0 ? " ·刷\(flush)" : "") + (busy ? " ·层忙" : "")
            self.statsText = String(
                format: "收%2d 丢%2d 入%2d | 间隔 %d/%dms%@",
                recv, drop, enq, avg, gap, extra
            )
        }
        audio.onLog = { [weak self] text in
            DispatchQueue.main.async { self?.appendLog(text) }
        }
        address = server.address
        server.start()
        // 等待页/投屏中都不许自动锁屏：iOS 一旦锁屏就把 App 挂起，监听还在但没人
        // accept，手机侧看到的正是「等不到回应」。这是用户不需要去改系统设置的修法。
        UIApplication.shared.isIdleTimerDisabled = true
        startWatchdog()
        appendLog("承象已就绪，在素象里输入上面的地址和密码")
    }

    func stop() {
        stopWatchdog()
        server.stop()
        audio.stop()
        decoder.reset()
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
            }
            self.lastFrameAt = nil
            self.gapMaxMs = 0
            self.gapSumMs = 0
            self.gapCount = 0
        }
    }

    func onVideo(_ payload: Data) {
        let now = Date()
        if let last = lastFrameAt {
            let gap = Int(now.timeIntervalSince(last) * 1000)
            if gap > gapMaxMs { gapMaxMs = gap }
            gapSumMs += gap
            gapCount += 1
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
