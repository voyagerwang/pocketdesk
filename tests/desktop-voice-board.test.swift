/**
 * [INPUT]: CardGreeAudio 与临时密钥生成的模拟设备帧。
 * [OUTPUT]: 校验伪造挑战、篡改、重放、停用、声幅转换与多来源交错会话和序号隔离。
 * [POS]: 无线收音协议回归，无需设备、真实密钥或录音。
 * [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
 */
import Foundation
import CryptoKit

@main struct BoardTest {
    static func main() throws {
        let mic = CardGreeAudio()
        let key = SymmetricKey(size: .bits256)
        func sign(_ text: String) -> Data {
            Data(HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: key))
        }
        let query = "M " + String(repeating: "1", count: 32)
        let mac = sign(query).map { String(format: "%02x", $0) }.joined()
        precondition(mic.answer(query + " " + String(repeating: "0", count: 64), secret: key) == nil)
        let reply = mic.answer(query + " " + mac, secret: key)!
        let id = String(decoding: reply, as: UTF8.self).split(separator: " ")[2]
        let session = SymmetricKey(data: sign("K " + id))
        let nonce = try AES.GCM.Nonce(data: Data(repeating: 1, count: 12))
        var bytes = Data(repeating: 0, count: 640)
        bytes[1] = 64
        let packet = try AES.GCM.seal(bytes, using: session, nonce: nonce).combined!
        var fake = packet
        fake[16] ^= 1
        precondition(mic.decode(fake) == nil)
        let samples = mic.decode(packet)!
        precondition(samples.count == 320 && samples[0] == 0.5)
        precondition(mic.decode(packet) == nil)
        // 两块已配对板端各有自己的挑战节流、会话、流前缀和序号；另一块重新编号不能被当前流拒绝。
        let secondQuery = "M " + String(repeating: "2", count: 32)
        let secondMac = sign(secondQuery).map { String(format: "%02x", $0) }.joined()
        let secondReply = mic.answer(secondQuery + " " + secondMac, secret: key, source: "second-board")!
        let secondID = String(decoding: secondReply, as: UTF8.self).split(separator: " ")[2]
        let secondSession = SymmetricKey(data: sign("K " + secondID))
        let other = try AES.GCM.seal(bytes, using: secondSession, nonce: AES.GCM.Nonce(data: Data(repeating: 2, count: 12))).combined!
        precondition(mic.decode(other, source: "second-board")?.count == 320, "另一来源的独立序号不被当前流挤掉")
        precondition(mic.decode(other, source: "second-board") == nil, "另一来源仍拒绝重放")
        // 另一来源再次挑战不能淘汰当前来源尚未过期的会话；两边也各自遵守挑战节流。
        precondition(mic.answer(secondQuery + " " + secondMac, secret: key, source: "second-board") == nil,
                     "同一来源的挑战节流仍然生效")
        let firstAgain = try AES.GCM.seal(bytes, using: session, nonce: AES.GCM.Nonce(data: Data(repeating: 4, count: 12))).combined!
        precondition(mic.decode(firstAgain, source: "test")?.count == 320, "第二来源建会话不淘汰第一来源")
        mic.stop()
        precondition(mic.decode(packet) == nil)
    }
}
