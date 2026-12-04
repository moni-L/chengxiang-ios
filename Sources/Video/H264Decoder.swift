import Foundation
import AVFoundation
import CoreMedia
import VideoToolbox
import UIKit

/// H.264 解码与显示。
///
/// 用 AVSampleBufferDisplayLayer 而不是自己管 VTDecompressionSession：
/// 系统一层做完硬解 + 合成 + 渲染，且天然按时间戳丢帧，跟 PC 承象
/// 「最新帧覆盖式交付」的语义一致。我们要做的只有两件事：
///   1. 把 Annex-B（00 00 01 起始码）转成 AVCC（4 字节长度前缀）
///   2. 缓存 SPS/PPS，喂给 layer 让它能解出第一帧和换分辨率后的帧
final class H264Decoder {
    let displayLayer = AVSampleBufferDisplayLayer()

    /// 视频像素尺寸，触摸换算要用（letterbox 黑边不算进画面）。
    var onVideoSize: ((CGSize) -> Void)?
    var onLog: ((String) -> Void)?

    /// 每秒报一次：收到几条、因 layer 忙丢掉几条、真正入队几条、中途 flush 几次。
    /// 丢帧率高说明 iPad 这边解码/渲染跟不上，卡顿在接收端而不是发送端；
    /// flush 次数在涨说明解码器反复出错自愈，通常是丢过关键帧。
    var onStats: ((_ recv: Int, _ dropped: Int, _ enqueued: Int, _ flushed: Int, _ queueBusy: Bool) -> Void)?

    private var formatDesc: CMVideoFormatDescription?
    private var sps: Data?
    private var pps: Data?
    private var paramKey = ""
    private var sentFirstFrame = false
    private let queue = DispatchQueue(label: "cx.decode")
    private var dropped = 0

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
    func feed(_ payload: Data) {
        queue.async { [weak self] in
            self?.decode(payload)
        }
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
        }
    }

    private func decode(_ payload: Data) {
        statRecv += 1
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

        // layer 一旦解码出错（丢了参考帧、参数集换了）就会进 failed / requiresFlush 状态，
        // 而且**必须 flush 才能恢复**——不 flush 的话后面每一帧都进不去，画面永久定格。
        // 之前这里从不检查，所以只要丢过一次帧，就会一直卡到重连。
        if displayLayer.status == .failed || displayLayer.requiresFlushToResumeDecoding {
            displayLayer.flush()
            sentFirstFrame = false
            statFlush += 1
        }

        // 忙的时候怎么处理，关键帧和普通帧必须区别对待：
        //
        // * 关键帧（IDR）是整条参考链的起点，丢了它后面所有 P 帧都解不出来，
        //   只能等下下个 IDR。所以关键帧再忙也要收：先 flush 清掉积压，再塞进去。
        // * 普通帧（P）丢了只会缺一帧参考，下一个 IDR 就自愈了，直接丢掉更划算。
        //
        // 原来的写法是不分类型一律丢，等于主动制造「花屏 + 永久定格」。
        if !displayLayer.isReadyForMoreMediaData {
            if !isKey {
                dropped += 1
                statDrop += 1
                return
            }
            displayLayer.flush()
            sentFirstFrame = false
            statFlush += 1
        }
        guard let sample = makeSampleBuffer(avcc: avcc, desc: desc, isKey: isKey) else { return }
        displayLayer.enqueue(sample)
        statEnq += 1
    }

    /// 每秒把这一秒的收/丢/入队/flush 数报一次。`queueBusy` 是当前采样瞬间 layer 的状态，
    /// 用来区分「偶发丢一帧」和「持续跟不上」。
    private func reportStatsIfNeeded() {
        let now = Date()
        let elapsed = now.timeIntervalSince(statSince)
        guard elapsed >= 1.0 else { return }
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

        // PTS 必须用真实时钟。用自增计数器会把 1 秒的帧在几毫秒内放完，
        // 现象是画面闪一下就定格。host clock 保证 60fps 的节奏是真的 60fps。
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 60),
            presentationTimeStamp: now,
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
            // 后面的帧按真实 PTS 排队，否则每帧都插队，60fps 节奏会被压成「多快收多快播」。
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
