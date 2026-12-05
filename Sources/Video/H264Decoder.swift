import Foundation
import AVFoundation
import CoreMedia
import VideoToolbox
import UIKit

/// H.264 解码与显示。
///
/// 用 AVSampleBufferDisplayLayer 而不是自己管 VTDecompressionSession：
/// 系统一层做完硬解 + 合成 + 渲染，且天然按时间戳丢帧，跟 PC 承象
/// 「最新帧覆盖式交付」的语义一致。我们要做的只有三件事：
///   1. 把 Annex-B（00 00 01 起始码）转成 AVCC（4 字节长度前缀）
///   2. 缓存 SPS/PPS，喂给 layer 让它能解出第一帧和换分辨率后的帧
///   3. **给每帧生成落在固定网格上的 PTS**（见下）
///
/// ## 为什么要自己排 PTS（抖动缓冲）
///
/// 手机端的素象预览看着顺、iPad 上却顿，根因就在这里：SurfaceFlinger 会按面板 vsync
/// **重新排帧**，源帧来得再歪也会被压到整数拍上；而 AVSampleBufferDisplayLayer 不会——
/// 它严格按我们给的 PTS 显示。
///
/// 旧实现把「到达时刻」直接当 PTS（`CMClockGetHostTimeClock()`），等于把网络抖动
/// 1:1 打在屏幕上：帧间隔本来是 33.3ms，抖成 28/40ms 之后，在 60Hz 面板上就会
/// 有时占 1 拍、有时占 2 拍，观感一顿一顿。
///
/// 现在的做法是 scrcpy `--video-buffer` 那一套：
///   * 每帧的 PTS = 「当前时刻 + 固定延迟」量化到 60Hz 的约数网格上
///   * 多压 [bufferDelaySec] 毫秒，网络抖动全被这段延迟吸收
///   * 落点只可能是 16.67 / 33.33 / 50ms 的整数倍，屏幕上每帧停留时间恒定
///
/// 代价是延迟多 [bufferDelaySec]。看视频完全无感，触控能察觉但不影响操作。
final class H264Decoder {
    let displayLayer = AVSampleBufferDisplayLayer()

    /// 视频像素尺寸，触摸换算要用（letterbox 黑边不算进画面）。
    var onVideoSize: ((CGSize) -> Void)?
    var onLog: ((String) -> Void)?

    /// 每秒报一次：收到几条、因 layer 忙丢掉几条、真正入队几条、中途 flush 几次。
    /// 丢帧率高说明 iPad 这边解码/渲染跟不上，卡顿在接收端而不是发送端；
    /// flush 次数在涨说明解码器反复出错自愈，通常是丢过关键帧。
    var onStats: ((_ recv: Int, _ dropped: Int, _ enqueued: Int, _ flushed: Int, _ queueBusy: Bool) -> Void)?

    /// 抖动缓冲深度。80ms 在 30fps 下是 2.4 帧，足够吸收局域网 + pacer 的残余抖动；
    /// 再大延迟就明显了。想更顺可以调到 0.12，想更低延迟调到 0.05。
    private let bufferDelaySec: Double = 0.08

    private var formatDesc: CMVideoFormatDescription?
    private var sps: Data?
    private var pps: Data?
    private var paramKey = ""
    private var sentFirstFrame = false
    private let queue = DispatchQueue(label: "cx.decode")
    private var dropped = 0

    // MARK: 网格（重定时）

    /// 网格间隔。0 表示直通（源帧率不是 60Hz 的约数，硬排反而更糟）。
    private var gridInterval: Double = 0
    /// 网格原点（host 秒），量化基准。
    private var gridOrigin: Double = 0
    /// 上一帧的 PTS，保证单调递增。
    private var lastPtsSec: Double = -1
    /// 最近的到达时刻，用来估算源帧率。
    private var arrivals: [Double] = []

    // MARK: 待入队队列

    /// layer 忙的时候不能丢帧——P 帧有参考链，丢一帧后面全解错（花屏）。
    /// 所以先攒在这里，等 layer ready 再按网格 PTS 送进去。
    private struct PendingFrame {
        let avcc: Data
        let desc: CMVideoFormatDescription
        let isKey: Bool
    }
    private var pending: [PendingFrame] = []
    private let maxPending = 8
    private var retryTimer: DispatchSourceTimer?

    // 每秒统计用的计数器，只在 queue 上读写。
    private var statRecv = 0
    private var statDrop = 0
    private var statEnq = 0
    private var statFlush = 0
    private var statSince = Date()

