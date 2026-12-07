import Foundation
import AVFoundation
import CoreMedia
import VideoToolbox
import UIKit

/// 解码器每秒报一次的快照。由 AppModel 的定时器取走写进诊断日志。
/// 故意不走 `@Published` —— 那条路每秒会让整棵 SwiftUI 视图重算一次。
struct DecoderMetrics {
    /// 累计收到几条、入队几条、丢了几条、入队时 layer 还忙的次数、flush 次数。
    var recv = 0
    var enq = 0
    var drop = 0
    var busy = 0
    var flush = 0
    /// 最近一秒的收帧率、单帧 decode() 平均耗时（毫秒）。
    var fps = 0.0
    var decodeMs = 0.0
    /// 虚拟时钟相对 host clock 的偏移。正数表示 PTS 排在未来，就是抖动缓冲的深度。
    var offsetMs = 0.0
    /// 当前每帧推进几拍：1 = 60fps 源，2 = 30fps 源。
    var stepTicks = 1
    /// 面板刷新率。120Hz 和 60Hz 的判据完全不同，必须记下来。
    var panelHz = 0
}

/// H.264 解码与显示。
///
/// 用 AVSampleBufferDisplayLayer 而不是自己管 VTDecompressionSession：
/// 系统一层做完硬解 + 合成 + 渲染，我们要做的只有三件事：
///   1. 把 Annex-B（00 00 01 起始码）转成 AVCC（4 字节长度前缀）
///   2. 缓存 SPS/PPS，喂给 layer 让它能解出第一帧和换分辨率后的帧
///   3. **自己生成均匀的 PTS**（见下）
///
/// ## 为什么 PTS 必须自己排
///
/// `AVSampleBufferDisplayLayer` 严格按 PTS 在面板 vsync 上显示，不会像
/// SurfaceFlinger 那样把歪掉的到达节奏重新排到整数拍上。旧实现把「到达时刻」
/// 直接当 PTS，等于把网络抖动 1:1 打在屏幕上：帧间隔本来是 16.7ms，抖成 14/20ms
/// 之后，落在 60Hz 网格上就变成有时占 1 拍、有时占 2 拍 —— 帧数一个不少，看着就是顿。
///
/// 现在的做法是给每帧一个**锚定到 host clock 的虚拟时钟**：
///   * 按这一帧的**实际到达间隔**推进整数拍（16.7ms→1 拍、33ms→2 拍），
///     掉帧时虚拟时钟跟着跳，缓冲不会被吃掉；正常 60fps 时相邻 PTS 严格等距
///   * 时钟收敛到「host + leadTargetSec」，多出来的这一段就是抖动缓冲
///   * 领先/落后各夹 1 拍，防止突发把延迟推高、也防止攒账补课
///
/// 因为 PTS 始终锚在 host clock 上，**延迟不会累积**：真的跟不上时 layer 会按
/// PTS 丢掉「已经过期」的帧，那条路径是「不显示」而不是「不解码」，参考链不受影响。
final class H264Decoder {
    let displayLayer = AVSampleBufferDisplayLayer()

    /// 视频像素尺寸，触摸换算要用（letterbox 黑边不算进画面）。
    var onVideoSize: ((CGSize) -> Void)?
    var onLog: ((String) -> Void)?

    /// 抖动缓冲的目标深度。虚拟时钟会稳定停在「host + 这个值」附近。
    ///
    /// 15ms 是实测出来的：iPad 端到达间隔 P99 是 26ms，比 60fps 的 16.7ms
    /// 多出约 9ms，缓冲必须显著大于这个数才吸收得掉。12ms 只是勉强够，
    /// 15ms 留出余量后实测 offset 稳在 +12~13ms，26ms 的尖峰不再变成停一拍。
    ///
    /// 代价是画面比原来多等约 7ms（从 6 到 13）。触控走独立上行路径，不受影响。
    /// 注意：音频走独立链路，**视频这边加多少，音画就错开多少**，别调太大。
    private let leadTargetSec: Double = 0.015

