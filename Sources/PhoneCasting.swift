/**
 * [INPUT]: 接收器 server.py 发现探测与 player.py 专属窗口控制、本机解锁任务、AppKit 菜单与 Launch Services、安装时收纳的本机投屏助手。
 * [OUTPUT]: 统一投屏面板，按需显示手机画面或接收视频；本机语音、Dock 与应用菜单共用镜像和影视接收开关与全屏控制；语音正文保留唤醒名时先剥名再匹配，并识别视频/影视/电影接收的开关说法。
 * [POS]: 桌面投屏调度；复用已运行的接收器，避免两个进程同时发布同一设备。
 * [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
 */
import AppKit
import SwiftUI

final class PhoneCasting: NSObject {
    static let shared = PhoneCasting()

    private var receiver: NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: "local.yz.X100Cast").first
    }

    enum Command: String {
        case panel = "投屏"
        case mirror = "安卓投屏"
        case stopMirror = "停止安卓投屏"
        case movies = "影视投屏"
        case stopMovies = "停止影视接收"
        case movieStatus = "影视投屏状态"
        case fullscreen = "投屏播放器全屏"
        case windowed = "退出投屏全屏"

        static func parse(_ text: String, wake: String = DesktopVoiceSettings.load().wakeWord) -> Command? {
            // 豆包正文偶尔保留句首唤醒名；专用口令必须先剥掉它，不能因此漏掉直达控制、退回通用菜单。
            let spoken = DesktopVoiceTurn.dictated(text, wake: wake)
            let phrase = spoken.filter { !$0.isWhitespace && !"，,。！!.".contains($0) }
            let target = "(?:这个|那个)?(?:影视投屏|投屏的?(?:这个|那个)?播放器|投屏|播放器|视频|画面|电影)"
            let prefix = "^(?:请)?(?:帮我)?(?:把|让)?"
            let suffix = "(?:播放|显示|模式)?(?:一下)?[吧啊呗]?$"
            if phrase.range(of: prefix + "(?:" + target + ")?(?:退出|取消|关闭)全屏" + suffix, options: .regularExpression) != nil ||
                phrase == "退出投屏全屏" { return .windowed }
            if phrase.range(of: prefix + "(?:" + target + ")?(?:切换到|切换成|切成|调成|改成|设为|进入|打开)?全屏" + suffix, options: .regularExpression) != nil {
                return .fullscreen
            }
            // 开关共享投屏名称，单说“视频播放器”只沿用已有关闭口令。
            let media = "(?:这个|那个)?(?:影视|视频|电影)的?"
            let receiver = media + "(?:投屏|接收)(?:功能)?"
            let query = "^(?:请问)?(?:现在)?(?:这个|那个)?(?:影视|视频|电影)的?投屏(?:功能)?(?:现在)?(?:状态|开了吗|打开了吗|开启了吗|有没有打开|是否开启|是什么状态)[？?]?$"
            if phrase.range(of: query, options: .regularExpression) != nil { return .movieStatus }
            func matches(_ action: String, object: String) -> Bool {
                let order = "(?:\(action)\(object)|\(object)\(action))"
                return phrase.range(of: prefix + order + "(?:一下)?[吧啊呗]?$", options: .regularExpression) != nil
            }
            if matches("(?:打开|开启|启动)", object: receiver) { return .movies }
            let stopTarget = "(?:\(receiver)|\(media)播放器)"
            if matches("(?:关闭|停止|关掉|结束|退出)", object: stopTarget) { return .stopMovies }
            if matches("(?:打开|开启|启动)", object: "投屏(?:面板)?") || phrase == "投屏" { return .panel }
            switch phrase {
            case "打开安卓投屏", "开启安卓投屏", "打开手机投屏": return .mirror
            case "关闭安卓投屏", "停止安卓投屏", "关闭手机投屏": return .stopMirror
            default: return nil
            }
        }
    }

    static func handle(_ task: AgentTask, completion: @escaping (AgentRunner.Outcome) -> Void) -> Bool {
        guard task.attempt == 1, task.supplementCount == 0, task.context == nil,
              task.transcript?.isEmpty != false, SpriteDesktopInput.authorizes(task),
              let command = Command.parse(task.text) else { return false }
        DispatchQueue.main.async {
            let reply: (String) -> Void = { message in
                let failed = message.hasPrefix("影视投屏异常") || message.hasPrefix("启动失败")
                completion(.init(content: failed ? nil : message, usage: .zero, error: failed ? message : nil, pages: [], rounds: 0, drifted: false))
            }
            guard SpriteDesktopInput.authorizes(task), AgentRunner.canControl(task.id),
                  TaskStore.task(id: task.id)?.attempt == task.attempt else {
                reply("任务已取消或电脑已锁定。")
                return
            }
            shared.perform(command, reply: reply)
        }
        return true
    }

    private var panel: NSWindow?
    private let state = CastState()

    @objc func openPanel() {
        guard !LockScreenInput.locked else { return }
        if panel == nil {
            let view = CastView(state:state, send:runFromPanel, refresh:refresh)
            let window = NSWindow(contentViewController:NSHostingController(rootView:view))
            window.title = "PocketDesk · 投屏"
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.isReleasedWhenClosed = false
            window.center()
            panel = window
        }
        NSApp.activate(ignoringOtherApps:true)
        panel?.makeKeyAndOrderFront(nil)
        if !state.busy { refresh() }
    }

    // 镜像按本机专用窗口进程识别，视频接收另做发现探测。
    private func refresh() {
        guard !state.busy else { return }
        state.busy = true
        DispatchQueue.global(qos:.utility).async {
            let running = try? !self.mirrorProcesses().isEmpty
            DispatchQueue.main.async {
                self.state.mirroring = running
                self.state.receiving = self.receiver != nil
                self.perform(.movieStatus) { message in
                    self.state.receiving = self.receiver != nil
                    self.state.receiverMessage = message
                    self.state.busy = false
                }
            }
        }
    }

    private func runFromPanel(_ command: Command) {
        guard !state.busy, !LockScreenInput.locked else { return }
        state.busy = true
        state.message = "正在处理…"
        perform(command) { message in
            DispatchQueue.main.async {
                self.state.message = message
                self.state.busy = false
                self.refresh()
                if command == .mirror || command == .stopMirror {
                    // 启动助手返回时，手机可能仍在建立连接。
                    for delay in [2, 6, 12] {
                        DispatchQueue.main.asyncAfter(deadline:.now() + .seconds(delay)) {
                            if self.panel?.isVisible == true { self.refresh() }
                        }
                    }
                }
            }
        }
    }

    private func perform(_ command: Command, reply: ((String) -> Void)?) {
        switch command {
        case .panel:
            openPanel()
            reply?("已打开投屏面板。")
        case .fullscreen, .windowed:
            let enable = command == .fullscreen
            let process = Process()
            let script = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Applications/影视投屏/receiver/player.py")
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = ["-B", script.path, enable ? "fullscreen" : "windowed"]
            process.terminationHandler = { process in
                DispatchQueue.main.async {
                    self.report(process.terminationStatus == 0, enable ? "投屏已全屏。" : "已退出全屏。", reply,
                                failure: "未确认投屏窗口状态，请先在影视投屏中播放视频。")
                }
            }
            do { try process.run() }
            catch { report(false, "", reply, failure: "无法启动投屏窗口控制。") }
        case .movieStatus:
            guard receiver != nil else {
                movieResult("影视投屏已关闭。", reply)
                return
            }
            checkMovies(reply, showStatus: true)
        case .stopMovies:
            guard let receiver else {
                reply?("影视投屏已关闭。")
                return
            }
            guard receiver.terminate() else {
                movieResult("影视投屏异常，接收器拒绝退出。", reply)
                return
            }
            waitForExit(receiver, reply, remaining: 30)
        case .stopMirror:
            do {
                let ids = try mirrorProcesses()
                guard !ids.isEmpty else {
                    reply?("安卓投屏已关闭。")
                    return
                }
                let results = ids.map { kill($0, SIGTERM) == 0 || errno == ESRCH }
                report(results.allSatisfy { $0 }, "已请求关闭安卓投屏。", reply)
            } catch {
                report(false, "", reply)
            }
        case .movies, .mirror:
            let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/\(command.rawValue).app")
            let running = command == .movies ? receiver?.bundleURL : nil
            NSWorkspace.shared.openApplication(at: running ?? helper, configuration: .init()) { _, error in
                if let error {
                    if let reply { reply("启动失败，\(error.localizedDescription)") }
                    else { DispatchQueue.main.async { NSAlert(error: error).runModal() } }
                } else {
                    if command == .movies {
                        DispatchQueue.main.async { self.checkMovies(reply, showStatus: false) }
                        return
                    }
                    reply?("已请求启动\(command.rawValue)。")
                }
            }
        }
    }

    private func movieResult(_ message: String, _ reply: ((String) -> Void)?) {
        if let reply { reply(message); return }
        let alert = NSAlert()
        alert.messageText = message
        alert.runModal()
    }

    private func waitForExit(_ app: NSRunningApplication, _ reply: ((String) -> Void)?, remaining: Int) {
        if app.isTerminated && receiver == nil {
            reply?("影视投屏已关闭。")
        } else if remaining == 0 {
            movieResult("影视投屏异常，接收器仍在运行。", reply)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                self.waitForExit(app, reply, remaining: remaining - 1)
            }
        }
    }

    private func checkMovies(_ reply: ((String) -> Void)?, showStatus: Bool) {
        let probe = Process()
        let script = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications/影视投屏/receiver/server.py")
        probe.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        probe.arguments = ["-B", script.path, "--check"]
        probe.terminationHandler = { process in
            DispatchQueue.main.async {
                guard process.terminationStatus == 0, self.receiver != nil else {
                    self.movieResult("影视投屏异常，未收到接收器响应，请检查 Wi-Fi。", reply)
                    return
                }
                let message = "影视投屏已开启，设备名为 Mac 影视投屏。"
                if reply != nil { reply?(message) }
                else if showStatus { self.movieResult(message, nil) }
            }
        }
        do { try probe.run() }
        catch { movieResult("影视投屏异常，无法检查接收器。", reply) }
    }

    private func report(_ success: Bool, _ message: String, _ reply: ((String) -> Void)?, failure: String = "无法停止投屏，请检查投屏窗口。") {
        if success { reply?(message); return }
        if let reply { reply(failure); return }
        let alert = NSAlert()
        alert.messageText = failure
        alert.runModal()
    }

    // --- 只匹配本机助手指定的 X100 窗口，保留其它 scrcpy 会话 ---
    private func mirrorProcesses() throws -> [pid_t] {
        let search = Process()
        let output = Pipe()
        search.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        search.arguments = ["-u", String(getuid()), "-f", "/scrcpy -s [0-9.]+:5555 --require-audio --window-title=vivo X100 · Wi-Fi( |$)"]
        search.standardOutput = output
        try search.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        search.waitUntilExit()
        guard search.terminationStatus <= 1 else { throw CocoaError(.executableLoad) }
        return String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { pid_t($0) }
    }
}

