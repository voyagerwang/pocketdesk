/**
 * [INPUT]: 接入 PhoneImport 本机 USB 导入，新唤醒时退休上轮面板投影，装配 PhoneCasting 解锁投屏指令、CardGree 本机红外快路和 DesktopVoice、外部豆包收音探测、EasyInput独立收音及锁屏确定性任务边界，依赖 AgentHTTP/Auth/TaskStore（装配期只读）与 SpriteSession/SpriteFeedback/SpriteFeedbackPanel。
 * [OUTPUT]: 强持有面板与协调层直至进程退出；提供 SpriteDesk.install(webRoot:voiceGate:)——桌面反馈的唯一装配入口：展示会话、任务只读投影与原生面板及离线球体资源；将本机预览单向接入只读字幕，将唤醒来源传给接收框，并把符合条件的正文交给豆包（就绪态门禁 + 接收框入口 + 取消回执）。
 * [POS]: Sources 的桌面反馈装配层；独立成文件让 main.swift 只留一行接缝，也便于测试排除。
 *        复用 TaskService，将 VoiceUnlockGate 的单任务授权接入桌面操作与快速打开，任务收尾即释放。
 * [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
 */
import Foundation

/// main.swift 只调 `SpriteDesk.install(webRoot:voiceGate:)` 一行。重复调用无害。
enum SpriteDesk {
    private static var installed = false
    private static let headsetControls = HeadsetController.shared
    private static var desktopInput: SpriteDesktopInput?
    private static var retainedSpeech: DesktopVoiceSpeech?
    private static var retainedPanel: SpriteFeedbackPanel?
    private static var retainedFeedback: SpriteFeedback?
    private static let lock = NSLock()

