import Foundation
import AVFoundation

/// PCM16LE 播放。与 PC 承象一样：静音时一个字节都不送进音频设备，
/// 队列超过 8 块就丢最旧的——宁可丢一点声音，也不能越拖越晚。
///
/// ## 为什么引擎里一律用 float32
///
/// 把 int16 交错格式直接 `engine.connect(player, to: mainMixerNode, format:)`
/// 会踩 AVAudioEngineGraph 的格式断言。那是 **NSException**，Swift 的 `do/catch`
/// 接不住，进程当场被杀：2026-12-04 实测，手机刚发出第一帧 PCM，iPad 上承象
/// 立刻崩溃，8796 / 8797 两个端口同时消失，表现就是「画面正常但一点声音都没有」。
///
/// 所以对外仍是 PCM16LE，进门就转成 float32 非交错，交给 mixer 自己去适配
/// 硬件的采样率。代价是每帧一次乘法，48kHz 双声道约 5 万次/秒，可以忽略。
final class AudioSink {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var attached = false
    private var configured = false
    private var configuredRate: Double = 0
    private var configuredChannels: UInt32 = 0
    private var muted = false
    private let lock = NSLock()
    private var inFlight = 0
    private let maxInFlight = 8
    var onLog: ((String) -> Void)?

    func setMuted(_ value: Bool) {
        lock.lock()
        muted = value
        lock.unlock()
    }

    func feed(rate: Int32, channels: Int32, pcm: Data) {
        // 声道数超过 2 的采集这里不接：mixer 能连，但投屏场景用不到，
        // 而且多声道下 floatChannelData 的布局假设要重新验证。
        guard rate >= 8000, rate <= 192_000, channels >= 1, channels <= 2 else { return }

        lock.lock()
        let silent = muted
        lock.unlock()
        guard !silent else { return }

        guard let fmt = AVAudioFormat(
            standardFormatWithSampleRate: Double(rate),
            channels: AVAudioChannelCount(channels)
        ) else { return }

        guard prepare(rate: Double(rate), channels: UInt32(channels), format: fmt) else { return }

        let frames = AVAudioFrameCount(pcm.count / (2 * Int(channels)))
        guard frames > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames) else { return }
        buffer.frameLength = frames

        // PCM16LE 交错 → float32 非交错。除以 32768 而不是 32767：
        // 负满量程刚好落在 -1.0，不会越界。
        pcm.withUnsafeBytes { raw in
            guard let base = raw.baseAddress,
                  let chans = buffer.floatChannelData else { return }
            let src = base.assumingMemoryBound(to: Int16.self)
            let count = Int(frames)
            let ch = Int(channels)
            for c in 0..<ch {
                let dst = chans[c]
                var i = 0
                while i < count {
                    dst[i] = Float(src[i * ch + c]) / 32768.0
                    i += 1
                }
            }
        }

        lock.lock()
        if inFlight >= maxInFlight {
            lock.unlock()
            return
        }
        inFlight += 1
        lock.unlock()

        if !player.isPlaying { player.play() }
        player.scheduleBuffer(buffer, at: nil, options: []) { [weak self] in
            guard let self = self else { return }
            self.lock.lock()
            self.inFlight = max(0, self.inFlight - 1)
            self.lock.unlock()
        }
    }

    /// 建好引擎并让它跑起来。返回 false 表示这一帧别送了（会话/引擎起不来）。
    private func prepare(rate: Double, channels: UInt32, format fmt: AVAudioFormat) -> Bool {
        lock.lock()
        let needSetup = !configured
        let needReconnect = configured
            && (abs(configuredRate - rate) > 1 || configuredChannels != channels)
        lock.unlock()

        if needSetup {
            let session = AVAudioSession.sharedInstance()
            do {
                try session.setCategory(.playback, mode: .default)
                // 让硬件尽量贴上来，省掉一层重采样；设不上也不致命，mixer 会转。
                try? session.setPreferredSampleRate(rate)
                try session.setActive(true)
            } catch {
                onLog?("音频会话打开失败：\(error.localizedDescription)")
                return false
            }
            if !attached {
                engine.attach(player)
                attached = true
            }
            engine.connect(player, to: engine.mainMixerNode, format: fmt)
            engine.prepare()
            do {
                try engine.start()
            } catch {
                onLog?("音频引擎启动失败：\(error.localizedDescription)")
                return false
            }
            player.play()
            lock.lock()
            configured = true
            configuredRate = rate
            configuredChannels = channels
            lock.unlock()
            return true
        }

        if needReconnect {
            // 引擎运行中改图同样会断言：必须先全停，改完再起。
            player.stop()
            engine.stop()
            engine.disconnectNodeOutput(player)
            engine.connect(player, to: engine.mainMixerNode, format: fmt)
            engine.prepare()
            do {
                try engine.start()
            } catch {
                onLog?("音频引擎重启失败：\(error.localizedDescription)")
                lock.lock()
                configured = false
                lock.unlock()
                return false
            }
            player.play()
            lock.lock()
            configuredRate = rate
            configuredChannels = channels
            lock.unlock()
        }
        return true
    }

    func stop() {
        player.stop()
        engine.stop()
        lock.lock()
        configured = false
        configuredRate = 0
        configuredChannels = 0
        inFlight = 0
        lock.unlock()
    }
}
