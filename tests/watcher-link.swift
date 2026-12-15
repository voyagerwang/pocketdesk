/**
 * [INPUT]: WatcherLink.swift 和独立生成的设备方向密文。
 * [OUTPUT]: 验证原始帧、错误密钥、篡改、重放、反向状态及 UTF-8 边界。
 * [POS]: 无设备、无监听、无桌面副作用的协议回归。
 * [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
 */
import Foundation
import CryptoKit

enum LockScreenInput { static let locked = false }
final class WatcherDesktop {
    var status: (String) -> Void = { _ in }
    func cancel() {}
    func handle(_ frame: Data) -> Bool { false }
}

@main
enum WatcherTest {
    static func main() throws {
        let secret = Data(0..<32), challenge = Data(0..<64)
        let key = SymmetricKey(data: HMAC<SHA256>.authenticationCode(for: challenge, using: SymmetricKey(data: secret)))
        let plain = Data([7]) + Data(repeating: 88, count: 320)
        let nonce = try AES.GCM.Nonce(data: Data([1]) + Data(count: 11))
        let sealed = try AES.GCM.seal(plain, using: key, nonce: nonce)
        let frame = sealed.ciphertext + sealed.tag
        var cipher = WatcherCipher(secret: secret, challenge: challenge)
        var wrong = WatcherCipher(secret: Data(count: 32), challenge: challenge)
        precondition((try? wrong.open(frame)) == nil)
        var corrupted = frame
        corrupted[corrupted.startIndex + 10] ^= 1
        precondition((try? cipher.open(corrupted)) == nil)
        precondition((try? cipher.open(frame)) == plain)
        precondition((try? cipher.open(frame)) == nil)
        let response = try cipher.seal("E" + String(repeating: "好", count: 25))
        precondition(response.count == 80)
        let reverse = try AES.GCM.Nonce(data: Data([2]) + Data(count: 11))
        let box = try AES.GCM.SealedBox(nonce: reverse, ciphertext: response.prefix(64), tag: response.suffix(16))
        let label = try AES.GCM.open(box, using: key)
        precondition(String(data: label.prefix(while: { $0 != 0 }), encoding: .utf8) == "E" + String(repeating: "好", count: 20))
        print("Watcher crypto OK")
    }
}
