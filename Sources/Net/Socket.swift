import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// 一条 TCP 连接上的阻塞读写。所有方法都在各自的后台队列里调用。
final class Socket {
    let fd: Int32
    private(set) var closed = false

    init(fd: Int32) {
        self.fd = fd
        // iOS 上 SIGPIPE 会直接杀进程，对端断开时必须让 send 返回错误而不是信号。
        var yes: Int32 = 1
        withUnsafePointer(to: &yes) { p in
            _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, p, socklen_t(MemoryLayout<Int32>.size))
        }
    }

    deinit { close() }

    func close() {
        guard !closed else { return }
        closed = true
        _ = Darwin.close(fd)
    }

    func setRecvTimeout(_ seconds: Double) {
        var tv = timeval(
            tv_sec: Int(seconds),
            tv_usec: Int32(((seconds - Double(Int(seconds))) * 1_000_000).rounded())
        )
        withUnsafePointer(to: &tv) { p in
            _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, p, socklen_t(MemoryLayout<timeval>.size))
        }
    }

    /// 读满 n 字节；对端关闭或超时回 nil。
    func readExact(_ n: Int) -> Data? {
        var out = Data()
        out.reserveCapacity(n)
        var buf = [UInt8](repeating: 0, count: min(n, 64 * 1024))
        while out.count < n {
            let want = min(n - out.count, buf.count)
            let got = buf.withUnsafeMutableBytes { raw in
                recv(fd, raw.baseAddress, want, 0)
            }
            if got <= 0 { return nil }
            out.append(contentsOf: buf[0..<Int(got)])
        }
        return out
    }

    /// 读到 \n 为止。握手行后紧跟二进制帧，必须逐字节读，不能用带缓冲的读。
    func readLine(limit: Int = 256) -> String? {
        var buf = Data()
        while buf.count <= limit {
            guard let one = readExact(1), let byte = one.first else { return nil }
            if byte == 0x0a {
                return String(data: buf, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            buf.append(one)
        }
        return nil
    }

    func readRecord() -> (UInt8, Data)? {
        guard let header = readExact(Moon.headerLen) else { return nil }
        let kind = header[0]
        let length = Int(Moon.int32BE([UInt8](header), at: 1))
        guard length >= 0, length <= Moon.maxRecord else { return nil }
        if length == 0 { return (kind, Data()) }
        guard let payload = readExact(length) else { return nil }
        return (kind, payload)
    }

    @discardableResult
    func writeAll(_ data: Data) -> Bool {
        var offset = 0
        while offset < data.count {
            let remaining = data.count - offset
            let n = data.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return send(fd, base.advanced(by: offset), remaining, 0)
            }
            if n <= 0 { return false }
            offset += n
        }
        return true
    }

    @discardableResult
    func reply(_ line: String) -> Bool {
        writeAll(Data((line + "\n").utf8))
    }
}
