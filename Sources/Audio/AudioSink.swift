import Foundation
import AVFoundation

/// PCM16LE 播放。与 PC 承象一样：静音时一个字节都不送进音频设备，
/// 队列超过 8 块就丢最旧的——宁可丢一点声音，也不能越拖越晚。
final class AudioSink {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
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
        lock.lock()
        let silent = muted
        lock.unlock()
        guard !silent else { return }

        guard let fmt = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: Double(rate),
            channels: AVAudioChannelCount(channels),
            interleaved: true
        ) else { return }

        prepare(rate: Double(rate), channels: UInt32(channels), format: fmt)

        let frames = AVAudioFrameCount(pcm.count / (2 * Int(channels)))
        guard frames > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames) else { return }
        buffer.frameLength = frames
        pcm.withUnsafeBytes { raw in
            guard let src = raw.baseAddress,
                  let dst = buffer.int16ChannelData?[0] else { return }
            dst.update(from: src.assumingMemoryBound(to: Int16.self), count: Int(frames) * Int(channels))
        }

        lock.lock()
        if inFlight >= maxInFlight {
            lock.unlock()
            return
        }
        inFlight += 1
        lock.unlock()

        player.scheduleBuffer(buffer, at: nil, options: []) { [weak self] in
            guard let self = self else { return }
            self.lock.lock()
            self.inFlight = max(0, self.inFlight - 1)
            self.lock.unlock()
        }
    }

    private func prepare(rate: Double, channels: UInt32, format fmt: AVAudioFormat) {
        lock.lock()
        let needSetup = !configured
        let needReconnect = configured
            && (abs(configuredRate - rate) > 1 || configuredChannels != channels)
        lock.unlock()

        if needSetup {
            let session = AVAudioSession.sharedInstance()
            do {
                try session.setCategory(.playback, mode: .default)
                try session.setActive(true)
            } catch {
                onLog?("音频会话打开失败：\(error.localizedDescription)")
                return
            }
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: fmt)
            do {
                try engine.start()
                player.play()
            } catch {
                onLog?("音频引擎启动失败：\(error.localizedDescription)")
                return
            }
            lock.lock()
            configured = true
            configuredRate = rate
            configuredChannels = channels
            lock.unlock()
        } else if needReconnect {
            // 采样率/声道变了：重连一次，避免系统按旧格式解释新数据。
            engine.disconnectNodeOutput(player)
            engine.connect(player, to: engine.mainMixerNode, format: fmt)
            lock.lock()
            configuredRate = rate
            configuredChannels = channels
            lock.unlock()
        }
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
