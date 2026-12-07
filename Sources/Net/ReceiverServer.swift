import Foundation
#if canImport(Darwin)
import Darwin
#endif

protocol ReceiverEvents: AnyObject {
    func onLog(_ text: String)
    func onSession(_ session: Session?)
    func onVideo(_ payload: Data)
    func onHint(_ width: Int32, _ height: Int32, _ rotation: Int32)
    func onAudio(_ rate: Int32, _ channels: Int32, _ pcm: Data)
}

/// 一条已握手的主连接。
final class Session {
    let socket: Socket
    let token: String
    let peer: String
    private let lock = NSLock()
    private var isClosed = false

    init(socket: Socket, token: String, peer: String) {
        self.socket = socket
        self.token = token
        self.peer = peer
    }

    var closed: Bool { lock.lock(); defer { lock.unlock() }; return isClosed }

    func send(kind: UInt8, payload: Data) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !isClosed else { return false }
        return socket.writeAll(Moon.record(kind: kind, payload: payload))
    }

    func close() {
        lock.lock()
        guard !isClosed else { lock.unlock(); return }
        isClosed = true
        lock.unlock()
        socket.close()
    }
}

/// 屏幕规格：iPad 的物理像素 + xdpi。让投屏端据此建虚拟屏。
struct ScreenSpec {
    let width: Int
    let height: Int
    let xdpi: Int
    let densityDpi: Int
    let rotation: Int32

    var summary: String { "\(width)×\(height) · \(densityDpi)dpi" }
}

final class ReceiverServer {
    weak var events: ReceiverEvents?
    private let pinProvider: () -> String
    private let specProvider: () -> ScreenSpec

    private var mainSocket: Socket?
    private var audioSocket: Socket?
    private var running = false
    private var session: Session?
    private let lock = NSLock()
    private var failures: [String: [Date]] = [:]
    private let failLimit = 5
    private let failWindow: TimeInterval = 30

    init(pinProvider: @escaping () -> String, specProvider: @escaping () -> ScreenSpec) {
        self.pinProvider = pinProvider
        self.specProvider = specProvider
    }

    var address: String {
        let ip = ReceiverServer.localIP() ?? "127.0.0.1"
        return "\(ip):\(Moon.port)"
    }

    var current: Session? { lock.lock(); defer { lock.unlock() }; return session }

    /// 监听是否还活着。给 AppModel 的看门狗用：切后台回来、端口被抢之后
    /// 界面看着正常但没人 accept，只有这个值能看出来。
    var isRunning: Bool { running }

    // MARK: - 生命周期