    private var formatDesc: CMVideoFormatDescription?
    private var sps: Data?
    private var pps: Data?
    private var paramKey = ""
    private var sentFirstFrame = false
    /// 解码不能掉优先级：被系统降级时帧会成串地晚到，正好放大 PTS 抖动。
    private let queue = DispatchQueue(label: "cx.decode", qos: .userInteractive)

    // MARK: 虚拟时钟（重定时）

    private let tick = CMTime(value: 1, timescale: 60)
    private var vclock = CMTime.invalid
    private var lastArrival = CMTime.invalid
    private var stepTicks = 1

    // MARK: 统计（只在 queue 上读写，snapshot 用锁保护）

    private let statLock = NSLock()
    private var snap = DecoderMetrics()
    private let panelHz: Int
    private var totalRecv = 0
    private var totalEnq = 0
    private var totalDrop = 0
    private var totalBusy = 0
    private var totalFlush = 0
    private var statRecv = 0
    private var statDecodeMs = 0.0
    private var statSince = Date()

    init() {
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = UIColor.black.cgColor
        // CALayer 的 contentsScale 不会从父层继承，默认恒为 1.0。
        // 不显式设的话，这一层的背板只有 frame 那么大（1024×768 点 → 1024×768 像素），
        // 2048×1536 的视频每帧都要在 GPU 上缩到一半再放大回屏幕，白白多一次全屏采样。
        // iPad Pro 9.7（A9X）这类老机器上，这笔开销足够把 60fps 拖到 30fps 出头。
        displayLayer.contentsScale = UIScreen.main.scale
        panelHz = UIScreen.main.maximumFramesPerSecond
    }

    /// 网络线程调用；真正的工作丢到私有串行队列，避免卡住收包。
    ///
    /// 到达时刻**必须在这里取**。放到 decode() 里取会把队列排队时间也算进间隔，
    /// 估出来的源帧率是错的，虚拟时钟的步长就会选错。
    func feed(_ payload: Data) {
        let arrived = CMClockGetTime(CMClockGetHostTimeClock())
        queue.async { [weak self] in
            self?.decode(payload, arrived: arrived)
        }
    }

    /// 给 AppModel 的定时器读，线程安全。
    func metrics() -> DecoderMetrics {
        statLock.lock()
        defer { statLock.unlock() }
        return snap
    }

