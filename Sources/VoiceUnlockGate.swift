/**
 * [INPUT]: UnlockCoordinator 的配对、撤销代际和会话事实，来自锁屏语音执行器的单次续跑闭包。
 * [OUTPUT]: 等待一条桌面任务；已验签且确已解锁的手机可审阅原句，再凭短效票据选择继续或放弃。
 * [POS]: SpriteDesk 与 UnlockNativeHTTP 之间的内存交接点，不接触密码，不重提任务，不从普通解锁推断同意。
 * [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
 */
import Foundation

final class VoiceUnlockGate {
    private struct Pending {
        let id = UUID()
        let task: String
        let text: String
        let user: Int64
        let lockEpoch: UInt64
        let authEpoch: UInt64
        let deadline: Date
        let finish: (Bool) -> Void
        var challenges = Set<String>()
        var offer: Offer?
    }
    private struct Offer {
        let ticket = UUID().uuidString
        let phone: String
        let epoch: UInt64
    }
    private struct Grant {
        let user: Int64
        let authEpoch: UInt64
        let offer: Offer
        let deadline: Date
    }
    private let coordinator: UnlockCoordinator
    private let state: LockStateProviding
    private let readState: () -> String
    private let now: () -> Date
    private let mutex = NSLock()
    private var pending: Pending?
    private var grants: [String: Grant] = [:]
    private static let waitSeconds: TimeInterval = 90
    private static let taskSeconds: TimeInterval = 180

    init(coordinator: UnlockCoordinator, readState: @escaping () -> String = LockStateMonitor.readState,
         now: @escaping () -> Date = Date.init) {
        self.coordinator = coordinator
        state = coordinator.lockState
        self.readState = readState
        self.now = now
    }

    func wait(task: String, text: String, finish: @escaping (Bool) -> Void) -> Bool {
        guard !text.isEmpty, text.utf8.count <= 4096, coordinator.readiness(native: true) == nil,
              coordinator.credentials.credentials.contains(where: { $0.confirmed && $0.transport == "native-v1" }),
              let user = state.sessionUserID, readState() == "locked" else { return false }
        let request = Pending(task: task, text: text, user: user, lockEpoch: state.epoch,
                              authEpoch: coordinator.currentAuthorizationEpoch(),
                              deadline: now().addingTimeInterval(Self.waitSeconds), finish: finish)
        mutex.lock()
        guard pending == nil, grants[task] == nil else { mutex.unlock(); return false }
        pending = request
        mutex.unlock()
        let id = request.id
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.waitSeconds) { [weak self] in
            self?.expire(id)
        }
        return true
    }

    private func expire(_ id: UUID) {
        mutex.lock()
        guard let request = pending, request.id == id else { mutex.unlock(); return }
        pending = nil
        mutex.unlock()
        request.finish(false)
    }

    // 只关联等待开始后签发的挑战，状态查询、挑战本身都不返回语音内容。
    func bind(challenge: String) {
        mutex.lock(); defer { mutex.unlock() }
        guard let p = pending, p.offer == nil, p.deadline > now(), p.lockEpoch == state.epoch,
              p.authEpoch == coordinator.currentAuthorizationEpoch(), p.user == state.sessionUserID,
              p.challenges.count < 64 else { return }
        pending?.challenges.insert(challenge)
    }

    // 仅由验签成功且解锁已核实的原生回执调用。旧版只能解锁，绝不默认继续。
    func unlocked(challenge: String, phone: String) -> [String: String]? {
        mutex.lock()
        guard let p = pending, p.offer == nil else { mutex.unlock(); return nil }
        guard p.challenges.contains(challenge), p.deadline > now(),
              p.authEpoch == coordinator.currentAuthorizationEpoch(), p.user == state.sessionUserID,
              readState() == "unlocked" else {
            mutex.unlock(); expire(p.id); return nil
        }
        let offer = Offer(phone: phone, epoch: state.epoch)
        pending?.offer = offer
        mutex.unlock()
        return ["text": p.text, "ticket": offer.ticket]
    }

    func decide(phone: String, ticket: String, resume: Bool) -> Bool {
        mutex.lock()
        guard let p = pending, let offer = p.offer, offer.phone == phone, offer.ticket == ticket else {
            mutex.unlock(); return false
        }
        pending = nil
        let grant = Grant(user: p.user, authEpoch: p.authEpoch, offer: offer,
                          deadline: now().addingTimeInterval(Self.taskSeconds))
        let valid = p.deadline > now() && isValid(grant)
        if valid && resume { grants[p.task] = grant }
        mutex.unlock()
        // 不持锁回调。执行器会再次核对原任务、控制许可和同一次解锁。
        p.finish(valid && resume)
        return valid
    }

    private func isValid(_ grant: Grant) -> Bool {
        grant.deadline > now() && grant.user == state.sessionUserID &&
        grant.authEpoch == coordinator.currentAuthorizationEpoch() &&
        coordinator.credentials.enabled && coordinator.credentials.credential(id: grant.offer.phone)?.confirmed == true &&
        readState() == "unlocked" && grant.offer.epoch == state.epoch
    }

    // nil 表示从未获准，false 表示获准后失效，两者都不可用于桌面工具。
    func authorization(_ task: String) -> Bool? {
        mutex.lock(); defer { mutex.unlock() }
        return grants[task].map(isValid)
    }

    func retire(_ task: String) {
        mutex.lock(); defer { mutex.unlock() }
        grants[task] = nil
    }
}