    func start() {
        guard !running else { return }
        do {
            mainSocket = try ReceiverServer.bind(Moon.port)
            audioSocket = try ReceiverServer.bind(Moon.audioPort)
            running = true
            events?.onLog("监听 \(Moon.port) / 音频 \(Moon.audioPort)")

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.acceptLoop(self?.mainSocket) { conn, addr in self?.serve(conn, addr) }
            }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.acceptLoop(self?.audioSocket) { conn, addr in self?.serveAudio(conn, addr) }
            }
        } catch {
            // 主端口绑上了、音频端口没绑上时不能留半条命：主连接会 accept 不了，
            // 表现为「端口开着但永远没人应答」。整个收掉，让看门狗下一轮重试。
            mainSocket?.close()
            mainSocket = nil
            audioSocket?.close()
            audioSocket = nil
            running = false
            events?.onLog("监听失败：\(error.localizedDescription)")
        }
    }

    func stop() {
        running = false
        mainSocket?.close()
        audioSocket?.close()
        mainSocket = nil
        audioSocket = nil
        dropSession()
    }

    private static func bind(_ port: UInt16) throws -> Socket {
        let fd = socket(AF_INET, Int32(SOCK_STREAM), 0)
        guard fd >= 0 else { throw NSError(domain: "socket", code: Int(errno)) }

        var yes: Int32 = 1
        withUnsafePointer(to: &yes) { p in
            _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, p, socklen_t(MemoryLayout<Int32>.size))
        }

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = INADDR_ANY
        let ok = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sp in
                Darwin.bind(fd, sp, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard ok == 0 else {
            let e = errno
            Darwin.close(fd)
            throw NSError(domain: "bind", code: Int(e))
        }
        guard listen(fd, 4) == 0 else {
            let e = errno
            Darwin.close(fd)
            throw NSError(domain: "listen", code: Int(e))
        }
        return Socket(fd: fd)
    }

    private func acceptLoop(_ server: Socket?, _ handler: @escaping (Socket, String) -> Void) {
        guard let server = server else { return }
        while running && !server.closed {
            let client = accept4wrapper(server.fd)
            if client < 0 {
                if !running { return }
                continue
            }
            let sock = Socket(fd: client)
            let ip = ReceiverServer.peerIP(client)
            DispatchQueue.global(qos: .userInitiated).async { handler(sock, ip) }
        }
    }

    private func accept4wrapper(_ fd: Int32) -> Int32 {
        var addr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        return withUnsafeMutablePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sp in
                accept(fd, sp, &len)
            }
        }
    }

    private static func peerIP(_ fd: Int32) -> String {
        var addr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sp in
                getpeername(fd, sp, &len)
            }
        }
        guard ok == 0 else { return "?" }
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        inet_ntop(AF_INET, &addr.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN))
        return String(cString: buf)
    }

    // MARK: - 主连接

    private func tooManyFailures(_ ip: String) -> Bool {
        let now = Date()
        lock.lock()
        let recent = (failures[ip] ?? []).filter { now.timeIntervalSince($0) < failWindow }
        failures[ip] = recent
        let blocked = recent.count >= failLimit
        lock.unlock()
        return blocked
    }

    private func noteFailure(_ ip: String) {
        lock.lock()
        var list = failures[ip] ?? []
        list.append(Date())
        failures[ip] = list
        lock.unlock()
    }

    private func clearFailures(_ ip: String) {
        lock.lock()
        failures.removeValue(forKey: ip)
        lock.unlock()
    }

    private func serve(_ conn: Socket, _ ip: String) {
        defer { conn.close() }
        conn.setRecvTimeout(Moon.handshakeTimeout)
        guard let line = conn.readLine() else { return }
        guard line.hasPrefix(Moon.proto + " ") else {
            conn.reply("ERR protocol")
            return
        }
        if tooManyFailures(ip) {
            conn.reply("ERR locked")
            events?.onLog("\(ip) 密码错误次数过多，已拒绝")
            return
        }
        let supplied = String(line.dropFirst(Moon.proto.count + 1)).trimmingCharacters(in: .whitespaces)
        guard supplied == pinProvider() else {
            noteFailure(ip)
            conn.reply("ERR bad-pin")
            events?.onLog("\(ip) 密码错误")
            return
        }
        clearFailures(ip)

        let spec = specProvider()
        let token = String(format: "%016llx", UInt64.random(in: 0...UInt64.max))
        conn.reply("OK \(token) \(spec.width) \(spec.height) \(spec.xdpi) \(spec.densityDpi)")
        conn.setRecvTimeout(0)

        let s = Session(socket: conn, token: token, peer: ip)
        swapSession(s)
        s.send(kind: Moon.typeHint, payload: hintData(spec))
        events?.onLog("\(ip) 已连接 · \(spec.summary)")

        while running && !s.closed {
            guard let record = conn.readRecord() else { break }
            switch record.0 {
            case Moon.typeVideo:
                events?.onVideo(record.1)
            case Moon.typeAudio:
                if let parsed = Moon.parseAudio(record.1) {
                    events?.onAudio(parsed.0, parsed.1, parsed.2)
                }
            case Moon.typeHint:
                let h = Moon.parseHint(record.1)
                if h.0 > 0 && h.1 > 0 { events?.onHint(h.0, h.1, h.2) }
            default:
                break  // GESTURE / IME / TEXT：iPad 用触摸与虚拟键回传，不消费
            }
        }
        s.close()
        lock.lock()
        if session === s {
            session = nil
            lock.unlock()
            events?.onSession(nil)
            events?.onLog("投屏端已断开")
        } else {
            lock.unlock()
        }
    }

    private func hintData(_ spec: ScreenSpec) -> Data {
        var out = Data()
        out.append(contentsOf: Moon.be32(Int(spec.width)))
        out.append(contentsOf: Moon.be32(Int(spec.height)))
        out.append(contentsOf: Moon.be32(Int(spec.rotation)))
        return out
    }

    // MARK: - 音频连接

    private func serveAudio(_ conn: Socket, _ ip: String) {
        defer { conn.close() }
        conn.setRecvTimeout(Moon.handshakeTimeout)
        guard let line = conn.readLine() else { return }
        let expected = "\(Moon.audioProto) \(current?.token ?? "")"
        guard line == expected else {
            conn.reply("ERR unauthorized")
            return
        }
        conn.reply("OK")
        conn.setRecvTimeout(0)

        let bound = current
        while running && !conn.closed {
            guard let record = conn.readRecord() else { break }
            guard record.0 == Moon.typeAudio else { continue }
            if let s = bound, s.closed { break }
            if let parsed = Moon.parseAudio(record.1) {
                events?.onAudio(parsed.0, parsed.1, parsed.2)
            }
        }
    }

    // MARK: - 反向通道

    func sendTouch(phase: UInt8, x: Float, y: Float) {
        current?.send(kind: Moon.typeTouch, payload: Moon.touchPayload(phase: phase, x: x, y: y))
    }

    func sendKey(code: Int32) {
        let s = current
        s?.send(kind: Moon.typeKey, payload: Moon.keyPayload(code: code, action: Moon.keyDown))
        s?.send(kind: Moon.typeKey, payload: Moon.keyPayload(code: code, action: Moon.keyUp))
    }

    /// 诊断日志回传。走新增的 `TYPE_LOG`，老版本素象会整条读掉再静默丢弃，不会断连。
    /// 返回是否真的写进了 socket —— 失败说明这一批没送出去，DiagLog 会留着下轮再试。
    @discardableResult
    func sendLog(_ text: String) -> Bool {
        guard let s = current, !s.closed else { return false }
        let data = Data(text.utf8)
        guard data.count <= 8 * 1024 else { return false }
        return s.send(kind: Moon.typeLog, payload: data)
    }

    private func swapSession(_ s: Session) {
        lock.lock()
        let old = session
        session = s
        lock.unlock()
        old?.close()
        events?.onSession(s)
    }

    private func dropSession() {
        lock.lock()
        let old = session
        session = nil
        lock.unlock()
        old?.close()
        events?.onSession(nil)
    }

    // MARK: - 工具

    static func localIP() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let p = cursor {
            defer { cursor = p.pointee.ifa_next }
            let flags = Int32(p.pointee.ifa_flags)
            let family = p.pointee.ifa_addr.pointee.sa_family
            let up = (flags & (IFF_UP | IFF_RUNNING | IFF_LOOPBACK)) == (IFF_UP | IFF_RUNNING)
            guard up, family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let ok = getnameinfo(
                p.pointee.ifa_addr,
                socklen_t(p.pointee.ifa_addr.pointee.sa_len),
                &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST
            )
            guard ok == 0 else { continue }
            let ip = String(cString: host)
            if !ip.hasPrefix("127.") { return ip }
        }
        return nil
    }
}