    func reset() {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.displayLayer.flush()
            self.formatDesc = nil
            self.sps = nil
            self.pps = nil
            self.paramKey = ""
            self.sentFirstFrame = false
            self.reanchor()
        }
    }

    /// 重新锚定虚拟时钟。flush 之后必须做：否则暂停几分钟再恢复时，
    /// 时钟还停在过去，layer 会把攒下的帧一次性连放出来。
    private func reanchor() {
        vclock = .invalid
        lastArrival = .invalid
    }

    private func decode(_ payload: Data, arrived: CMTime) {
        let t0 = CFAbsoluteTimeGetCurrent()
        totalRecv += 1
        statRecv += 1
        defer {
            statDecodeMs += (CFAbsoluteTimeGetCurrent() - t0) * 1000
            reportIfNeeded(now: arrived)
        }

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
        avcc.reserveCapacity(payload.count + vcl.count * 4)
        for nal in vcl {
            avcc.append(contentsOf: Self.be32(nal.count))
            avcc.append(contentsOf: nal)
        }

        let isKey = (vcl.first?[0] ?? 0) & 0x1f == 5

        // layer 一旦解码出错（丢了参考帧、参数集换了）就会进 failed / requiresFlush 状态，
        // 而且**必须 flush 才能恢复**——不 flush 的话后面每一帧都进不去，画面永久定格。
        if displayLayer.status == .failed || displayLayer.requiresFlushToResumeDecoding {
            displayLayer.flush()
            sentFirstFrame = false
            reanchor()
            totalFlush += 1
        }

        // ## 忙的时候**不丢帧**
        //
        // 旧实现在这里丢 P 帧，代价极坏：丢一帧参考链就断，后面全花，然后进 failed、
        // flush、下一帧 DisplayImmediately 插队 —— 一个硬跳一格。而 IDR 间隔是 1 秒，
        // 也就是说一次忙导致的丢帧，最坏能让画面停 1 秒。
        //
        // `isReadyForMoreMediaData` 只是「建议」，不是禁令。忙时照常入队，layer 自己
        // 会消化；真的跟不上，它会按 PTS 丢掉已经过期的帧 —— 那条路径只影响**显示**，
        // 不影响解码顺序，参考链不会断。
        //
        // 上一版之所以花屏，是因为它把帧留在自己的数组里再用定时器重塞，打乱了顺序。
        // 这里永远是「来一帧、入队一帧」，顺序由串行队列保证，没有乱序的可能。
        if !displayLayer.isReadyForMoreMediaData {
            totalBusy += 1
        }

        guard let sample = makeSampleBuffer(avcc: avcc, desc: desc, isKey: isKey, host: arrived) else {
            // 走到这里说明连 CMSampleBuffer 都没造出来（内存不足之类），
            // 是真的丢了一帧。正常情况下这个数应该恒为 0。
            totalDrop += 1
            return
        }
        displayLayer.enqueue(sample)
        totalEnq += 1
    }

    /// 生成这一帧的 PTS 和 duration。
    ///
    /// 三条约束同时满足才不会看出问题：
    ///   1. 相邻 PTS 严格等距（用 stepTicks 控制，60fps 源 1 拍、30fps 源 2 拍）
    ///   2. 整体贴着 host clock，不能漂（否则延迟会累积或出现补播）
    ///   3. 步长调整必须极慢（每帧最多 2ms），否则调整本身就成了新的抖动
    private func nextPTS(host: CMTime) -> (pts: CMTime, duration: CMTime) {
        if !vclock.isValid {
            vclock = host
            lastArrival = host
            return (vclock, tick)
        }

        let gapSec = CMTimeGetSeconds(CMTimeSubtract(host, lastArrival))
        lastArrival = host
        // 用**这一帧的实际间隔**决定推进几拍，不能用平滑值。
        //
        // 2026-12-07 实机定位：iPad 上 offset 在 -4~+16ms 之间锯齿摆动，周期约 1 秒，
        // 正好对应「每秒少收一帧」的那一次 33ms 长间隔。原因就是这里原来用 EMA
        // （权重 0.9/0.1）平滑：一次 33ms 只让 EMA 从 17 涨到 18.6ms，
        // round(18.6/16.667) 仍然是 1 拍 —— 虚拟时钟这一帧只走 16.7ms 而真实过了 33ms，
        // offset 立刻从 +12 掉到 -4；收敛项每帧只能补 0.3~0.5ms，需要三十多帧才爬回来，
        // 然后在下一个长间隔再掉下去。offset < 0 的那段时间缓冲等于为零，
        // 晚到的帧直接晚一拍上屏 —— 就是每秒一两次的顿。
        //
        // 换成瞬时间隔后：16.7ms→1 拍、33ms→2 拍、50ms→3 拍，
        // 掉一帧时虚拟时钟跟着跳一拍，offset 不再被吃掉。
        // 分界在 1.5 拍（25ms）：正常 60fps 的 ±3ms 抖动（13.7~19.7ms）不会被误判成掉帧。
        let steps = Int((gapSec / CMTimeGetSeconds(tick)).rounded())
        stepTicks = min(max(steps, 1), 8)

        let base = CMTimeMultiply(tick, multiplier: Int32(stepTicks))
        // 朝 host + leadTargetSec 收敛。增益必须够大，否则打不过时钟漂移：
        //
        // 步长固定 1 拍是 16.667ms，而 iPad 实测平均到达间隔是 16.95ms（59fps），
        // 每帧有 0.28ms 的净漂移。增益 3% 时稳态误差是 0.28/0.03 ≈ 9ms，
        // 也就是 offset 只能停在 15-9 = 6ms 左右 —— 缓冲只有 6ms，吃不下 9ms 抖动。
        // 这才是最初 offset 一直显示 +6ms 而非 +12ms 的原因。
        //
        // 提到 12% 后稳态误差降到 0.28/0.12 ≈ 2.3ms，offset 稳在 +12~13ms。
        // 每帧步长变化最大 0.28ms，远小于一个 vsync 周期，看不出抖动。
        let target = CMTimeAdd(host, CMTime(seconds: leadTargetSec, preferredTimescale: 60_000))
        let err = CMTimeGetSeconds(CMTimeSubtract(target, vclock))
        let nudge = max(-0.002, min(0.002, err * 0.12))
        vclock = CMTimeAdd(
            vclock,
            CMTimeAdd(base, CMTime(seconds: nudge, preferredTimescale: 600_000))
        )

        // 硬夹。领先太多说明源在爆发（压回 1 拍内，等于 1 帧的抖动缓冲）；
        // 落后太多说明中间有空档（贴回 1 拍内，别攒着「补课」）。
        let hi = CMTimeAdd(host, tick)
        let lo = CMTimeSubtract(host, tick)
        if CMTimeCompare(vclock, hi) > 0 { vclock = hi }
        if CMTimeCompare(vclock, lo) < 0 { vclock = lo }
        return (vclock, base)
    }

    /// 每秒把这一秒的收/丢/入队/flush/耗时和虚拟时钟偏移报一次。
    private func reportIfNeeded(now: CMTime) {
        let t = Date()
        let elapsed = t.timeIntervalSince(statSince)
        guard elapsed >= 1.0 else { return }

        var m = DecoderMetrics()
        m.recv = totalRecv
        m.enq = totalEnq
        m.drop = totalDrop
        m.busy = totalBusy
        m.flush = totalFlush
        m.fps = Double(statRecv) / elapsed
        m.decodeMs = statRecv > 0 ? statDecodeMs / Double(statRecv) : 0
        m.offsetMs = vclock.isValid ? CMTimeGetSeconds(CMTimeSubtract(vclock, now)) * 1000 : 0
        m.stepTicks = stepTicks
        m.panelHz = panelHz

        statLock.lock()
        snap = m
        statLock.unlock()

        statRecv = 0
        statDecodeMs = 0
        statSince = t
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
            reanchor()
        }
        let dims = CMVideoFormatDescriptionGetDimensions(desc)
        let size = CGSize(width: Int(dims.width), height: Int(dims.height))
        DispatchQueue.main.async { [weak self] in
            self?.onVideoSize?(size)
        }
        return true
    }

    private func makeSampleBuffer(
        avcc: Data,
        desc: CMVideoFormatDescription,
        isKey: Bool,
        host: CMTime
    ) -> CMSampleBuffer? {
        var block: CMBlockBuffer?
        let allocStatus = CMBlockBufferCreateWithMemoryBlock(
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
        guard allocStatus == noErr, let bb = block else { return nil }
        let copyStatus = avcc.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: base, blockBuffer: bb, offsetIntoDestination: 0, dataLength: avcc.count
            )
        }
        guard copyStatus == noErr else { return nil }

        let (pts, duration) = nextPTS(host: host)
        var timing = CMSampleTimingInfo(
            duration: duration,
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
            // 只有首帧要 DisplayImmediately：让 layer 立刻起步，不等基准时间戳。
            // 后面的帧按 PTS 排队，否则每帧都插队，节奏会被压成「多快收多快播」。
            if !sentFirstFrame {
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
