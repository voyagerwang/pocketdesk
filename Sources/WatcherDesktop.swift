/**
 * [INPUT]: WatcherLink 的已认证控制帧与 16 kHz PCM，依赖 AppKit、Speech 和辅助功能焦点。
 * [OUTPUT]: 应用预览与确认、原焦点听写或 DesktopVoice 小 E 任务，返回设备状态。
 * [POS]: 主线程独占一轮交互，断线、锁屏和取消均丢弃未确认内容。
 * [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
 */
import AppKit
import Speech
import AVFoundation

/// Watcher 交互的诊断日志，设备只回执四个字，根因要能在电脑上查到。
enum WatcherLog {
    private static let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/VoiceDeck/watcher.log")

    static func write(_ message: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: url)
        }
    }
}

final class WatcherDesktop {
    var status: (String) -> Void = { _ in }
    private let carousel = WatcherCarousel()
    private var turn: WatcherTurn?

    func handle(_ frame: Data) -> Bool {
        guard frame.count == 321 else { return false }
        WatcherLog.write("收到事件码 \(frame.first ?? 255)")
        switch frame.first {
        case 1, 2:
            guard turn == nil else { break }
            status(carousel.step(frame.first == 1 ? 1 : -1))
        case 3: status(carousel.confirm())
        case 4: cancel(); status("已取消")
        case 5, 6:
            guard turn == nil else { break }
            carousel.hide()
            let capture = WatcherTurn(assistant: frame.first == 6)
            turn = capture
            capture.finish = { [weak self, weak capture] message in
                guard let self, let capture, self.turn === capture else { return }
                self.cancel()
                self.status(message)
            }
            if capture.begin() { status(capture.assistant ? "小 E · 收音中" : "听写中") }
            else { cancel(); status("请检查本机识别权限或输入框") }
        case 7: turn?.append(frame.dropFirst())
        case 8: turn?.end()
        default: return false
        }
        return true
    }

    func cancel() {
        carousel.hide()
        turn?.cancel()
        turn = nil
    }
}

private final class WatcherTurn {
    let assistant: Bool
    var finish: (String) -> Void = { _ in }
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
    private let request = SFSpeechAudioBufferRecognitionRequest()
    private var task: SFSpeechRecognitionTask?
    private var target: AXUIElement?
    private var ending = false
    private let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: false)!

    init(assistant: Bool) { self.assistant = assistant }

    private func focus() -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let element = value as! AXUIElement
        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &role)
        guard role as? String != kAXSecureTextFieldSubrole else { return nil }
        return element
    }

    func begin() -> Bool {
        if !assistant {
            guard let field = focus() else { return false }
            target = field
        }
        if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
            SFSpeechRecognizer.requestAuthorization { _ in }
            return false
        }
        guard SFSpeechRecognizer.authorizationStatus() == .authorized,
              let recognizer, recognizer.isAvailable, recognizer.supportsOnDeviceRecognition else { return false }
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            DispatchQueue.main.async {
                guard let self, self.task != nil else { return }
                if let error {
                    // 识别失败的原因必须能看出来，否则设备只显示四个字无法定位。
                    let reason = (error as NSError).localizedDescription
                    WatcherLog.write("识别失败: \(reason)")
                    self.finish("识别失败")
                    return
                }
                guard let result, result.isFinal else { return }
                let text = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
                guard self.ending, !LockScreenInput.locked, !text.isEmpty else { self.finish("已取消"); return }
                if self.assistant {
                    do { try DesktopVoice.shared.submitWatcher(text); self.finish("小 E 已接收") }
                    catch { self.finish("小 E 未接收") }
                } else if let target = self.target, let current = self.focus(), CFEqual(target, current),
                          AXUIElementSetAttributeValue(target, kAXSelectedTextAttribute as CFString, text as CFString) == .success {
                    self.finish("已输入")
                } else { self.finish("焦点改变或不支持写入") }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 55) { [weak self] in self?.finish("收音超时") }
        return true
    }

    func append(_ data: Data) {
        guard !ending, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160),
              let dst = buffer.int16ChannelData?[0] else { return }
        buffer.frameLength = 160
        data.copyBytes(to: UnsafeMutableRawBufferPointer(start: dst, count: 320))
        request.append(buffer)
    }

    func end() {
        guard !ending else { return }
        ending = true
        request.endAudio()
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in self?.finish("识别超时") }
    }

    func cancel() { task?.cancel(); task = nil }
}
