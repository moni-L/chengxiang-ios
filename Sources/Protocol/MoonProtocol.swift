import Foundation

/// 承象线上协议。与 Android 端 ReceiverProtocol.kt、PC 端 chengxiang/protocol.py
/// 字节级一致，改任何一个数字都会连不上。
enum Moon {
    static let port: UInt16 = 8796
    static let audioPort: UInt16 = 8797
    static let proto = "MOONCAST/1"
    static let audioProto = "MOONAUDIO/1"
    static let headerLen = 5
    static let maxRecord = 4 * 1024 * 1024
    static let handshakeTimeout = 5.0

    static let typeVideo: UInt8 = 1
    static let typeHint: UInt8 = 2
    static let typeGesture: UInt8 = 3
    static let typeTouch: UInt8 = 4
    static let typeAudio: UInt8 = 5
    static let typeIME: UInt8 = 6
    static let typeText: UInt8 = 7
    static let typeKey: UInt8 = 8
    /// 诊断日志回传（iPad → 手机）。payload 是若干行 UTF-8 文本。
    ///
    /// 新增类型对老版本素象是安全的：它的读循环是 `when (record.type) { ... }`
    /// 且没有 else 分支，未知类型会被整条读掉再静默丢弃，连接不会断。
    static let typeLog: UInt8 = 9

    static let touchDown: UInt8 = 0
    static let touchMove: UInt8 = 1
    static let touchUp: UInt8 = 2
    static let keyDown: Int32 = 0
    static let keyUp: Int32 = 1

    /// 32 位大端，协议里所有整数都是这个字节序。
    static func be32(_ value: Int) -> [UInt8] {
        let v = UInt32(truncatingIfNeeded: value)
        return [
            UInt8((v >> 24) & 0xff), UInt8((v >> 16) & 0xff),
            UInt8((v >> 8) & 0xff), UInt8(v & 0xff),
        ]
    }

    /// type(1) | length(4, 大端) | payload
    static func record(kind: UInt8, payload: Data) -> Data {
        var out = Data()
        out.append(kind)
        out.append(contentsOf: be32(payload.count))
        out.append(payload)
        return out
    }

    /// phase(1) | count(1) | x(f32 大端) | y(f32 大端)，坐标归一化到 0..1
    static func touchPayload(phase: UInt8, x: Float, y: Float) -> Data {
        var out = Data()
        out.append(phase)
        out.append(1)
        var bits = min(max(x, 0), 1).bitPattern.bigEndian
        withUnsafeBytes(of: &bits) { out.append(contentsOf: $0) }
        bits = min(max(y, 0), 1).bitPattern.bigEndian
        withUnsafeBytes(of: &bits) { out.append(contentsOf: $0) }
        return out
    }

    /// keyCode(i32 大端) | action(i32 大端)
    static func keyPayload(code: Int32, action: Int32) -> Data {
        var out = Data()
        var b = code.bigEndian
        withUnsafeBytes(of: &b) { out.append(contentsOf: $0) }
        b = action.bigEndian
        withUnsafeBytes(of: &b) { out.append(contentsOf: $0) }
        return out
    }

    static func int32BE(_ bytes: [UInt8], at offset: Int) -> Int32 {
        guard bytes.count >= offset + 4 else { return 0 }
        let u = (UInt32(bytes[offset]) << 24) | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8) | UInt32(bytes[offset + 3])
        return Int32(bitPattern: u)
    }

    /// width(i32) height(i32) rotation(i32)
    static func parseHint(_ payload: Data) -> (Int32, Int32, Int32) {
        let b = [UInt8](payload)
        return (int32BE(b, at: 0), int32BE(b, at: 4), int32BE(b, at: 8))
    }

    /// sampleRate(i32) | channels(i32) | PCM16LE
    static func parseAudio(_ payload: Data) -> (Int32, Int32, Data)? {
        let b = [UInt8](payload)
        guard b.count > 8 else { return nil }
        let rate = int32BE(b, at: 0)
        let channels = int32BE(b, at: 4)
        guard rate > 0, channels > 0, channels <= 8 else { return nil }
        return (rate, channels, payload.dropFirst(8))
    }
}