private final class CastState: ObservableObject {
    @Published var mirroring: Bool?
    @Published var receiving = false
    @Published var busy = false
    @Published var receiverMessage = "正在检查视频接收…"
    @Published var message = ""
}

private struct CastView: View {
    @ObservedObject var state: CastState
    let send: (PhoneCasting.Command) -> Void
    let refresh: () -> Void
    var body: some View {
        VStack(alignment:.leading,spacing:18) {
            HStack {
                Label("投屏",systemImage:"airplayvideo").font(.title2.bold())
                Spacer()
                if state.busy { ProgressView().controlSize(.small) }
                Button("刷新状态",action:refresh)
            }
            Divider()
            HStack {
                VStack(alignment:.leading,spacing:6) {
                    Text("手机画面").font(.headline)
                    Text(state.mirroring.map { $0 ? "正在显示 vivo X100 的屏幕" : "在 Mac 上显示并操作整块手机屏幕" } ?? "暂时无法确认手机画面状态")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(state.mirroring == true ? "停止显示" : "显示手机屏幕") {
                    send(state.mirroring == true ? .stopMirror : .mirror)
                }.buttonStyle(.borderedProminent).disabled(state.mirroring == nil)
            }
            Divider()
            Toggle("允许视频 App 投到这台 Mac",isOn:Binding(get:{state.receiving},set:{send($0 ? .movies : .stopMovies)}))
                .toggleStyle(.switch)
            Text(state.receiverMessage).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            if state.receiving {
                HStack {
                    Button("视频全屏") { send(.fullscreen) }
                    Button("退出全屏") { send(.windowed) }
                }
            }
            if !state.message.isEmpty {
                Text(state.message).font(.callout).fixedSize(horizontal:false,vertical:true)
            }
        }.padding(24).frame(width:460).disabled(state.busy)
    }
}
