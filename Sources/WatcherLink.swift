/**
 * [INPUT]: 私有 watcher.key、局域网 TCP 双端随机数及 AES-GCM 定长帧。
 * [OUTPUT]: 仅向主线程交付已配对 Watcher 的有序操作和 PCM，反向发送状态。
 * [POS]: 在设备与 WatcherDesktop 之间隔离连接代际，断线撤销整轮操作。
 * [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
 */
import Foundation
import CryptoKit
import Network

struct WatcherCipher {
    private let key: SymmetricKey
    private var incoming: UInt64 = 0
    private var outgoing: UInt64 = 0

    init(secret: Data, challenge: Data) {
        key = SymmetricKey(data: HMAC<SHA256>.authenticationCode(for: challenge, using: SymmetricKey(data: secret)))
    }

    private func nonce(_ direction: UInt8, _ counter: UInt64) throws -> AES.GCM.Nonce {
        try AES.GCM.Nonce(data: Data([direction,0,0,0]) + withUnsafeBytes(of: counter.bigEndian) { Data($0) })
    }

    mutating func open(_ frame: Data) throws -> Data {
        let box = try AES.GCM.SealedBox(nonce: nonce(1, incoming), ciphertext: frame.dropLast(16), tag: frame.suffix(16))
        let plain = try AES.GCM.open(box, using: key)
        incoming += 1
        return plain
    }

    mutating func seal(_ label: String) throws -> Data {
        var bytes = Data(label.utf8.prefix(63))
        while String(data: bytes, encoding: .utf8) == nil { bytes.removeLast() }
        bytes.count = 64
        let box = try AES.GCM.seal(bytes, using: key, nonce: nonce(2, outgoing))
        outgoing += 1
        return box.ciphertext + box.tag
    }
}

final class WatcherLink {
    private var listener: NWListener?
    private var clients = [ObjectIdentifier: WatcherPeer]()
    private weak var owner: WatcherPeer?
    private let desktop = WatcherDesktop()

    func start() {
        let path = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/VoiceDeck/watcher.key")
        guard let secret = try? Data(contentsOf: path), secret.count == 32,
              let service = try? NWListener(using: .tcp, on: 41765) else { return }
        listener = service
        service.newConnectionHandler = { [weak self] connection in
            guard let self, self.clients.count < 4 else { connection.cancel(); return }
            let peer = WatcherPeer(connection)
            self.clients[ObjectIdentifier(peer)] = peer
            peer.close = { [weak self, weak peer] in
                guard let self, let peer else { return }
                if self.owner === peer { self.desktop.cancel(); self.owner = nil }
                self.clients.removeValue(forKey: ObjectIdentifier(peer))
            }
            peer.receive = { [weak self, weak peer] frame in
                guard let self, let peer else { return false }
                if self.owner == nil, frame.first == 0 {
                    self.owner = peer
                    self.desktop.status = { [weak peer] in peer?.send($0) }
                }
                guard self.owner === peer else { return false }
                if frame.first == 0 { peer.send("PocketDesk"); return true }
                if LockScreenInput.locked { self.desktop.cancel(); peer.send("Locked"); return false }
                return self.desktop.handle(frame)
            }
            peer.start(secret)
        }
        service.start(queue: .main)
    }
}

private final class WatcherPeer {
    private let connection: NWConnection
    private var cipher: WatcherCipher?
    private var last = ProcessInfo.processInfo.systemUptime
    private var ended = false
    var receive: ((Data) -> Bool)?
    var close: (() -> Void)?

    init(_ connection: NWConnection) { self.connection = connection }

    func start(_ secret: Data) {
        connection.stateUpdateHandler = { [weak self] state in
            if case .failed = state { self?.stop() }
        }
        connection.start(queue: .main)
        check()
        let random = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        write(random)
        read(32) { peer, device in
            peer.cipher = WatcherCipher(secret: secret, challenge: random + device)
            peer.next()
        }
    }

    private func check() {
        guard !ended else { return }
        guard ProcessInfo.processInfo.systemUptime - last < 6 else { stop(); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.check() }
    }

    private func stop() {
        guard !ended else { return }
        ended = true
        connection.cancel()
        close?()
    }

    private func read(_ size: Int, _ action: @escaping (WatcherPeer, Data) -> Void) {
        connection.receive(minimumIncompleteLength: size, maximumLength: size) { [weak self] data, _, _, error in
            guard let self, !self.ended else { return }
            guard error == nil, let data, data.count == size else { self.stop(); return }
            action(self, data)
        }
    }

    private func next() {
        read(337) { peer, bytes in
            guard let frame = try? peer.cipher?.open(bytes), peer.receive?(frame) == true else {
                peer.stop(); return
            }
            peer.last = ProcessInfo.processInfo.systemUptime
            peer.next()
        }
    }

    func send(_ label: String) {
        guard let bytes = try? cipher?.seal(label) else { stop(); return }
        write(bytes)
    }

    private func write(_ data: Data) {
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            if error != nil { self?.stop() }
        })
    }
}
