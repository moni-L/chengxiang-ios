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

    let decoder = H264Decoder()
    private let audio = AudioSink()
    private lazy var server = ReceiverServer(
        pinProvider: { [weak self] in self?.pin ?? "0000" },
        specProvider: { AppModel.screenSpec() }
    )

    private var frameCount = 0
    private var fpsSince = Date()
    private var started = false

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
        audio.onLog = { [weak self] text in
            DispatchQueue.main.async { self?.appendLog(text) }
        }
        address = server.address
        server.start()
        appendLog("承象已就绪，在素象里输入上面的地址和密码")
    }

    func stop() {
        server.stop()
        audio.stop()
        decoder.reset()
        started = false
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
            }
        }
    }

    func onVideo(_ payload: Data) {
        decoder.feed(payload)
        frameCount += 1
        let now = Date()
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