    init() {
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = UIColor.black.cgColor
        // CALayer 的 contentsScale 不会从父层继承，默认恒为 1.0。
        // 不显式设的话，这一层的背板只有 frame 那么大（1024×768 点 → 1024×768 像素），
        // 2048×1536 的视频每帧都要在 GPU 上缩到一半再放大回屏幕，白白多一次全屏采样。
        // iPad Pro 9.7（A9X）这类老机器上，这笔开销足够把 60fps 拖到 30fps 出头。
        displayLayer.contentsScale = UIScreen.main.scale
    }

    /// 网络线程调用；真正的工作丢到私有串行队列，避免卡住收包。
    /// 到达时刻在这里取——放到 decode 里取会把队列排队时间也算进间隔，测不准源帧率。
    func feed(_ payload: Data) {
        let arrivedAt = Self.hostNow()
        queue.async { [weak self] in
            self?.decode(payload, arrivedAt: arrivedAt)
        }
    }

    func reset() {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.retryTimer?.cancel()
            self.retryTimer = nil
            self.pending.removeAll()
            self.displayLayer.flush()
            self.formatDesc = nil
            self.sps = nil
            self.pps = nil
            self.paramKey = ""
            self.sentFirstFrame = false
            self.arrivals.removeAll()
            self.gridInterval = 0
            self.lastPtsSec = -1
        }
    }

    private static func hostNow() -> Double {
        CMClockGetTime(CMClockGetHostTimeClock()).seconds
    }

    private func decode(_ payload: Data, arrivedAt: Double) {
        statRecv += 1
        noteArrival(arrivedAt)
        defer { reportStatsIfNeeded() }
        let nals = Self.splitAnnexB(payload)
        guard !nals.isEmpty else { return }

        // 先扫参数集：关键帧前 prepender 会把 SPS/PPS 拼在同一条记录里，
        // 第一条记录也可能是 codec config 单独一条。两种都能吃到。
        var changed = false
        for nal in nals where nal.count > 1 {
            let type = nal[0] & 0x1f
            if type == 7 {
                let d = Data(nal)
                if d != sps { sps = d; changed = true }
            } else if type == 8 {
                let d = Data(nal)
                if d != pps { pps = d; changed = true }
            }
        }

        if changed || formatDesc == nil {
            guard buildFormatDescription() else { return }
        }
        guard let desc = formatDesc else { return }

        // 参数集本身不需要单独送一帧，攒够图像数据再解。
        let vcl = nals.filter { nal in
            guard let first = nal.first else { return false }
            let t = first & 0x1f
            return t == 1 || t == 5
        }
        guard !vcl.isEmpty else { return }

        var avcc = Data()
        for nal in vcl {
            avcc.append(contentsOf: Self.be32(nal.count))
            avcc.append(contentsOf: nal)
        }

        let isKey = (vcl.first?[0] ?? 0) & 0x1f == 5

        // 参数集换了（换分辨率 / 换编码参数）必须清空积压，旧帧的 desc 已经失效。
        if changed {
            pending.removeAll()
            displayLayer.flush()
            sentFirstFrame = false
            lastPtsSec = -1
            statFlush += 1
        }

        // layer 一旦解码出错（丢了参考帧、参数集换了）就会进 failed / requiresFlush 状态，
        // 而且**必须 flush 才能恢复**——不 flush 的话后面每一帧都进不去，画面永久定格。
        if displayLayer.status == .failed || displayLayer.requiresFlushToResumeDecoding {
            displayLayer.flush()
            pending.removeAll()
            sentFirstFrame = false
            lastPtsSec = -1
            statFlush += 1
        }

        // 进缓冲，不直接入队。这里绝不主动丢帧——参考链一断就花屏。
        pending.append(PendingFrame(avcc: avcc, desc: desc, isKey: isKey))
        if pending.count > maxPending {
            // 缓冲溢出说明对端送得比我们能消化得快（或 layer 卡住）。丢最旧的一帧保命，
            // 优先丢非关键帧，关键帧是整条链的起点，丢了更糟。
            if let idx = pending.firstIndex(where: { !$0.isKey }) {
                pending.remove(at: idx)
            } else {
                pending.removeFirst()
            }
            dropped += 1
            statDrop += 1
        }

        drain()
    }

    /// 把缓冲里的帧按网格 PTS 送进 layer，送不动就等 4ms 再试。
    private func drain() {
        while let head = pending.first {
            if !displayLayer.isReadyForMoreMediaData {
                scheduleRetry()
                return
            }
            pending.removeFirst()
            guard let sample = makeSampleBuffer(avcc: head.avcc, desc: head.desc, isKey: head.isKey) else {
                continue
            }
            displayLayer.enqueue(sample)
            statEnq += 1
        }
    }

    private func scheduleRetry() {
        guard retryTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(4))
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }
            self.retryTimer?.cancel()
            self.retryTimer = nil
            self.drain()
        }
        retryTimer = timer
        timer.resume()
    }

    // MARK: - 网格与速率

    private func noteArrival(_ t: Double) {
        arrivals.append(t)
        if arrivals.count > 40 {
            arrivals.removeFirst(arrivals.count - 40)
        }
    }

    /// 每秒估一次源帧率，决定网格间隔。
    ///
    /// 只取 60Hz 的约数：60 / 30 / 20。别的值（43fps 之类）在 60Hz 屏上每帧占 1.43 拍，
    /// 怎么排都会顿，硬排不如直通，让 layer 按到达时刻走，至少不额外增加延迟。
    private func updateGrid() {
        guard arrivals.count >= 8 else { return }
        let span = arrivals[arrivals.count - 1] - arrivals[0]
        guard span > 0.2 else { return }
        let rate = Double(arrivals.count - 1) / span

        let newInterval: Double
        if rate >= 48.0 {
            newInterval = 1.0 / 60.0
        } else if rate >= 24.0 {
            newInterval = 1.0 / 30.0
        } else if rate >= 15.0 {
            newInterval = 1.0 / 20.0
        } else {
            newInterval = 0
        }
        if newInterval != gridInterval {
            gridInterval = newInterval
            gridOrigin = Self.hostNow()
            lastPtsSec = -1
        }
    }

    /// 把「当前时刻 + 缓冲延迟」量化到网格上，得到这一帧的显示时刻。
    private func nextPresentationTime() -> CMTime {
        let now = Self.hostNow()
        guard gridInterval > 0 else {
            // 直通：按到达时刻显示，保持旧行为。
            return CMClockGetTime(CMClockGetHostTimeClock())
        }
        let target = now + bufferDelaySec
        var slot = ((target - gridOrigin) / gridInterval).rounded()
        var pts = gridOrigin + slot * gridInterval
        // 单调性：抖动可能让新帧量化到上一帧同一拍甚至更早，压到下一拍。
        if lastPtsSec > 0 && pts <= lastPtsSec {
            slot = ((lastPtsSec - gridOrigin) / gridInterval).rounded(.up) + 1
            pts = gridOrigin + slot * gridInterval
        }
        // 落后太多（缓冲被拉空，比如卡了一下）：把网格原点前移到「现在 + 延迟」，
        // 否则会连续补课式地快放。
        if pts < now {
            gridOrigin = now + bufferDelaySec - slot * gridInterval
            pts = gridOrigin + slot * gridInterval
        }
        lastPtsSec = pts
        return CMTime(seconds: pts, preferredTimescale: 600)
    }

    /// 每秒把这一秒的收/丢/入队/flush 数报一次。`queueBusy` 是当前采样瞬间 layer 的状态，
    /// 用来区分「偶发丢一帧」和「持续跟不上」。
    private func reportStatsIfNeeded() {
        let now = Date()
        let elapsed = now.timeIntervalSince(statSince)
        guard elapsed >= 1.0 else { return }
        updateGrid()
        let recv = statRecv
        let drop = statDrop
        let enq = statEnq
        let flush = statFlush
        statRecv = 0
        statDrop = 0
        statEnq = 0
        statFlush = 0
        statSince = now
        let busy = !displayLayer.isReadyForMoreMediaData
        DispatchQueue.main.async { [weak self] in
            self?.onStats?(recv, drop, enq, flush, busy)
        }
    }

    private func buildFormatDescription() -> Bool {
        guard let sps = sps, let pps = pps else { return false }
        let key = sps.base64EncodedString() + "|" + pps.base64EncodedString()
        if key == paramKey && formatDesc != nil { return true }

        var newDesc: CMVideoFormatDescription?
        let status = sps.withUnsafeBytes { spsRaw -> OSStatus in
            pps.withUnsafeBytes { ppsRaw -> OSStatus in
                guard let sp = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                      let pp = ppsRaw.bindMemory(to: UInt8.self).baseAddress else {
                    return -1
                }
                var pointers: [UnsafePointer<UInt8>] = [sp, pp]
                var sizes: [Int] = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: &pointers,
                    parameterSetSizes: &sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &newDesc
                )
            }
        }
        guard status == noErr, let desc = newDesc else {
            onLog?("SPS/PPS 无效，丢弃这一批参数集")
            return false
        }

        let different = formatDesc != nil
        formatDesc = desc
        paramKey = key
        if different {
            displayLayer.flush()
        }
        let dims = CMVideoFormatDescriptionGetDimensions(desc)
        let size = CGSize(width: Int(dims.width), height: Int(dims.height))
        DispatchQueue.main.async { [weak self] in
            self?.onVideoSize?(size)
        }
        return true
    }

    private func makeSampleBuffer(avcc: Data, desc: CMVideoFormatDescription, isKey: Bool) -> CMSampleBuffer? {
        var block: CMBlockBuffer?
        let allocStatus = avcc.withUnsafeBytes { raw -> OSStatus in
            CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,
                blockLength: avcc.count,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: avcc.count,
                flags: CMBlockBufferFlags(0),
                blockBufferOut: &block
            )
        }
        guard allocStatus == noErr, let bb = block else { return nil }
        let copyStatus = avcc.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: base, blockBuffer: bb, offsetIntoDestination: 0, dataLength: avcc.count
            )
        }
        guard copyStatus == noErr else { return nil }

        // PTS 由 nextPresentationTime 给出：落在 60Hz 约数网格上，网络抖动影响不到显示时刻。
        // 千万不能用自增计数器——那样 1 秒的帧会在几毫秒内放完，画面闪一下就定格。
        let pts = nextPresentationTime()
        var timing = CMSampleTimingInfo(
            duration: gridInterval > 0
                ? CMTime(seconds: gridInterval, preferredTimescale: 600)
                : CMTime(value: 1, timescale: 60),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )
        var sampleSize = avcc.count
        var sample: CMSampleBuffer?
        let status = CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: bb,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: desc,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sample
        )
        guard status == noErr, let sb = sample else { return nil }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let raw = CFArrayGetValueAtIndex(attachments, 0)
            let dict = unsafeBitCast(raw, to: CFMutableDictionary.self)
            let boolTrue = unsafeBitCast(kCFBooleanTrue, to: UnsafeRawPointer.self)
            if !isKey {
                CFDictionarySetValue(
                    dict,
                    unsafeBitCast(kCMSampleAttachmentKey_NotSync, to: UnsafeRawPointer.self),
                    boolTrue
                )
            }
            // 直通模式才用 DisplayImmediately：让 layer 立刻起步，不等基准时间戳。
            // 网格模式下必须让 layer 等 PTS，否则第一帧插队、后面全乱。
            if gridInterval <= 0 && !sentFirstFrame {
                CFDictionarySetValue(
                    dict,
                    unsafeBitCast(kCMSampleAttachmentKey_DisplayImmediately, to: UnsafeRawPointer.self),
                    boolTrue
                )
                sentFirstFrame = true
            }
        }
        return sb
    }

    // MARK: - NAL 工具

    /// 00 00 01 / 00 00 00 01 起始码切分，返回的 NAL 不含起始码。
    static func splitAnnexB(_ data: Data) -> [[UInt8]] {
        let bytes = [UInt8](data)
        var nals: [[UInt8]] = []
        var i = 0
        var start = -1
        while i + 2 < bytes.count {
            let isThree = bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 1
            let isFour = i + 3 < bytes.count && bytes[i] == 0 && bytes[i + 1] == 0
                && bytes[i + 2] == 0 && bytes[i + 3] == 1
            if isThree || isFour {
                if start >= 0 && i > start {
                    nals.append(Array(bytes[start..<i]))
                }
                start = i + (isFour ? 4 : 3)
                i = start
            } else {
                i += 1
            }
        }
        if start >= 0 && start < bytes.count {
            nals.append(Array(bytes[start...]))
        }
        return nals
    }

    private static func be32(_ value: Int) -> [UInt8] {
        let v = UInt32(truncatingIfNeeded: value)
        return [
            UInt8((v >> 24) & 0xff), UInt8((v >> 16) & 0xff),
            UInt8((v >> 8) & 0xff), UInt8(v & 0xff),
        ]
    }
}
