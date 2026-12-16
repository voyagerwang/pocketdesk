/**
 * [INPUT]: WatcherLink 的已认证控制帧与 16 kHz PCM，依赖 InputFocus、InputExecutor 和 DesktopVoice 的本机识别互斥。
 * [OUTPUT]: 应用预览与确认、原焦点听写或 DesktopVoice 小 E 任务，返回设备状态。
 * [POS]: 按下后只在内存缓冲，确认结束才送 Speech，主线程独占一轮交互，断线、锁屏和取消均丢弃未确认内容。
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
        if frame.first != 7 { WatcherLog.write("收到事件码 \(frame.first ?? 255)") }
        switch frame.first {
        case 1, 2:
            guard turn == nil else { break }
            status(carousel.step(frame.first == 1 ? 1 : -1))
        case 3: status(carousel.confirm())
        case 4: cancel(); status("已取消")
        case 5, 6:
            guard turn == nil else { status("上一轮识别中"); break }
            carousel.hide()
            let capture = WatcherTurn(assistant: frame.first == 6)
            turn = capture
            capture.finish = { [weak self, weak capture] message in
                guard let self, let capture, self.turn === capture else { return }
                self.cancel()
                self.status(message)
            }
            if let message = capture.begin() { capture.finish(message) }
            else { status(capture.assistant ? "小 E · 收音中" : "听写中") }
        case 7: turn?.append(frame.dropFirst())
        case 8: if let turn { status("识别中"); turn.end() }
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
    private var audio = Data()
    private var acquired = false
    private var pid: pid_t = 0

    init(assistant: Bool) { self.assistant = assistant }

    private func focus() -> AXUIElement? {
        guard pid > 0, InputFocus.focusedApplicationPID() == pid,
              let field = InputFocus.focusedElement(pid: pid) else { return nil }
        var subrole: CFTypeRef?
        AXUIElementCopyAttributeValue(field, kAXSubroleAttribute as CFString, &subrole)
        guard subrole as? String != kAXSecureTextFieldSubrole else { return nil }
        return field
    }

    func begin() -> String? {
        if !assistant {
            guard AXIsProcessTrusted() else { return "请授权辅助功能" }
            pid = InputFocus.focusedApplicationPID() ?? 0
            guard let field = focus() else { return "先点电脑输入框" }
            target = field
        }
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: break
        case .notDetermined:
            SFSpeechRecognizer.requestAuthorization { _ in }
            return "请在电脑授权语音"
        default: return "语音权限未开启"
        }
        guard let recognizer, recognizer.supportsOnDeviceRecognition else { return "缺少中文语音包" }
        guard recognizer.isAvailable else { return "识别服务不可用" }
        acquired = DesktopVoice.shared.acquireWatcher()
        guard acquired else { return "电脑正在收音" }
        DispatchQueue.main.asyncAfter(deadline: .now() + 56) { [weak self] in
            guard let self, !self.ending else { return }
            self.finish("收音超时")
        }
        return nil
    }

    func append(_ data: Data) {
        guard !ending, data.count == 320 else { return }
        guard audio.count < 52 * 32000 else { finish("收音超时"); return }
        audio.append(data)
    }

    func end() {
        guard !ending, let recognizer else { return }
        ending = true
        let frames = audio.count / 2
        guard frames >= 3200 else { finish("收音太短"); return }
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let out = buffer.floatChannelData?[0] else { finish("音频格式异常"); return }
        buffer.frameLength = AVAudioFrameCount(frames)
        var peak: Float = 0
        audio.withUnsafeBytes { raw in
            for i in 0..<frames {
                out[i] = Float(raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)) / 32768
                peak = max(peak, abs(out[i]))
            }
        }
        audio.removeAll()
        WatcherLog.write("收音毫秒 \(frames / 16) 峰值 \(Int(peak * 32768))")
        guard peak > 0.0005 else { finish("没有麦克风信号"); return }
        let gain = min(8, 0.85 / peak)
        for i in 0..<frames { out[i] *= gain }
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
            let final = result?.isFinal == true
            DispatchQueue.main.async {
                guard let self, self.task != nil else { return }
                if final, let text, !text.isEmpty { self.deliver(text); return }
                if let error {
                    let problem = error as NSError
                    WatcherLog.write("语音错误 \(problem.domain) \(problem.code)")
                    self.finish(problem.code == 1110 ? "没听清，请重试" : "识别失败，请重试")
                } else if final { self.finish("没听清，请重试") }
            }
        }
        request.append(buffer)
        request.endAudio()
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in self?.finish("识别超时") }
    }

    private func deliver(_ text: String) {
        guard LockScreenInput.state == "unlocked" else { finish("请先解锁"); return }
        if assistant {
            do { try DesktopVoice.shared.submitWatcher(text); finish("小 E 已接收") }
            catch { finish("小 E 忙，请稍后") }
            return
        }
        guard let target, let current = focus(), CFEqual(target, current) else { finish("输入框已改变"); return }
        let attr = kAXSelectedTextAttribute as CFString
        var writable: DarwinBoolean = false
        if AXUIElementIsAttributeSettable(target, attr, &writable) == .success, writable.boolValue {
            finish(AXUIElementSetAttributeValue(target, attr, text as CFString) == .success ? "已输入" : "输入框不可写")
        } else if InputFocus.probeFocus(pid: pid).verdict == .editable,
                  let again = focus(), CFEqual(target, again), InputExecutor.postUnicode(text) {
            finish("已发送文字")
        } else { finish("先点电脑输入框") }
    }

    func cancel() {
        task?.cancel()
        task = nil
        if acquired { DesktopVoice.shared.releaseWatcher(); acquired = false }
    }
}
