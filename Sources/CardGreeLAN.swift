/**
 * [INPUT]: USB 配对生成的本机密钥、实体网络接口、CardGree 控制许可。
 * [OUTPUT]: 共享串口绑定路径与配对密钥读取、局域网挑战应答和区分发送成功、发送前失败和回执未知，只有未发送时允许回退 USB。
 * [POS]: CardGree 的无线传输层，发现包不带控制命令，按请求随机数筛选回复。
 * [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
 */
import Foundation
import Darwin
import CryptoKit

enum CardGreeLAN {
    enum Receipt: Equatable {
        case sent(String)
        case failed(String)
        case unknown(String)
    }

    static let binding = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/VoiceDeck/cardgree.serial")
    static let keyFile = binding.deletingLastPathComponent().appendingPathComponent("cardgree.key")
    static let port = UInt16(41763).bigEndian

    static func broadcasts() -> [sockaddr_in] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return [] }
        defer { freeifaddrs(head) }
        var result = [sockaddr_in]()
        var item = head
        while let ptr = item {
            let entry = ptr.pointee
            item = entry.ifa_next
            guard String(cString: entry.ifa_name).hasPrefix("en"),
                  entry.ifa_flags & UInt32(IFF_UP | IFF_BROADCAST) == UInt32(IFF_UP | IFF_BROADCAST),
                  let addr = entry.ifa_dstaddr, addr.pointee.sa_family == AF_INET else { continue }
            var peer = UnsafeRawPointer(addr).load(as: sockaddr_in.self)
            peer.sin_port = port
            result.append(peer)
        }
        return result
    }

    static func pairingKey() -> SymmetricKey? {
        guard let hex = try? String(contentsOf: keyFile, encoding: .utf8), hex.utf8.count == 64 else { return nil }
        var data = Data()
        for offset in stride(from: 0, to: 64, by: 2) {
            guard let byte = UInt8(hex.dropFirst(offset).prefix(2), radix: 16) else { return nil }
            data.append(byte)
        }
        return SymmetricKey(data: data)
    }

    static func send(_ command: String, allowed: () -> Bool) -> Receipt? {
        guard let key = pairingKey() else { return nil }
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var flag: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &flag, 4) == 0 else { return nil }
        func sign(_ body: String) -> String {
            HMAC<SHA256>.authenticationCode(for: Data(body.utf8), using: key)
                .map { String(format: "%02x", $0) }.joined()
        }
        func writeTo(_ addr: sockaddr_in, _ body: String) -> Bool {
            var target = addr
            let bytes = Array((body + " " + sign(body)).utf8)
            return withUnsafePointer(to: &target) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, bytes, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == bytes.count
                }
            }
        }
        func readFrom(_ prefix: String, timeout: Double) -> (sockaddr_in, String)? {
            let end = ProcessInfo.processInfo.systemUptime + timeout
            var buf = [UInt8](repeating: 0, count: 192)
            var source = sockaddr_in()
            var watch = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            while ProcessInfo.processInfo.systemUptime < end {
                if poll(&watch, 1, 40) <= 0 { continue }
                var len = socklen_t(MemoryLayout<sockaddr_in>.size)
                let n = withUnsafeMutablePointer(to: &source) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        recvfrom(fd, &buf, 192, MSG_DONTWAIT, $0, &len)
                    }
                }
                guard n > 65, n < 192, source.sin_port == port,
                      let line = String(bytes: buf.prefix(n), encoding: .ascii), line.hasPrefix(prefix) else { continue }
                let body = String(line.dropLast(65))
                if line == body + " " + sign(body) { return (source, String(body.dropFirst(prefix.count))) }
            }
            return nil
        }
        let targets = broadcasts()
        guard !targets.isEmpty else { return nil }
        for _ in 0..<2 {
            let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            for dest in targets { _ = writeTo(dest, "Q " + id) }
            guard let (peer, token) = readFrom("A " + id + " ", timeout: 0.55),
                  token.count == 32, token.allSatisfy({ $0.isHexDigit }) else { continue }
            guard allowed() else { return .failed("控制许可已失效，未发送。") }
            let request = token + " " + command
            guard writeTo(peer, "C " + request) else { return nil }
            guard let (_, tail) = readFrom("R " + request, timeout: 1.6), tail.isEmpty else {
                return .unknown("无线遥控板未回执，未重复发送，请核对空调状态。")
            }
            return .sent(command == "PING" ? "PONG" : "已通过无线遥控板发出格力空调红外指令。")
        }
        return nil
    }
}
