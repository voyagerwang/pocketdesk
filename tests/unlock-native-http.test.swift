/**
 * [INPUT]: 原生 HTTP 适配层与内存钥匙串/锁屏替身；不监听端口。
 * [OUTPUT]: TLS 强制、独立凭据、注册/确认、语音续办票据与撤销、限流和请求尺寸边界回归。
 * [POS]: tests 原生路由隔离测试，拒绝路径不得执行输入。
 * [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
 */
import Foundation
import CryptoKit
// 仅给邀请生成函数提供无副作用依赖；路由测试不读取任何生产目录。
enum Util { static func primaryLANAddress() -> String? { nil } }
enum SecureTransport { static let port: UInt16 = 46487; static let directory = URL(fileURLWithPath: "/does-not-exist") }
final class TestLock: LockStateProviding { var state = "locked"; var epoch: UInt64 = 1; var sessionUserID: Int64? = 501 }
final class MockInput: UnlockInputExecuting {
    let lock: TestLock
    init(_ lock: TestLock) { self.lock = lock }
    func prepare(session: String) -> [String: Any] { ["challenge": "mock"] }
    func submit(password: String, id: String, session: String, authorized: @escaping () -> Bool, completion: @escaping ([String: Any]) -> Void) {
        precondition(authorized())
        lock.state = "unlocked"; lock.epoch += 1
        completion(["sent": true])
    }
}
@main enum TestNativeHTTP {
    static func main() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = UnlockCredentialStore(secrets: MemorySecretStore(), state: UnlockStateFile(directory: directory))
        let lock = TestLock()
        let coordinator = UnlockCoordinator(credentials: store, configProvider: { nil }, lockState: lock, executor: MockInput(lock))
        let service = UnlockNativeHTTP(coordinator: coordinator)
        var failures = 0
        func check(_ value: Bool, _ label: String) { print("\(value ? "PASS" : "FAIL") \(label)"); if !value { failures += 1 } }
        func request(_ path: String, _ body: [String: Any] = [:], secure: Bool = true) throws -> [String: Any] {
            let done = DispatchSemaphore(value: 0); var result: [String: Any] = [:]
            service.handle(path: "/api/native-unlock/" + path, body: try JSONSerialization.data(withJSONObject: body), secure: secure, connected: { true }) { result = $0; done.signal() }
            guard done.wait(timeout: .now() + 3) == .success else { fatalError("HTTP handler stalled") }
            return result
        }
        check(try request("status", secure: false)["error"] as? String == "https-required", "no HTTP fallback")
        check(try request("status")["error"] as? String == "disabled", "disabled refuses requests")
        store.enabled = true; try store.savePassword("mock")
        check(try request("status", ["credentialId": "ordinary-web-token"])["error"] as? String == "unauthorized", "ordinary web token is not native identity")
        let offer = coordinator.beginPairing(native: true), phone = P256.Signing.PrivateKey()
        let pair = offer["pairId"] as! String, challenge = offer["challenge"] as! String
        let point = Base64URL.encode(phone.publicKey.x963Representation)
        let proof = try phone.signature(for: UnlockCoordinator.nativeMessage(action: "pair", request: pair, challenge: challenge, credential: point)).derRepresentation
        let registered = try request("register", ["pairId": pair, "publicKey": point, "signature": Base64URL.encode(proof)])
        let id = registered["credentialId"] as! String
        check(try request("status", ["credentialId": id])["confirmed"] as? Bool == false, "status reports awaiting local confirmation")
        check(try request("challenge", ["credentialId": id])["error"] as? String == "not-confirmed", "unconfirmed device cannot request unlock")
        check(coordinator.confirmPairing(pairId: pair), "native panel confirms registration")
        check(try request("status", ["credentialId": id])["confirmed"] as? Bool == true, "confirmed state restored on reconnect")
        check(try request("challenge", ["credentialId": id])["challenge"] != nil, "native challenge without relay config")
        // ---- 原生验签、模拟会话翻面、手机决定和任务授权串在一起 ----
        var now = Date()
        let gate = VoiceUnlockGate(coordinator: coordinator, readState: { lock.state }, now: { now })
        service.voiceGate = gate
        var decisions: [Bool] = []
        func begin() {
            lock.state = "locked"; lock.epoch += 1
            check(gate.wait(task: "t1", text: "打开日历") { decisions.append($0) }, "start waiting")
            check(!gate.wait(task: "t2", text: "other") { _ in fatalError() }, "concurrent task cannot replace request")
        }
        func unlock(review: Bool) throws -> [String: Any] {
            let issued = try request("challenge", ["credentialId": id, "reviewVoice": review])
            check(issued["voiceReview"] == nil, "challenge does not disclose task")
            let rid = issued["requestId"] as! String
            let signed = try phone.signature(for: UnlockCoordinator.nativeMessage(action: "unlock", request: rid,
                challenge: issued["challenge"] as! String, credential: id)).derRepresentation
            return try request("assert", ["credentialId": id, "requestId": rid, "signature": Base64URL.encode(signed)])
        }
        func ticket() throws -> String {
            let response = try unlock(review: true)
            let preview = response["voiceReview"] as? [String: String]
            check(preview?["text"] == "打开日历" && response["outcome"] as? String == "unlocked", "only authenticated phone sees text")
            return preview!["ticket"]!
        }
        func decide(_ token: String, _ choice: String = "continue") throws -> Bool {
            try request("voice-decision", ["credentialId": id, "ticket": token, "decision": choice])["accepted"] as? Bool == true
        }
        begin()
        check(try unlock(review: false)["voiceReview"] == nil && decisions == [false], "legacy unlock never resumes")
        begin()
        let token = try ticket()
        check(decisions == [false] && gate.authorization("t1") == nil, "unlock alone grants nothing")
        check(!gate.decide(phone: "other", ticket: token, resume: true), "different phone refused")
        check(try !decide("forged"), "wrong token refused")
        check(try decide(token) && decisions == [false,true], "explicit choice resumes exactly once")
        check(gate.authorization("t1") == true && gate.authorization("t2") == nil, "grant limited to one task")
        check(try !decide(token) && decisions.count == 2, "replay rejected")
        lock.epoch += 1
        check(gate.authorization("t1") == false, "new lock cycle revokes grant")
        gate.retire("t1")
        begin()
        check(try decide(ticket(), "cancel") && decisions.last == false, "only unlock refuses execution")
        begin()
        let expired = try ticket()
        now.addTimeInterval(91)
        check(try !decide(expired) && decisions.last == false, "expired request fails closed")
        begin()
        let relocked = try ticket()
        lock.state = "locked"; lock.epoch += 1
        check(try !decide(relocked) && decisions.last == false, "relock before confirm refuses")
        begin()
        let revoked = try ticket()
        coordinator.cancelAuthorization()
        check(try !decide(revoked) && decisions.last == false, "authorization invalidation stops task")
        coordinator.revokeCredential(id: id)
        check(try request("status", ["credentialId": id])["error"] as? String == "unauthorized", "revocation invalidates bearer immediately")
        for _ in 0..<120 { _ = try request("status") }
        check(try request("status")["error"] as? String == "rate-limited", "requests bounded per minute")
        exit(failures == 0 ? 0 : 1)
    }
}
