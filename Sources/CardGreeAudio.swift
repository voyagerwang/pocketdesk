/**
 * [INPUT]: CardGreeLAN 配对密钥、板端签名挑战与加密 UDP 帧。
 * [OUTPUT]: 主线程输出验签、按来源隔离挑战节流、短期会话、序号并去重后的来源身份与 16 kHz 单声道样本，不落盘。
 * [POS]: DesktopVoice 独占的无线输入端，租约互不沿用，不修改系统音频设备。
 * [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
 */
import Foundation
import CryptoKit
import Darwin

final class CardGreeAudio {
    private var reader: DispatchSourceRead?
    private var sessions: [String: [(key: SymmetricKey, expiry: Double)]] = [:]
    private var streams: [String: (prefix: Data, last: UInt32)] = [:]
    private var lastQueries: [String: Double] = [:]
    private var now: Double { ProcessInfo.processInfo.systemUptime }

    func stop() {
        reader?.cancel()
        reader = nil
        sessions.removeAll()
        streams.removeAll()
        lastQueries.removeAll()
    }

    /// 样本必须和来源一起交付：协议层已经按 IP 隔离，调用方才能在唤醒后继续隔离整轮音频。
    func start(_ deliver: @escaping (String, [Float]) -> Void) {
        stop()
        guard let secret = CardGreeLAN.pairingKey() else { return }
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(41764).bigEndian
        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard result == 0 else { close(fd); return }
        let listener = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        listener.setCancelHandler { close(fd) }
        listener.setEventHandler { [weak self] in
            guard let self, self.reader?.handle == UInt(fd) else { return }
            var peer = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            var bytes = [UInt8](repeating: 0, count: 669)
            let n = withUnsafeMutablePointer(to: &peer) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(fd, &bytes, 669, MSG_DONTWAIT, $0, &len)
                }
            }
            guard peer.sin_port == CardGreeLAN.port else { return }
            let source = Self.source(peer)
            if n == 668, let samples = self.decode(Data(bytes.prefix(n)), source: source) {
                deliver(source, samples)
            }
            if n == 99, let query = String(bytes: bytes.prefix(n), encoding: .ascii),
               let reply = self.answer(query, secret: secret, source: source) {
                _ = withUnsafePointer(to: &peer) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(fd, reply, reply.count, 0, $0, len)
                    }
                }
            }
        }
        reader = listener
        listener.resume()
    }

    func answer(_ query: String, secret: SymmetricKey, source: String = "test") -> [UInt8]? {
        func mac(_ text: String) -> Data {
            Data(HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: secret))
        }
        func hex(_ text: String) -> String { mac(text).map { String(format: "%02x", $0) }.joined() }
        let body = String(query.prefix(34))
        let lastQuery = lastQueries[source] ?? -Double.infinity
        guard now - lastQuery > 0.5, body.hasPrefix("M "), query == body + " " + hex(body) else { return nil }
        lastQueries[source] = now
        let id = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let current = sessions[source] ?? []
        sessions[source] = [(SymmetricKey(data: mac("K " + id)), now + 5.1)] + current.prefix(2)
        let reply = "V " + body.dropFirst(2) + " " + id
        return Array((reply + " " + hex(reply)).utf8)
    }

    /// 同一配对密钥可能来自多块板端：每块设备各守自己的挑战节流、会话、流前缀和序号，交错包不能互相挤掉。
    func decode(_ packet: Data, source: String = "test") -> [Float]? {
        guard packet.count == 668, let box = try? AES.GCM.SealedBox(combined: packet) else { return nil }
        let sequence = packet[8..<12].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        let prefix = packet.prefix(8)
        let stream = streams[source] ?? (Data(), 0)
        guard stream.prefix != prefix || sequence > stream.last else { return nil }
        let candidates = sessions[source] ?? []
        for (index, session) in candidates.enumerated() where session.expiry > now {
            guard let data = try? AES.GCM.open(box, using: session.key) else { continue }
            sessions[source] = Array(candidates.prefix(index + 1))
            streams[source] = (prefix, sequence)
            return data.withUnsafeBytes { raw in
                raw.bindMemory(to: Int16.self).map { Float(Int16(littleEndian: $0)) / 32768 }
            }
        }
        return nil
    }

    private static func source(_ peer: sockaddr_in) -> String {
        var address = peer.sin_addr
        var bytes = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &address, &bytes, socklen_t(INET_ADDRSTRLEN)) != nil else { return "unknown" }
        return String(cString: bytes)
    }
}