    static func install(webRoot: URL, voiceGate: VoiceUnlockGate? = nil) {
        lock.lock(); defer { lock.unlock() }
        guard !installed else { return }
        installed = true
        let session = SpriteSession()
        AgentHTTP.spriteSession = session
        let subject = String(Auth.token.prefix(8))
        let feedback = SpriteFeedback(session: session, subject: subject)
        let provider: () -> AgentTask? = { [subject] in
            let mine = TaskStore.all().filter { $0.subject == subject }
            return mine.max { $0.createdAt < $1.createdAt }
        }
        feedback.taskProvider = provider
        let panel = SpriteFeedbackPanel(webRoot: webRoot)
        retainedPanel = panel
        retainedFeedback = feedback
        feedback.panel = panel
        feedback.start()
        let input = SpriteDesktopInput(panel: panel)
        desktopInput = input
        headsetControls.start()
        let voice = DesktopVoice.shared
        let speech = DesktopVoiceSpeech()
        retainedSpeech = speech
        voice.say = { [weak speech] in speech?.say($0) ?? 0 }
        voice.speaking = { [weak speech] in speech?.isSpeaking ?? false }
        voice.stopSpeaking = { [weak speech] in speech?.stop() }
        voice.warm = { [weak speech] in speech?.prewarm($0) }
        voice.speechReload = { [weak speech] in speech?.reload() }
        voice.speechDebug = { [weak speech] in speech?.diagnostics ?? [:] }
        voice.voices = { DesktopVoiceSpeech.allVoices() }
        // 有任务在跑也允许重喊唤醒词：卡住的不是任务，是上一轮收音；抢输入焦点由输入归属自己把关。
        voice.canWake = { [weak panel] in
            guard panel != nil else { return false }
            return desktopInput?.hasInputInProgress != true
        }
        voice.wakeDraft = { [weak input] in input?.wakeDraft }
        voice.beginTurn = { [weak input] in input?.beginAutomaticTurn() }
        voice.present = { [weak panel] status, text in panel?.externalVoice(status: status, text: text) }
        voice.presentTask = { [weak panel, weak voice] task in
            guard !LockScreenInput.locked, voice?.lastTaskID == task.id else { return }
            if panel?.desktopMode != true { panel?.externalVoice(status: "执行中", text: task.text) }
            panel?.desktopTask(task)
        }
        voice.submitUnlocked = SpriteDesktopInput.submitAutomaticVoice
        // 唤醒后的正文默认交给豆包输入法的系统 ASR：它只听系统默认输入设备，
        // 本机识别并行听同一段音频，它没接上就用本机那份，不用重说。
        voice.externalDictationRecording = {
            SystemMicrophoneAudio.dictationRunning() ?? headsetControls.panelVisible()
        }
        voice.dictationAvailable = { VoiceInputGuide.snapshot().stage == .ready }
        voice.dictationBegin = { [weak input, weak voice] in
            guard let input, let voice else { return false }
            return input.beginWakeDictation(source: voice.wakeSourceTitle) { [weak voice] text in voice?.finishDictation(text) }
        }
        voice.dictationCancel = { [weak input] in input?.dismissWakeDictation() }
        voice.dictationFinishTurn = { [weak input] in _ = input?.endWakeDictation() }
        panel.interimVoiceText = { [weak voice] in voice?.localSubtitle ?? "" }
        voice.refreshDictationSubtitle = { [weak panel] in panel?.updateDesktopSubtitle() }
        voice.dictationCharacters = { [weak input] in input?.desktopCharacters ?? 0 }
        // 接着上一句说的话接到原任务上，模型才看得到“是多少”指的是什么。
        voice.continueTask = { taskID, text in
            try TaskService.supplement(taskId: taskID, text: text, expectedRevision: nil)
        }
        // 手机确认仅解除单条任务的桌面限制。原语音许可、尝试次数和控制权仍要独立成立。
        let previousControl = AgentRunner.canControl
        AgentRunner.canControl = { id in
            previousControl(id) && voiceGate?.authorization(id) != false
        }
        AgentRunner.lockedVoice = { DesktopVoice.lockedTask($0) && voiceGate?.authorization($0.id) != true }
        AgentRunner.lockedToolRefusal = { id, tool in
            guard let reason = AgentControlAuthority.lockedToolRefusal(taskId: id, tool: tool) else { return nil }
            return voiceGate?.authorization(id) == true ? nil : reason
        }
        AgentRunner.waitForPhone = { id, finish in
            guard let gate = voiceGate, let task = TaskStore.task(id: id),
                  task.status == .running, DesktopVoice.authorizes(task),
                  gate.wait(task: id, text: task.text, finish: { approved in
                      DispatchQueue.global(qos: .userInitiated).async {
                          let current = TaskStore.task(id: id)
                          finish(approved && current?.attempt == task.attempt && AgentRunner.canControl(id))
                      }
                  }) else { return false }
            DispatchQueue.main.async { voice.requestPhoneUnlock(taskId: id) }
            return true
        }
        let previousRunner = TaskService.runAgent
        TaskService.runAgent = { config, task, done in
            #if canImport(PhoneMTP)
            if PhoneImport.handle(task,completion:done) { return }
            #endif
            if PhoneCasting.handle(task, completion: done) { return }
            if AgentRunner.tryCardGree(task, completion: done) { return }
            if AgentControlAuthority.runLockedVoice(task, completion: done) { return }
            let complete: (AgentRunner.Outcome) -> Void = { outcome in
                voiceGate?.retire(task.id)
                done(outcome)
            }
            // 明确打开应用或网址时，先让手机确认，以免等待模型才听到解锁提示。
            if DesktopVoice.lockedTask(task), let target = AgentQuickOpen.target(for: task),
               AgentQuickOpen.url(target) != nil || AgentRunner.resolveQuickApp(target) != nil,
               AgentRunner.waitForPhone(task.id, { approved in
                   guard approved else {
                       complete(.init(content: "手机未确认继续，未打开。", usage: .zero,
                                      error: nil, pages: [], rounds: 0, drifted: false, needsInput: true))
                       return
                   }
                   previousRunner(config, task, complete)
               }) { return }
            previousRunner(config, task, complete)
        }
        // 模型的口播总括一写完就交给桌面语音先念；只有语音自己提交的任务才会被念，其余忽略。
        AgentRunner.spokenPreview = { taskId, line in
            DispatchQueue.main.async { DesktopVoice.shared.speakEarly(taskId: taskId, line: line) }
        }
        voice.install()
    }
}
