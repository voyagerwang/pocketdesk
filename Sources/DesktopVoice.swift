/**
 * [INPUT]: WatcherDesktop 独占本机识别期间暂停唤醒识别，结束后恢复，接收显式提交的本机转写、CardGreeAudio 加密无线音频、BoardAudioBridge 板端到豆包的虚拟输入、EasyInputAudio绑定PCM与SystemMicrophoneAudio兜底PCM、本地Speech识别、DesktopVoiceTurn纯规则、唤醒应答发声、豆包接管正文及外部收音状态的注入入口与既有任务入口。
 * [OUTPUT]: 豆包首次出字前本机转写只投影字幕，记录轮内首字延时而不记录正文；显式唤醒快照与当前输入分离，试音就地回答；进度短问只读最近任务，提交未核实单独播报；板端始终只用一条本机识别流，待机时新来源仅在更响或当前来源静默 1.2 秒后接管并重开识别器，唤醒后锁定当前来源，其他来源不得刷新声学时钟或进入 BlackHole 桥；正文经 BlackHole 交给豆包并在结束时恢复默认输入，豆包启动时补写锁定来源最近 1 秒预滚以保住停顿前已说出的命令，桥内待播放时长计入收尾时钟以免豆包在声音播出前松手，收尾期间板端静默不算失联，收尾后再丢弃未完成片段并恢复原输入；诊断只读暴露交接挂起、剩余等待、豆包可用性、失败原因与预滚样本数，不记录正文；无声纹采集或身份校验；一句话唤醒优先保留同段正文；解锁时可按配置开启连续对话窗口；唤醒回应与同段转写去重；锁屏也能跑完整任务、需桌面的工具等待手机确认，仅播操作提示；只喊名字时把正文交给豆包（本地识别并行听同一段、失败/无字/超时回落本地那份），一口气说完仍走本地；豆包按住说话时“说完了”只看两个证据——麦克风还有声、或接收框还在出字，喊名字会掐掉剩余播报静音额度只剩回采尾巴，不让人半句话被两秒松手截断；锁屏没有豆包也没有屏幕：识别改用系统云端（失败一次退回本机）、应答只给短提示音不吞后续正文；重喊时撤销旧听写、保留旧半句并交接面板，播报期间仍可唤醒打断；纯本机模式下键盘优先、断开自动换电脑麦克风、键盘回来自动切回；长停顿自愈、后台任务分别收尾；收尾有结论念结论、追问把问题与两三个短候选念出来并开 8 秒免唤醒回答窗口（回答接回原任务，锁屏不开）、失败念第一句人话原因，闲聊/打招呼就地回应。
 * [POS]: 自动语音生命周期协调器；外部豆包听写优先占用系统输入，结束后恢复监听；不注入按键、不解锁电脑、不保存原始音频、不上传待唤醒转写。
 * [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
 */
import AppKit
import AVFoundation
import Speech

final class DesktopVoice: NSObject {
    static let shared = DesktopVoice()
    private static let lockedSession = UUID().uuidString
    private static let permissionLock = NSLock()
    private static var lockedPermits = Set<String>()
    static func authorizes(_ task: AgentTask) -> Bool {
        permissionLock.lock(); defer { permissionLock.unlock() }
        return task.controlSession == lockedSession && lockedPermits.contains(task.requestId)
    }
    static func lockedTask(_ task: AgentTask) -> Bool { task.controlSession == lockedSession }
    var wakeDraft: () -> String? = { nil }
    var beginTurn: () -> Void = {}
    var canWake: () -> Bool = { true }
    var present: (String, String) -> Void = { _, _ in }
    /// 裸的也当补充：接着上一句说的短追问不新开任务，否则“是多少”这种句子模型看不到前文。
    var continueTask: (String, String) throws -> AgentTask = { _, _ in throw CocoaError(.featureUnsupported) }
    /// 收尾时的一句话反馈由装层注入，便于按当前任务结果选词。
    var presentTask: (AgentTask) -> Void = { _ in }
    var submitUnlocked: (String, String) throws -> AgentTask = { _, _ in throw CocoaError(.featureUnsupported) }
    /// 发声出口由装配层注入：返回预计时长，播报期间丢弃麦克风回采。
    var say: (String) -> TimeInterval = { _ in 0 }
    var speaking: () -> Bool = { false }
    var stopSpeaking: () -> Void = {}
    var warm: (String) -> Void = { _ in }
    var voices: () -> [[String: Any]] = { [] }
    /// 发声层的只读诊断：音色服务是否就绪、已经缓存了几句、最后的错误。
    var speechDebug: () -> [String: Any] = { [:] }
    /// 音色或语速改了之后清掉发声层的配置缓存，让下一句立刻用新声音。
    var speechReload: (() -> Void)?
    /// 豆包输入法现在能不能接下正文：装配层接本机安装/启用/选中状态，缺省当作不可用。
    var dictationAvailable: () -> Bool = { false }
    var externalDictationRecording: () -> Bool = { false }
    /// 预置接收框并发豆包语音快捷键；返回 false 表示这轮没接上，仍用本地识别。
    var dictationBegin: (() -> Bool)?
    /// 放弃豆包这轮收下的文字；豆包在收音期间被打断时调用。
    var dictationCancel: () -> Void = {}
    /// 豆包是按住说话：本地听出这句说完了就松手收尾，否则它一直收下去。
    var dictationFinishTurn: () -> Void = {}
    /// 接收框里现在有多少字：豆包自己出的字本地不一定听得全，停顿容忍要按两边取大。
    var dictationCharacters: () -> Int = { 0 }
    /// 豆包接管期间本地识别并行的兜底文字，只留不合并进正文。
    // ---- 听写首字预览不进入编辑器，避免被当作豆包最终结果 ----
    var refreshDictationSubtitle: () -> Void = {}
    private(set) var localSubtitle = ""
    private var localFirstMs = -1, panelFirstMs = -1
    private var lastActivity: TimeInterval = 0
    private var fallbackText = "", fallbackPrefix = ""
    private(set) var dictationActive = false
    private var dictationAt: TimeInterval = 0
    /// 豆包接收框上次变多的字数和时刻：它还在出字，就是人还在说。
    private var dictationHeard = 0
    private var dictationHeardAt: TimeInterval = 0
    /// 豆包本该接下这轮但没接时的原因；只在状态行上说一句，不拦本地识别。
    private var dictationHint: String?
    private(set) var settings = DesktopVoiceSettings.load()
    private(set) var status = "未启用"
    private(set) var draft = DesktopVoiceSettings.draft()
    private(set) var parked = DesktopVoiceSettings.parked()
    private let audio = EasyInputAudio()
    /// 键盘未连接时的兜底收音源；两者不同时收音。
    private let boardMic = CardGreeAudio()
    private let boardBridge = BoardAudioBridge()
    private var boardAt: TimeInterval = 0
    /// 豆包启动和 Option 生效有延迟；只保留当前来源的唤醒前后声音，启动后一次补写。
    private var boardHistory: [[Float]] = []
    private var boardHistoryCount = 0
    private let boardHistoryLimit = Int(EasyInputAudioWire.sampleRate)
    /// 待机只收一个当前来源；唤醒后锁定它，全程仍只有一条识别流。
    private var activeBoardSource: String?
    private var activeBoardPeak: Float = 0
    private var activeBoardAt: TimeInterval = 0
    private var lockedBoardSource: String?
    private let systemMic = SystemMicrophoneAudio()
    private var yieldedMic = false
    private var dictationStartDeadline: TimeInterval = 0
    private var dictationCheckAt: TimeInterval = 0
    private enum InputSource: String {
        case none = "未接入麦克风", keyboard = "蓝牙键盘", system = "电脑内置麦克风", board = "开发板麦克风"
    }
    private var lastWake: InputSource = .none
    private var turnSource: InputSource = .none
    private var usedDictation = false
    private var micReplyUntil: TimeInterval = 0
    var wakeSourceTitle: String { turnSource.rawValue }
    private var listeningTitle: String { "正在听 · " + turnSource.rawValue }

    private var source: InputSource = .none
    private var keyboardLinked = false
    private var keyboardLostAt: TimeInterval = 0
    /// 键盘回来了但正在说话：这一句说完再切，不把人半句掐掉。
    private var handbackPending = false
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var recognition: SFSpeechRecognitionTask?
    private var recognitionGeneration = 0
    private var segmentWakeCount = 0
    private var playbackListening = false
    private var lifecycle = 0
    private var running = false
    private var capturing = false
    private var finishing = false
    private var bodyAt: TimeInterval = 0
    private var quickCount = 0
    private var body = "", prefix = "", partial = ""
    private var segmentSpoke = false
    private var lastVoice: TimeInterval = 0
    private var turnAt: TimeInterval = 0
    private var finishAt: TimeInterval = 0
    private var lastAck: String?
    private var lastOutcome: String?
    /// 只喊了名字时推迟的那一声应答；期间用户接着说，就不应了。
    private var ackPending = false
    private var ackAt: TimeInterval = 0
    /// 任务没这么快结束时补一句“这就去办”。
    private var receiptPending = false
    private var receiptAt: TimeInterval = 0
    private var idleAt: TimeInterval = 0
    private var muteUntil: TimeInterval = 0
    private var lastBegin: TimeInterval = 0
    private var receivedAudio = false
    private var failures = 0
    private var wakeCount = 0, finalCount = 0, emptyFinalCount = 0, submittedCount = 0, rewakeCount = 0, recoverCount = 0
    /// 播报静音窗口里被丢掉的最终转写：锁屏感觉“喊了没反应”时，先看这个数是不是在涨。
    private var mutedDrops = 0
    /// 锁屏优先走云端识别；这条路过一次失败就退回本机，解锁后再恢复重试。
    private var cloudBroken = false
    private(set) var lastTaskID = ""
    /// 刚念完一个问题：这几秒里不用喊名字，直接说就是在回答它。
    private var replyTaskID: String?
    private var replyUntil: TimeInterval = 0
    /// 这一轮是从“直接回答”开始的（不是喊名字开始的）。
    private var replying = false
    /// 提交时消费：这句回答要接到哪件任务上。
    private var answering: String?
    private var replyCount = 0
    /// 只喊了名字：先等一小会儿看名字后面有没有接着说，再决定交给豆包还是本机一口气听完。
    private var handoffPending = false
    private var handoffAt: TimeInterval = 0
    /// 连续对话：到这个时刻之前，不喊名字直接说也算在跟它说话。
    private var continueUntil: TimeInterval = 0
    private var conversationShown = false
    /// 这一轮是在连续对话窗口里、没喊名字开始的；提交前要先过“是不是在跟我说”这一关。
    private var following = false
    private var followCount = 0, followRejects = 0, oneShotCount = 0
    /// 流式口播已经提前念过的任务：收尾时同一句就不再念第二遍。
    private var previewed: [String: String] = [:]
    private var previewCount = 0
    private var lastTaskAt: TimeInterval = 0
    private var taskID: String?
    private var pendingTasks = Set<String>()
    private var deferredTasks: [AgentTask] = []
    private var timer: Timer?
    private var waiting: String {
        if conversationOpen { return "还在听 · 直接说，不用喊“\(settings.wakeWord)”" }
        if source == .board { return "等待“\(settings.wakeWord)” · Cardputer" }
        return source == .system ? "等待“\(settings.wakeWord)” · 电脑麦克风" : "等待“\(settings.wakeWord)”"
    }
    /// 电脑麦克风直接收扬声器回音，比键盘多留一段余音，不把自己的播报听成用户说话。
    private var echoTail: TimeInterval { source == .system ? 0.5 : 0.12 }
    private var sourceLabel: String {
        if source == .none { return source.rawValue }
        if source == .board { return "Cardputer-Adv · 无线麦克风" }
        return source == .system ? "电脑内置麦克风 · 键盘未连接" : "EasyInput AI · 蓝牙麦克风"
    }
    #if DESKTOP_VOICE_TEST
    private var testTime: TimeInterval?
    func testReceive(_ text: String, at time: TimeInterval, final: Bool = false) {
        running = true; testTime = time; recognized(text, final: final)
    }
    func testAdvance(to time: TimeInterval) { testTime = time; tick() }
    func testAudio(_ samples: [Float], at time: TimeInterval) { running = true; testTime = time; self.samples(samples, fromKeyboard: true) }
    func testSystemAudio(_ samples: [Float], at time: TimeInterval) { running = true; testTime = time; self.samples(samples, fromKeyboard: false) }
    /// 豆包接管正文时取音固定为系统默认输入；测试里没人调 start()，用这个入口把源对齐生产。
    func testDictationAudio(_ samples: [Float], at time: TimeInterval) {
        running = true; testTime = time; if source == .none { source = .system }
        self.samples(samples, fromKeyboard: false)
    }
    func testLink(_ linked: Bool, at time: TimeInterval) { running = true; testTime = time; link(linked) }
    var testSource: String { sourceLabel }
    var testMicStarts = 0
    var testMicStops = 0
    func testPark(_ text: String) throws { try keep(text); park() }
    static var testLockedSession: String { lockedSession }
    var testCapturing: Bool { capturing }
    var testMutedDrops: Int { mutedDrops }
    var testBoardBridgeStart: (() -> Bool)?
    var testBoardBridgeStops = 0
    var testBoardBridgeAppends: [[Float]] = []
    var testBoardBridgePendingSeconds: TimeInterval = 0
    var testASR: String { asrMode }
    func testSegment() { segmentWakeCount = 0 }
    var testParked: String { parked }
    #endif
    private var now: TimeInterval {
        #if DESKTOP_VOICE_TEST
        if let testTime { return testTime }
        #endif
        return ProcessInfo.processInfo.systemUptime
    }
    override init() {
        super.init()
        audio.onSamples = { [weak self] in self?.samples($0, fromKeyboard: true) }
        audio.onStatus = { [weak self] message in guard let self, !self.capturing else { return }; self.status = message }
        audio.onFailure = { [weak self] in self?.fail($0) }
        audio.onLink = { [weak self] in self?.link($0) }
        systemMic.onSamples = { [weak self] in self?.samples($0, fromKeyboard: false) }
        systemMic.onFailure = { [weak self] message in guard let self, !self.capturing else { return }; self.status = message }
        audio.onBinding = { [weak self] id in
            guard let self else { return }; var next = self.settings
            next.peripheralID = id.uuidString; try next.save(); self.settings = next
        }
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
        center.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(locked), name: NSNotification.Name("com.apple.screenIsLocked"), object: nil)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(unlocked), name: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(willTerminate), name: NSApplication.willTerminateNotification, object: nil)
    }
    func install() {
        // 启动先把固定短句预渲染好：喊醒时第一句不用等合成。
        warmAll()
        if settings.enabled { start(requestPermission: false) }
    }
    func configure(enabled: Bool, wake: String, allowLocked: Bool, ack: String, ackEnabled: Bool, voice: String?,
                   engine: String? = nil, ttsVoice: String? = nil, rate: Int? = nil, dictation: Bool? = nil, followUp: Bool? = nil) throws {
        guard DesktopVoiceSettings.valid(wake: wake), DesktopVoiceSettings.valid(ack: ack),
              DesktopVoiceSettings.valid(voice: voice ?? "") else { throw CocoaError(.fileWriteInvalidFileName) }
        var next = settings
        next.enabled = enabled; next.wakeWord = wake; next.allowLocked = allowLocked
        next.ackPhrase = ack; next.ackEnabled = ackEnabled
        next.voiceIdentifier = (voice?.isEmpty ?? true) ? nil : voice
        if let engine, ["neural", "system"].contains(engine) { next.ttsEngine = engine }
        if let ttsVoice { next.ttsVoice = ttsVoice.isEmpty ? nil : ttsVoice }
        if let rate, (-25...25).contains(rate) { next.ttsRate = rate }
        if let dictation { next.dictationEnabled = dictation }
        if let followUp { next.followUpEnabled = followUp }
        guard DesktopVoiceSettings.valid(tts: next) else { throw CocoaError(.fileWriteInvalidFileName) }
        try next.save()
        let wasCapturing = capturing
        stop(preserve: true); settings = next
        reloadSpeech()
        if wasCapturing { present("输入已保留", draft) }
        if enabled { start(requestPermission: true) } else { status = "未启用" }
    }
    func retry() { stop(preserve: true); if settings.enabled { start(requestPermission: true) } }
    /// 试听：给一句能听出语气的日常句子，不只是一声应答。
    func preview() {
        stopSpeaking()
        _ = say(DesktopVoiceTurn.pick(Self.previewLines, avoiding: nil, roll: 0))
    }
    static let previewLines = ["我在呢，你说吧。今天下午三点提醒你开会。"]
    /// 把固定短句全部预渲染好：唤醒应答、收尾反馈都在里面，现场不用等合成。
    private func reloadSpeech() {
        speechReload?()
        warmAll()
    }
    private func warmAll() {
        for phrase in DesktopVoiceSettings.pool(settings.ackPhrase) { warm(String(phrase.prefix(16))) }
        for pool in DesktopVoiceTurn.outcomes.values { for phrase in pool { warm(phrase) } }
        for pool in DesktopVoiceTurn.replies.values { for phrase in pool { warm(phrase) } }
        for phrase in Self.previewLines { warm(phrase) }
        // 开关答案带设备名，值也简单，先合成好，别让"开灯"等一句合成。
        for phrase in ["灯开了", "灯关了", "开好了", "关好了", "插座开了", "插座关了"] { warm(phrase) }
    }
    func snapshot() -> [String: Any] {
        ["enabled": settings.enabled, "wakeWord": settings.wakeWord, "allowLocked": settings.allowLocked,
         "ackEnabled": settings.ackEnabled, "ackPhrase": settings.ackPhrase, "followUpEnabled": settings.followUpEnabled,
         "voice": settings.voiceIdentifier ?? "", "voices": voices(),
         "ttsEngine": settings.ttsEngine, "ttsVoice": settings.ttsVoice ?? "", "ttsRate": settings.ttsRate,
         "speech": speechDebug(),
         "source": sourceLabel, "lastWakeSource": lastWake == .none ? "" : lastWake.rawValue,
         "boardActive": source == .board, "bound": settings.peripheralID != nil,
         "keyboardLinked": keyboardLinked, "fallback": source == .system,
         "dictation": ["enabled": settings.dictationEnabled, "active": dictationActive,
                       "available": dictationAvailable(), "fallbackCharacters": fallbackText.count,
                       "panelCharacters": dictationHeard, "hint": dictationHint ?? "",
                       "handoffPending": handoffPending, "localFirstMs": localFirstMs, "panelFirstMs": panelFirstMs,
                       "handoffRemaining": handoffPending ? max(0, handoffAt - now) : 0,
                       "boardPreRollSamples": boardHistoryCount],
         "boardBridge": boardBridge.diagnostics,
         "deviceCapabilities": audio.deviceCapabilities, "deviceFirmware": audio.deviceFirmware,
         "status": yieldedMic ? "豆包语音输入期间暂停唤醒" : status, "audioDebug": audio.diagnostics, "micDebug": systemMic.diagnostics,
         "voiceDebug": ["running": running, "capturing": capturing, "finishing": finishing,
             "bodyCharacters": body.count, "committedCharacters": prefix.count, "partialCharacters": partial.count,
             "quickSubmissions": quickCount, "rewakes": rewakeCount, "replies": replyCount, "previews": previewCount,
             "follows": followCount, "followRejects": followRejects, "oneShots": oneShotCount, "conversationOpen": conversationOpen, "recoveries": recoverCount,
             "wakes": wakeCount, "finals": finalCount, "emptyFinals": emptyFinalCount, "submitted": submittedCount, "lastTaskId": lastTaskID,
             "mutedDrops": mutedDrops, "asr": asrMode], "receivingAudio": receivedAudio && running, "draft": draft, "parked": parked,
            "parkedCount": (try? DesktopVoiceSettings.parkedRecords().count) ?? 0,
            "speechPermission": SFSpeechRecognizer.authorizationStatus() == .authorized]
    }
    private func start(requestPermission: Bool) {
        guard settings.enabled else { return }
        if DesktopVoiceSettings.draftIsCorrupt || DesktopVoiceSettings.parkedIsCorrupt { status = "未发送输入文件无法读取，已暂停监听并保留原文件。"; return }
        if LockScreenInput.locked && !settings.allowLocked { status = "锁屏期间已暂停"; return }
        lifecycle += 1; let expected = lifecycle
        let permission = SFSpeechRecognizer.authorizationStatus()
        if permission == .notDetermined && requestPermission {
            status = "请允许 PocketDesk 使用语音识别。"
            SFSpeechRecognizer.requestAuthorization { [weak self] _ in DispatchQueue.main.async {
                guard let self, self.lifecycle == expected else { return }; self.start(requestPermission: false)
            } }; return
        }
        guard permission == .authorized else { status = "请在系统设置中允许 PocketDesk 使用语音识别，然后重试。"; return }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")), recognizer.supportsOnDeviceRecognition else {
            status = "这台电脑的中文本地识别尚不可用，请先完成系统语音资源下载。"; return
        }
        self.recognizer = recognizer; running = true; failures = 0; receivedAudio = false
        muteUntil = 0; idleAt = now
        source = .none; keyboardLinked = false; keyboardLostAt = now; handbackPending = false
        warmAll()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.running else { return }
            self.boardMic.start { [weak self] source, samples in
                self?.boardSamples(samples, source: source)
            }
        }
        // 豆包接管正文时只能听系统默认输入设备：蓝牙键盘的 BLE 音频系统里不是一个音频设备，它听不到。
        if settings.dictationEnabled { useSystem() }
        else { audio.start(binding: settings.peripheralID.flatMap(UUID.init(uuidString:))) }
        timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in self?.tick() }; RunLoop.main.add(timer!, forMode: .common)
    }
    private func stopRecognition() {
        recognitionGeneration += 1; recognition?.cancel(); recognition = nil; request = nil
    }
    private func resetBoardSources() {
        boardHistory.removeAll(keepingCapacity: true)
        boardHistoryCount = 0
        activeBoardSource = nil
        activeBoardPeak = 0
        activeBoardAt = 0
        lockedBoardSource = nil
        // 上一轮的唤醒段计数不能带进下一轮，否则同一句“小艺”会被当成免唤醒接话。
        segmentWakeCount = 0
    }
    private func stop(preserve: Bool) {
        lifecycle += 1
        if preserve { preserveDraft() }
        cancelDictation()
        stopRecognition(); stopSpeaking(); boardMic.stop(); audio.stop(); stopMic(); running = false; receivedAudio = false
        timer?.invalidate(); timer = nil; yieldedMic = false; capturing = false; finishing = false; body = ""; prefix = ""; partial = ""
        muteUntil = 0; playbackListening = false
        source = .none; keyboardLinked = false; handbackPending = false
        resetBoardSources()
        // 已接收任务的许可由该任务终态释放，暂停收音不应中断已经获准的动作。
    }
    private func preserveDraft() {
        guard capturing, !body.isEmpty else { return }
        draft = body
        do { try DesktopVoiceSettings.saveDraft(draft) }
        catch { status = "输入仅保留在内存，保存失败；请复制后再退出。" }
    }
    /// 设备级失败才回到“需要人处理”；识别与收尾异常一律自愈，不能让监听停在保留态。
    private func fail(_ message: String) { let wasCapturing = capturing; stop(preserve: true); status = message; if wasCapturing { present(message, draft) } }
    private func recover(_ message: String) {
        recoverCount += 1
        stopRecognition(); capturing = false; finishing = false
        resetBoardSources()
        body = ""; prefix = ""; partial = ""; status = message; present(message, "")
    }
    private func beginRecognition() {
        guard running, !watcherActive, let recognizer else { return }
        stopRecognition(); idleAt = now; lastBegin = now; segmentSpoke = false; partial = ""; segmentWakeCount = 0
        let input = SFSpeechAudioBufferRecognitionRequest()
        // 锁屏时豆包输入法接管不了（输入法只能往前台焦点里打字），只能靠本机识别；本机小模型对长句
        // 明显吃亏，所以锁屏优先走系统云端识别，识别失败过就退回本机，解锁后重新试。
        input.requiresOnDeviceRecognition = !(LockScreenInput.locked && !cloudBroken)
        input.shouldReportPartialResults = true
        input.taskHint = .dictation
        input.contextualStrings = DesktopVoiceTurn.recognitionHints(wake: settings.wakeWord)
        request = input; let generation = recognitionGeneration
        recognition = recognizer.recognitionTask(with: input) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString, final = result?.isFinal ?? false
            DispatchQueue.main.async {
            guard let self, self.running, self.recognitionGeneration == generation else { return }
            if let text { self.recognized(text, final: final) }
            else if let error { self.recognitionError(error) }
        } }
    }
    /// 键盘连接/断开事实；断开后给短宽限再换电脑麦克风，否则每次重连都先在两边来回跳。
    private func link(_ linked: Bool) {
        guard running, !settings.dictationEnabled else { return }
        keyboardLinked = linked; keyboardLostAt = now
        guard source != .board else { return }
        guard !linked else {
            // 订阅一确认就切回，不等人开口；正在说的这一句仍说完再换。
            if source != .keyboard { if capturing || finishing { handbackPending = true } else { useKeyboard() } }
            return
        }
        if source == .keyboard { source = .none }
    }
    private func useSystem() {
        guard source != .system else { return }
        source = .system; handbackPending = false; status = waiting
        startMic()
    }
    private func useKeyboard() {
        guard source != .keyboard else { return }
        stopMic(); source = .keyboard; handbackPending = false; status = waiting
    }
    // ---------- 外部豆包语音优先 ----------
    func dictationShortcut(down: Bool, selected: () -> Bool) {
        guard running, source == .system, !dictationActive, !LockScreenInput.locked else { return }
        guard down ? selected() : yieldedMic else { return }
        dictationStartDeadline = now + (down ? 3 : 0.3)
        yieldMicrophone()
    }

    private func yieldMicrophone() {
        guard !yieldedMic else { return }
        yieldedMic = true
        stopMic()
        receivedAudio = false; playbackListening = false
        if capturing {
            preserveDraft()
            returnToWake()
            if !draft.isEmpty { present("输入已保留", draft) }
        } else { stopRecognition() }
        closeConversation()
        closeReplyWindow()
    }

    private func updateDictationPriority() {
        guard !dictationActive else { return }
        if source == .system, !LockScreenInput.locked, externalDictationRecording() {
            yieldMicrophone()
        } else if yieldedMic, now >= dictationStartDeadline {
            yieldedMic = false
            if source == .system { startMic() }
        }
    }

    /// 回归测试不得真的打开电脑麦克风：真机才碰音频硬件。
    private func startMic() {
        guard !yieldedMic else { return }
        #if DESKTOP_VOICE_TEST
        testMicStarts += 1
        #else
        systemMic.start()
        #endif
    }
    #if DESKTOP_VOICE_TEST
    func testDictationPriority(at time: TimeInterval, recording: Bool) {
        testTime = time
        externalDictationRecording = { recording }; updateDictationPriority()
        externalDictationRecording = { false }
    }
    #endif
    private func stopMic() {
        #if DESKTOP_VOICE_TEST
        testMicStops += 1
        #else
        systemMic.stop()
        #endif
    }
    /// 两句之间才换源；正在说的这一句仍用原麦克风说完。
    private func applyHandback() {
        if handbackPending { useKeyboard() }
    }
    // ---------- 板端收音只在句间接管，失联时不把半句交给另一支麦克风 ----------
    private func boardSamples(_ samples: [Float], source boardSource: String) {
        guard running, !yieldedMic else { return }
        // 唤醒后来自另一块板端的样本不得进入本轮：它既不能刷新收尾时钟，也不能混进豆包音频桥。
        if let lockedBoardSource, lockedBoardSource != boardSource { return }
        let peak = samples.reduce(Float(0)) { max($0, abs($1)) }
        if lockedBoardSource == nil {
            let stale = activeBoardSource == nil || now - activeBoardAt > 1.2
            if boardSource != activeBoardSource {
                // 新来源只有更响或当前来源已静默才接管；接管时重开识别器，避免唤醒前混音。
                guard stale || peak > activeBoardPeak else { return }
                activeBoardSource = boardSource
                activeBoardPeak = peak
                boardHistory.removeAll(keepingCapacity: true)
                boardHistoryCount = 0
                if source == .board { stopRecognition() }
                // 接管后的第一块声音就要进新识别流，不能被旧的 0.3 秒重建退避挡住。
                lastBegin = 0
                segmentWakeCount = 0
            } else {
                activeBoardPeak = max(activeBoardPeak, peak)
            }
            activeBoardAt = now
        }
        if source != .board {
            guard !capturing, !finishing, !dictationActive,
                  samples.contains(where: { abs($0) > 0.0001 }) else { return }
            stopMic()
            stopRecognition()
            receivedAudio = false
            handbackPending = false
            source = .board
            status = waiting
        }
        boardAt = now
        if dictationActive { appendBoardBridge(samples) } else { rememberBoard(samples) }
        consume(samples)
    }

    #if DESKTOP_VOICE_TEST
    func testBoard(_ samples: [Float], at time: TimeInterval) {
        testBoard(samples, at: time, source: "test-board")
    }
    func testBoard(_ samples: [Float], at time: TimeInterval, source: String) {
        running = true; testTime = time; boardSamples(samples, source: source)
    }
    #endif

    private func samples(_ samples: [Float], fromKeyboard: Bool) {
        guard running, !yieldedMic || fromKeyboard else { return }
        // 两路同时在线时不能混：兜底要能接上同一句话，就只能用豆包也在听的那个设备。
        if settings.dictationEnabled && fromKeyboard { return }
        if fromKeyboard {
            keyboardLinked = true; keyboardLostAt = now
            if source == .system {
                if capturing || finishing { handbackPending = true } else { useKeyboard() }
            } else if source == .none { source = .keyboard }
        }
        guard !yieldedMic else { return }
        // 只喂当前源：两路同时在线时，键盘优先，不同时收音。
        guard fromKeyboard ? source == .keyboard : source == .system else { return }
        consume(samples)
    }
    private func consume(_ samples: [Float]) {
        guard !watcherActive else { return }
        if !receivedAudio, samples.contains(where: { abs($0) > 0.0001 }) {
            receivedAudio = true; status = waiting
        }
        guard receivedAudio else { return }
        // 识别任务没立起来时不要每个音频块都重建，给 0.3 秒退避。
        if request == nil && !finishing && now - lastBegin > 0.3 { beginRecognition() }
        // 播报时仍送本地识别，但只接收新唤醒；普通回采不成为正文或声学活动。
        let feedback = now < muteUntil || speaking()
        if playbackListening && !feedback {
            stopRecognition(); beginRecognition()
        }
        playbackListening = feedback
        let energy = samples.reduce(Float(0), { $0 + $1 * $1 }) / Float(samples.count)
        if finishing && !feedback {
            // 收尾等待中又说话了：刚才只是换气，不是说完。撤销收尾继续收音，不把后半句吃掉。
            guard now - finishAt > 0.25, energy > 0.000225 else { return }
            finishing = false; stopRecognition(); beginRecognition()
        }
        if !feedback && energy > 0.000225 {
            lastActivity = now
            if capturing { lastVoice = now }; segmentSpoke = true
        }
        guard let request,
              let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: EasyInputAudioWire.sampleRate, channels: 1, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: samples.count) }
        request.append(buffer)
    }
    private func recognized(_ text: String, final: Bool) {
        if final { finalCount += 1 }
        let parts = DesktopVoiceTurn.wakeParts(text, wake: settings.wakeWord)
        let newWake = parts.count > segmentWakeCount
        // 连续对话窗口里，本地识别可能先把“小艺”吐成“小”。它不是一句可提交的话，
        // 等后续修订出完整唤醒名；最终仍只有残片就回到待唤醒，不能把“小”存进未发送记录。
        if !capturing, !newWake, DesktopVoiceTurn.isWakeFragment(text, wake: settings.wakeWord) {
            if final { stopRecognition() }
            return
        }
        let interruptedDictation = dictationActive
        if interruptedDictation {
            // 同段首个名字可能只是转写修订，只有新增的呼叫才交接输入。
            guard newWake, let latest = parts.last else {
                absorbFallback(text, final: final)
                return
            }
            let previous = [fallbackPrefix, latest.before].filter { !$0.isEmpty }.joined(separator: "，")
            body = DesktopVoiceTurn.dictated(previous, wake: settings.wakeWord)
            prefix = ""
            cancelDictation()
        }
        if (now < muteUntil || speaking()) && !newWake {
            if final { mutedDrops += 1; stopRecognition() }
            return
        }
        if final && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { emptyFinal(); return }
        if newWake, let part = parts.last {
            guard !LockScreenInput.locked || settings.allowLocked else { return }
            if !canWake() {
                guard !LockScreenInput.locked, let previous = wakeDraft() else {
                    if final { stopRecognition() }
                    return
                }
                body = previous
                guard retainTurn() else { return }
                body = ""
            }
            // 重新喊了名字就是开新话题，刚才那个问题的免唤醒窗口作废；这一轮也不再算“没喊名字”。
            closeReplyWindow(); following = false
            segmentWakeCount = parts.count
            if source == .board { lockedBoardSource = activeBoardSource }
            stopSpeaking(); muteUntil = 0; playbackListening = false
            if capturing { rewoke(part.body, previous: parts.count > 1 && !interruptedDictation ? part.before : nil) }
            else { wake(part.body) }
            if final && capturing { append(part.body, final: true) }
        } else if capturing {
            append(parts.last?.body ?? text, final: final)
        } else if replyOpen, startReply(text) {
            if final && capturing { append(text, final: true) }
        } else if conversationOpen, startFollow(text) {
            if final && capturing { append(text, final: true) }
        } else if final { stopRecognition() }
    }
    /// 连续对话窗口：自己的播报已经结束、不在锁屏、开关打开，且还没过期。
    private var conversationOpen: Bool {
        settings.followUpEnabled && now < continueUntil && now >= muteUntil && !speaking() && !LockScreenInput.locked
    }
    /// 把窗口延到“从现在（或这句播报说完）起再留几秒”；锁屏或开关关闭时不开。
    private func extendConversation(from start: TimeInterval) {
        guard settings.followUpEnabled, !LockScreenInput.locked else { return }
        continueUntil = max(continueUntil, start + DesktopVoiceTurn.continueWindow)
    }
    private func closeConversation() { continueUntil = 0 }
    /// 窗口里没喊名字就开口：像喊过名字一样开一轮（不应答、不交给豆包），提交前再判断是不是在跟它说。
    private func startFollow(_ raw: String) -> Bool {
        let text = DesktopVoiceTurn.normalize(raw, wake: settings.wakeWord).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, canWake() else { return false }
        wake(text, explicit: false)
        guard capturing else { return false }
        following = true; followCount += 1
        return true
    }
    /// 念完问题后的几秒：播报已经结束、没有新任务在跑、也不在锁屏，才把这段话当成回答。
    private var replyOpen: Bool {
        guard replyTaskID != nil else { return false }
        if now >= replyUntil { closeReplyWindow(); return false }
        return now >= muteUntil && !speaking() && taskID == nil && !LockScreenInput.locked
    }
    private func closeReplyWindow() { replyTaskID = nil; replyUntil = 0 }
    /// 不喊名字直接回答：像喊过名字一样开一轮，只是不再应答“我在”，提交时接回原任务。
    private func startReply(_ raw: String) -> Bool {
        let text = DesktopVoiceTurn.normalize(raw, wake: settings.wakeWord).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let target = replyTaskID else { return false }
        replyUntil = 0
        wake(text, explicit: false)
        guard capturing else { replyTaskID = nil; return false }
        replying = true; replyTaskID = target; replyCount += 1
        return true
    }
    private func feedback(_ phrase: String) -> TimeInterval {
        let text = DesktopVoiceTurn.feedback(phrase, wake: settings.wakeWord)
        return say(text)
    }
    private func retainTurn() -> Bool {
        guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return true }
        guard park() else { return false }
        do { try keep(body) }
        catch { status = "输入无法保存，请先复制当前内容。"; present(status, body); return false }
        return park()
    }
    /// 唤醒：名字后面直接带了话就当场接着听，不再先回一句；只喊名字才应一声。
    private func wake(_ raw: String, explicit: Bool = true) {
        let candidate = DesktopVoiceTurn.normalize(raw, wake: settings.wakeWord)
        guard park() else { return }
        beginTurn()
        usedDictation = false
        turnSource = source
        if explicit { lastWake = source }
        wakeCount += 1; failures = 0; capturing = true; finishing = false
        cloudBroken = false
        localFirstMs = -1; panelFirstMs = -1; localSubtitle = ""
        turnAt = now; lastVoice = now; bodyAt = now
        prefix = ""; partial = candidate; body = candidate
        if candidate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            ackPending = true; ackAt = now + DesktopVoiceTurn.ackDelay
        } else {
            ackPending = false
        }
        // 上一句反馈还在说就掐掉：用户已经开口了，不能让它接着念。
        stopSpeaking()
        // 剩下的静音额度只留回采尾巴：播报按字数估的静音会把人正说着的声学时钟冻住，
        // 唤醒两秒后就被当成“说完了”，豆包一松手后半句就没了。
        muteUntil = min(muteUntil, now + echoTail)
        handoffPending = false
        if body.isEmpty, settings.dictationEnabled, !LockScreenInput.locked {
            // 先不急着交给豆包：名字后面紧接着还有话（“小E开灯”）就由本机一口气听完，
            // 停顿了才交接。豆包接手时不出声，所以这段等待里也先不应答。
            handoffPending = true; handoffAt = now + DesktopVoiceTurn.oneShotGrace
            ackPending = false
        } else if !body.isEmpty { cancelDictation() }
        status = "正在听"
        present(listeningTitle, body)
    }
    /// 只喊了名字那一声之后，正文交给豆包：它按下才开，名字那句话它听不全。
    /// 本地识别继续听同一段音频，豆包没接上就顶上。
    @discardableResult private func beginDictation() -> Bool {
        dictationHint = nil
        guard settings.dictationEnabled, !LockScreenInput.locked else { return false }
        guard dictationAvailable() else { dictationHint = "正在听 · 本机（豆包未就绪）"; return false }
        if source == .board, !startBoardBridge() {
            dictationHint = "正在听 · 本机（" + (boardBridge.failure.isEmpty ? "板端音频桥不可用" : boardBridge.failure) + "）"
            return false
        }
        guard let dictationBegin, dictationBegin() else {
            if source == .board { stopBoardBridge() }
            dictationHint = "正在听 · 本机（接收框没起来）"; return false
        }
        dictationActive = true; dictationAt = now; fallbackText = ""; fallbackPrefix = ""
        dictationHeard = 0; dictationHeardAt = now
        ackPending = false; ackAt = 0
        status = "正在听 · 豆包"
        return true
    }
    private func cancelDictation() {
        guard dictationActive else { return }
        dictationActive = false; localSubtitle = ""; fallbackText = ""; fallbackPrefix = ""
        dictationCancel()
        stopBoardBridge()
    }
    /// 豆包这轮的结果：有字就用它，没字就把本地并行听的那份顶上。
    func finishDictation(_ text: String?) {
        guard dictationActive else { return }
        dictationActive = false; localSubtitle = ""
        // 收尾成功时那边已经结束了；失败也一律叫停，不能让它继续往接收框里打字。
        dictationCancel()
        stopBoardBridge()
        // 豆包从按下那一声就开始收，名字可能还在它或本地那份里；进正文前统一剥掉。
        let dictated = DesktopVoiceTurn.dictated(text ?? "", wake: settings.wakeWord)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        dictationHeard = 0
        if !dictated.isEmpty {
            usedDictation = true
            fallbackText = ""; fallbackPrefix = ""
            body = dictated; prefix = dictated; partial = ""; bodyAt = now; lastVoice = now
            status = "正在听"
            commitFinal(); return
        }
        let fallback = DesktopVoiceTurn.dictated(fallbackText, wake: settings.wakeWord)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        fallbackText = ""; fallbackPrefix = ""
        guard capturing, !fallback.isEmpty else { returnToWake(); return }
        // 豆包没接上：换成本地这份，让既有的停顿规则收尾，不把人后半句裁掉。
        body = fallback; prefix = ""; partial = ""; bodyAt = now; lastVoice = now - 0.1
        status = "正在听 · 本机"
        present(listeningTitle, body)
    }
    /// 真实输入一旦出现就永久接管本轮字幕，避免组合文字短暂清空时旧预览闪回。
    private func observePanel(_ count: Int) {
        if count > dictationHeard {
            if dictationHeard == 0 {
                panelFirstMs = Int((now - turnAt) * 1000)
                localSubtitle = ""
            }
            dictationHeard = count; dictationHeardAt = now
        }
    }
    /// 识别回调直接刷新字幕，无需等待输入法建立焦点、回放预滚和首次出字。
    private func absorbFallback(_ text: String, final: Bool) {
        let candidate = DesktopVoiceTurn.joinSegments(fallbackPrefix, text)
        if candidate != fallbackText {
            fallbackText = candidate
            if dictationHeard == 0 {
                observePanel(dictationCharacters())
                if dictationHeard == 0 {
                    let preview = DesktopVoiceTurn.dictated(candidate, wake: settings.wakeWord)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if preview != localSubtitle {
                        localSubtitle = preview
                        if localFirstMs < 0 && !preview.isEmpty { localFirstMs = Int((now - turnAt) * 1000) }
                        refreshDictationSubtitle()
                    }
                }
            }
        }
        if final { fallbackPrefix = candidate; stopRecognition(); beginRecognition() }
    }
    /// 重新呼叫是开始新输入，不是执行旧半句；旧正文与票据先入队才可替换。
    private func rewoke(_ rest: String, previous: String?) {
        rewakeCount += 1
        if let previous { body = [prefix, previous].filter { !$0.isEmpty }.joined(separator: "，") }
        guard retainTurn() else { return }
        wake(rest)
    }
    private func append(_ raw: String, final: Bool) {
        let text = DesktopVoiceTurn.normalize(raw, wake: settings.wakeWord)
        partial = text
        let next = DesktopVoiceTurn.joinSegments(prefix, text)
        if next != body { body = next; bodyAt = now; lastVoice = now }
        // 名字后面接着说了话，那声应答就不必再出了。
        if !body.isEmpty { ackPending = false }
        status = "正在听"; present(listeningTitle, body)
        if final {
            prefix = body; partial = ""
            if finishing { commitFinal(); return }
            stopRecognition()
            // 识别服务可能主动分段；最终段只累计，不把分段当作用户已说完。
            beginRecognition()
        }
    }
    private func acknowledge() {
        guard settings.ackEnabled, !dictationActive else { return }
        // 锁屏看不见屏幕，念一句应答反而把紧接着说的正文按回声丢掉（mutedDrops 就是这么涨的）。
        // 锁屏只给一声轻提示，马上继续收音，人不用等它念完再开口。
        if LockScreenInput.locked {
            playCue()
            muteUntil = max(muteUntil, now + 0.25)
            return
        }
        let phrase = DesktopVoiceTurn.ack(settings.ackPhrase, avoiding: lastAck, roll: Int.random(in: 0..<64))
        lastAck = phrase
        guard !phrase.isEmpty else { return }
        stopSpeaking()
        let duration = feedback(phrase)
        muteUntil = now + duration + echoTail
    }
    /// 锁屏应答用的极短提示音：不产生可被自己听成正文的语音。
    private func playCue() {
        guard let cue = NSSound(named: NSSound.Name("Tink")) ?? NSSound(named: NSSound.Name("Pop")) else { return }
        cue.stop(); cue.play()
    }
    private func emptyFinal() {
        emptyFinalCount += 1
        switch DesktopVoiceTurn.emptyFinal(body: body, finishing: finishing) {
        case .wake: returnToWake()
        case .commit: commitFinal()
        case .resume: stopRecognition(); beginRecognition()
        }
    }
    private func recognitionError(_ error: Error) {
        let noSpeech = (error as NSError).code == 1110
        // 云端这条路（断网、服务不可用）失败一次就退回本机，别让锁屏因为没有第二选择直接哑掉。
        if LockScreenInput.locked, !cloudBroken, !noSpeech { cloudBroken = true }
        if body.isEmpty {
            if noSpeech && !capturing { stopRecognition(); status = waiting; return }
            if capturing { returnToWake(); return }
            stopRecognition(); failures += 1
            status = failures >= 3 ? "本地语音识别暂不可用，正在重试。" : waiting
            return
        }
        if finishing { commitFinal(); return }
        if noSpeech { stopRecognition(); beginRecognition(); return }
        failures += 1
        if failures >= 3 { recover("本地语音识别暂不可用，正在重试。"); return }
        stopRecognition(); beginRecognition()
    }
    private func tick() {
        guard running else { return }
        if cloudBroken && !LockScreenInput.locked { cloudBroken = false }
        // 云端识别要联网：一直在说话却迟迟不出字，就当这条路不可用，退回本机，不让锁屏干等。
        if !cloudBroken, capturing, body.isEmpty, segmentSpoke,
           now - lastVoice < 0.6, now - turnAt > 3, LockScreenInput.locked {
            cloudBroken = true; stopRecognition(); beginRecognition()
        }
        // 豆包收尾要等语音窗关闭和文字稳定；这段静默不是 Cardputer 失联，不能抢先取消听写。
        if source == .board && !dictationActive && now - boardAt > 1.2 {
            returnToWake()
            receivedAudio = false
            if keyboardLinked && !settings.dictationEnabled { useKeyboard() } else { useSystem() }
        }
        if source != .board && DesktopVoiceTurn.wantsSystemFallback(linked: keyboardLinked, usingSystem: source == .system,
                                                silentFor: now - keyboardLostAt) { useSystem() }
        if source == .system || yieldedMic, now >= dictationCheckAt {
            dictationCheckAt = now + 0.25
            updateDictationPriority()
        }
        if ackPending {
            if !body.isEmpty { ackPending = false }
            else if now >= ackAt && now - lastVoice >= DesktopVoiceTurn.ackDelay {
                ackPending = false; acknowledge()
            }
        }
        if let id = taskID {
            if receiptPending && now >= receiptAt && !capturing && !speaking() {
                receiptPending = false
                speakReceipt()
            }
            pendingTasks.insert(id)
        }
        for id in pendingTasks {
            if let task = TaskStore.task(id: id) {
                if !capturing && id == taskID { presentTask(task) }
                if ![TaskStatus.accepted, .running, .verifying].contains(task.status) {
                    pendingTasks.remove(id)
                    if id == taskID { taskID = nil; receiptPending = false }
                    Self.permissionLock.lock(); Self.lockedPermits.remove(task.requestId); Self.permissionLock.unlock()
                    if capturing || speaking() { deferredTasks.append(task) }
                    else { presentTask(task); announce(task) }
                    if draft.isEmpty && !capturing { status = waiting }
                }
            }
        }
        if !capturing && !speaking() && !deferredTasks.isEmpty {
            let task = deferredTasks.removeFirst()
            presentTask(task)
            announce(task)
        }
        // 窗口开合时刷新待机提示：开着写“直接说就行”，过期回到“等待小E”，不留过时的状态。
        let open = conversationOpen
        if open != conversationShown, !capturing {
            conversationShown = open
            if draft.isEmpty { status = waiting }
        }
        guard capturing else {
            // 避开正在说的首个词，持续噪声最多延后五秒。
            if request != nil, now - idleAt > 40, now - lastActivity > 1 || now - idleAt > 45 {
                beginRecognition()
            }
            return
        }
        if now - turnAt > 90 { if dictationActive { finishDictation(nil) } else { commitFinal() }; return }
        if handoffPending {
            if !body.isEmpty {
                // 名字后面接着说了：一句话唤醒，本机识别听完整句，不再交给豆包。
                handoffPending = false; oneShotCount += 1
            } else if now >= handoffAt {
                handoffPending = false
                if beginDictation() { return }
                // 豆包没就绪：本机接着听，补上那声应答。
                ackPending = settings.ackEnabled; ackAt = now
                status = dictationHint ?? "正在听"
            }
        }
        // 豆包在收正文：它自己不会因为停顿就停，本地声学停顿判“说完了”再让它松手。
        if dictationActive {
            if now - dictationAt > DesktopVoiceTurn.dictationBudget { finishDictation(nil); return }
            let panel = dictationCharacters()
            observePanel(panel)
            let heard = max(fallbackText.trimmingCharacters(in: .whitespacesAndNewlines).count, panel)
            // “还在说”有两个证据：麦克风还有声音，或豆包接收框还在出字，任一个在动就不算说完。
            // 播报静音期掐掉声学那一路，豆包接管时本地也可能听不到同一只麦克风，
            // 只盯声音的话，人正说着也会被当成静默、两秒就被松手截断。
            // 板端预滚和实时包会排在播放队列里；声音真正送进 BlackHole 前不能判静默。
            let spokeAt = max(lastVoice, dictationHeardAt) + boardBridgePendingSeconds()
            // 一个字都没听到（可能还在想）就给足宽限；已经开口了就按同一套停顿规则。
            let tolerance = heard == 0 ? 6 : DesktopVoiceTurn.dictationPause(String(repeating: "字", count: heard))
            // 唤醒后一直没人说话：不抱着麦克风干等，直接回到待唤醒。
            if heard == 0, now - dictationAt > 8 { finishDictation(nil); return }
            if heard > 0, now - spokeAt >= tolerance { dictationFinishTurn() }
            return
        }
        if finishing {
            // 识别服务不给最终结果时到点按已听内容收尾，不把整条监听卡在“保留”态。
            if now - finishAt > DesktopVoiceTurn.finalizeTimeout {
                if body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { returnToWake() } else { commitFinal() }
            }
        } else if now - lastVoice >= (body.isEmpty ? 6 : DesktopVoiceTurn.silence(body)) {
            if body.isEmpty { returnToWake(); return }
            let text = DesktopVoiceTurn.command(body)
            if DesktopVoiceTurn.stableQuick(text, stableFor: now - bodyAt, quietFor: now - lastVoice,
                                           bound: MijiaQuickControl.resolve(text) != nil) {
                quickCount += 1; commitFinal(); return
            }
            finishing = true; finishAt = now; request?.endAudio()
        }
    }
    private func startBoardBridge() -> Bool {
        let history = boardHistory.flatMap { $0 }
        boardHistory.removeAll(keepingCapacity: true)
        boardHistoryCount = 0
        #if DESKTOP_VOICE_TEST
        guard testBoardBridgeStart?() ?? true else { return false }
        #else
        guard boardBridge.start() else { return false }
        #endif
        appendBoardBridge(history)
        return true
    }
    private func appendBoardBridge(_ samples: [Float]) {
        #if DESKTOP_VOICE_TEST
        if !samples.isEmpty { testBoardBridgeAppends.append(samples) }
        #else
        boardBridge.append(samples)
        #endif
    }
    private func rememberBoard(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        boardHistory.append(samples)
        boardHistoryCount += samples.count
        while boardHistoryCount > boardHistoryLimit, !boardHistory.isEmpty {
            boardHistoryCount -= boardHistory.removeFirst().count
        }
    }
    private func stopBoardBridge() {
        #if DESKTOP_VOICE_TEST
        testBoardBridgeStops += 1
        #else
        boardBridge.stop()
        #endif
    }
    private func boardBridgePendingSeconds() -> TimeInterval {
        #if DESKTOP_VOICE_TEST
        return testBoardBridgePendingSeconds
        #else
        return boardBridge.pendingSeconds
        #endif
    }
    private func returnToWake() {
        cancelDictation()
        if replying { replying = false; replyTaskID = nil }
        handoffPending = false; following = false
        stopRecognition(); capturing = false; finishing = false; body = ""; prefix = ""; partial = ""
        resetBoardSources()
        ackPending = false
        status = waiting; present("", ""); applyHandback()
    }
    /// 刚才那件事还没说热、而这句话又明摆着在追问时，才接上去；否则仍当新任务。
    private func followUpTarget(_ text: String) -> String? {
        // 刚问过他的问题，这句就是回答：不看句式，直接接回那件任务。
        if let target = answering {
            answering = nil
            if !LockScreenInput.locked, let task = TaskStore.task(id: target), task.status.acceptsFollowUp { return target }
        }
        guard !LockScreenInput.locked, !lastTaskID.isEmpty,
              now - lastTaskAt <= DesktopVoiceTurn.followUpWindow,
              DesktopVoiceTurn.followUp(text),
              let task = TaskStore.task(id: lastTaskID), task.status.acceptsFollowUp else { return nil }
        return lastTaskID
    }
    private func commitFinal() {
        let text = DesktopVoiceTurn.command(body)
        stopRecognition(); capturing = false; finishing = false; body = ""; prefix = ""; partial = ""
        resetBoardSources()
        let reply = replying ? replyTaskID : nil
        let followed = following && reply == nil
        replying = false; replyTaskID = nil; following = false; handoffPending = false
        guard !text.isEmpty else { returnToWake(); return }
        if LockScreenInput.locked, ["解锁", "解锁电脑", "帮我解锁电脑", "解锁屏幕"].contains(DesktopVoiceTurn.bare(text)) {
            respondLocally("请打开手机上的 PocketDesk，点解锁电脑并验证身份。")
            return
        }
        // 连续对话窗口里没喊名字听到的话：不像在跟它说（闲聊、旁人说话、只是应声）就当没听见，并且立刻关窗，
        // 免得一屋子人说话时它一句接一句地误接。
        let micFollow = now < micReplyUntil && ["那现在呢", "现在呢", "这次呢", "这回呢", "那这次呢", "再试试"].contains(DesktopVoiceTurn.bare(text))
        micReplyUntil = 0
        if followed && !micFollow && !DesktopVoiceTurn.addressed(text) {
            followRejects += 1; closeConversation(); returnToWake(); return
        }
        applyHandback()
        if let question = micFollow ? .source : DesktopVoiceTurn.micQuestion(text),
           question == .source || reply == nil {
            let prefix = question == .check ? "听到了，" : ""
            let phrase = turnSource == .none ? "这次没记录到收音来源" : prefix + "这句是" + turnSource.rawValue + "听到的"
            respondLocally(usedDictation ? "唤醒我的是" + turnSource.rawValue + "，后面这句是豆包听写的" : phrase)
            micReplyUntil = max(now, muteUntil) + 20
            return
        }
        // 正在等他回答时，“好的”“嗯”就是答案，不能当成闲聊吞掉；退下、别说了照常就地处理。
        if let local = DesktopVoiceTurn.local(text), reply == nil || !DesktopVoiceTurn.casual(local) {
            answer(local); return
        }
        if DesktopVoiceTurn.asksProgress(text) {
            let recent = !LockScreenInput.locked && now - lastTaskAt <= DesktopVoiceTurn.followUpWindow
            let task = recent && !lastTaskID.isEmpty ? TaskStore.task(id: lastTaskID) : nil
            respondLocally(Self.progress(task))
            return
        }
        answering = reply
        submit(text)
    }
    /// 对助手本人的话（退下、别说了、谢谢）：当场回一句，不派单、不报“搞定”。
    private func answer(_ kind: DesktopVoiceTurn.Local) {
        let phrase = DesktopVoiceTurn.reply(kind, avoiding: lastAck, roll: Int.random(in: 0..<64), wake: settings.wakeWord)
        if !phrase.isEmpty {
            lastAck = phrase
            stopSpeaking()
            let duration = feedback(phrase)
            muteUntil = now + duration + echoTail
        }
        if kind == .hush { stopSpeaking() }
        // “谢谢”“退下”“好的”是这轮对话的结束；打招呼、问它是谁则多半还有下文，留着麦克风。
        if DesktopVoiceTurn.endsConversation(kind) { closeConversation() } else { extendConversation(from: muteUntil) }
        returnToWake()
    }
    private func respondLocally(_ phrase: String) {
        stopSpeaking()
        muteUntil = now + feedback(phrase) + echoTail
        extendConversation(from: muteUntil)
        returnToWake()
    }

    static func progress(_ task: AgentTask?) -> String {
        guard let task else { return "我这边查不到最近的语音任务" }
        switch task.status {
        case .accepted: return "收到了，还没开始"
        case .running: return "还在处理，结果没出来"
        case .verifying: return "正在核对结果，还不能确定"
        case .needsInput: return DesktopVoiceTurn.spokenQuestion(task.result) ?? "还得等你确认一下"
        case .submitted: return "已经尝试提交，还没确认对方收到"
        case .failed: return DesktopVoiceTurn.spokenReason(task.error) ?? "上一件事没办成"
        case .abandoned: return "上次停止等待了，结果还不确定"
        case .succeeded: return DesktopVoiceTurn.speakable(task.result) ?? "上一条任务显示已完成"
        }
    }

    private func submit(_ text: String) {
        do {
            try keep(text)
            guard let requestID = DesktopVoiceSettings.draftRequestID() else { throw CocoaError(.fileReadCorruptFile) }
            let task: AgentTask
            if let previous = followUpTarget(text) {
                // 接着上一句说的话：接到上一件任务上，模型看得到前文，不会把“是多少”当成新话题。
                task = try continueTask(previous, text)
            } else if LockScreenInput.locked {
                // 锁屏也要能正常回话：整句照旧进任务，仍用独立临时许可；真正做不了的桌面
                // 动作由 AgentControlAuthority 在工具层逐条拒，不在这里整句拦掉。
                Self.permissionLock.lock(); Self.lockedPermits.insert(requestID); Self.permissionLock.unlock()
                do {
                    task = try TaskService.submit(subject: String(Auth.token.prefix(8)), requestId: requestID,
                        text: text, context: nil, controlSession: Self.lockedSession)
                } catch {
                    Self.permissionLock.lock(); Self.lockedPermits.remove(requestID); Self.permissionLock.unlock(); throw error
                }
            } else { task = try submitUnlocked(text, requestID) }
            taskID = task.id; pendingTasks.insert(task.id); lastTaskID = task.id; lastTaskAt = now; submittedCount += 1
            // 刚说完一件事，很可能紧接着说下一件：不用等这件办完，现在起就不必重喊名字。
            extendConversation(from: now)
            // 多数任务不会一提交就完；一秒多还没结果就先说一声，不让人干等。
            receiptPending = settings.ackEnabled
            receiptAt = now + DesktopVoiceTurn.receiptDelay
            do { try keep(""); status = "执行中" }
            catch { draft = text; status = "任务已接收，草稿清理失败；请核对结果，不会重复发送。" }
            presentTask(task)
        } catch { draft = text; try? keep(text); status = "接收结果未确认，输入已保留；重试会核对原任务。" }
    }
    func requestPhoneUnlock(taskId: String) {
        guard settings.enabled, settings.allowLocked, pendingTasks.contains(taskId),
              !capturing, LockScreenInput.locked else { return }
        if taskID == taskId { receiptPending = false }
        stopSpeaking()
        muteUntil = now + feedback("电脑锁着，请用手机打开 PocketDesk，解锁后确认继续。") + echoTail
    }

    /// 任务还在跑：先把“这就去办”说出去，完成时再报结果。
    private func speakReceipt() {
        let phrase = DesktopVoiceTurn.outcome(.receipt, avoiding: lastOutcome, roll: Int.random(in: 0..<64))
        guard !phrase.isEmpty else { return }
        lastOutcome = phrase
        stopSpeaking()
        let duration = feedback(phrase)
        muteUntil = max(muteUntil, now + duration + echoTail)
    }
    /// 模型回答还在生成，口播总括那一行已经写完：语音自己提交的任务就先念出来，不等整段收完。
    /// 正在收音时不插话（收尾时照常念）；看得见的动作本来就不出声，这里也不念。
    func speakEarly(taskId: String, line: String) {
        guard settings.ackEnabled, pendingTasks.contains(taskId), previewed[taskId] == nil,
              !capturing, !LockScreenInput.locked || settings.allowLocked,
              let phrase = DesktopVoiceTurn.summary(line) else { return }
        if let task = TaskStore.task(id: taskId), DesktopVoiceTurn.perceivable(task.text) { return }
        previewed[taskId] = phrase; previewCount += 1
        if taskID == taskId { receiptPending = false }
        lastOutcome = phrase
        stopSpeaking()
        let said = feedback(phrase)
        muteUntil = max(muteUntil, now + max(said + echoTail, Double(phrase.count) / 4.6 + 0.6 + (source == .system ? 0.4 : 0)))
        extendConversation(from: muteUntil)
    }
    /// 任务收尾时一句话反馈，像有人应了一声；有总括念总括，要他定夺就把问题问出来，没办成就说卡在哪。
    private func announce(_ task: AgentTask) {
        let early = previewed.removeValue(forKey: task.id)
        // 刚用语音说的那件事有了结果（念完或安静收尾）：从这句说完起再留几秒，接着说下一件不用重喊名字。
        defer { if task.id == lastTaskID { extendConversation(from: max(now, muteUntil)) } }
        guard settings.ackEnabled else { return }
        receiptPending = false
        // “已请求但还没确认”不是失败：用户看到应用关了，我却在报“没办成”，比不说还糟。
        let awaiting = DesktopVoiceTurn.awaiting(task.result ?? "")
        let verdict: DesktopVoiceTurn.Verdict = task.status == .succeeded ? .succeeded
            : (task.status == .needsInput || (task.status == .failed && awaiting) ? .needsInput : .failed)
        let recovery = task.recovery.map { String(describing: $0.kind) }
        let outcome: DesktopVoiceTurn.Outcome = task.status == .submitted ? .unconfirmed : DesktopVoiceTurn.outcome(verdict, answered: DesktopVoiceTurn.answered(task.result), recovery: recovery)
        // 要他定夺时先把问题本身问出来；带编号的候选不能被当成“读数”念成半句。
        let question = outcome == .needsInput && (recovery == nil || recovery == "clarification")
            ? DesktopVoiceTurn.spokenQuestion(task.result) : nil
        // 办成了且模型写了口播总括：念总括（先总后分），而不是从正文里截第一句。
        let summary = outcome == .succeeded || outcome == .answered ? DesktopVoiceTurn.summary(task.spoken) : nil
        // 流式时已经先念过同一句：不再重复。结局变了（比如最后没办成）就照常报新结论。
        if let early, early == summary { return }
        // 查到的东西就念查到的东西；“搞定了”“还没确认上”只在没有可念结论时兜底。
        // 附带条件的结果（例如只有历史读数）也照念，念完那句就够，不必再报状态。
        var spoken = question ?? summary ?? ((outcome == .succeeded || outcome == .answered)
            ? DesktopVoiceTurn.speakable(task.result) : nil)
        if task.status == .submitted { spoken = Self.progress(task) }
        if spoken == nil, outcome != .succeeded, outcome != .answered,
           DesktopVoiceTurn.hasNumber(task.result ?? "") {
            spoken = DesktopVoiceTurn.speakable(task.result)
        }
        // 他能立刻看见的事，办成了就不吭声；只有失败或要他定夺时才说话。
        if DesktopVoiceTurn.perceivable(task.text), outcome == .succeeded, source != .board { return }
        // 还是没有可念的：失败念原因、长回答念第一句结论，都挑不出才用固定短句。
        if spoken == nil {
            spoken = DesktopVoiceTurn.conversational(outcome, recovery: recovery,
                                                                 result: task.status == .failed ? (task.error ?? task.result) : task.result)
        }
        let phrase = spoken ?? DesktopVoiceTurn.outcome(outcome, avoiding: lastOutcome, roll: Int.random(in: 0..<64))
        lastOutcome = phrase
        stopSpeaking()
        let said = feedback(phrase)
        // 没有精确时长时按中文每秒 4.6 字保守估计，宁可比实际多静默一会儿。
        let estimate = Double(phrase.count) / 4.6 + 0.6 + (source == .system ? 0.4 : 0)
        muteUntil = now + max(said + echoTail, estimate)
        // 刚把问题问出口：接下来几秒他直接回答就行，不用再喊一次名字。锁屏时不开，免得旁人随口一句就接上。
        if let question, phrase == question, !LockScreenInput.locked, task.status.acceptsFollowUp {
            replyTaskID = task.id
            replyUntil = muteUntil + DesktopVoiceTurn.replyWindow
        }
    }
    private var asrMode: String {
        guard running else { return "-" }
        return (LockScreenInput.locked && !cloudBroken) ? "cloud" : "on-device"
    }
    private func keep(_ text: String) throws { try DesktopVoiceSettings.saveDraft(text); draft = text }
    /// 上一轮失败留下的草稿不再挡住新一轮收音；原文与票据挪到较早未发送槽，仍可幂等发送。
    @discardableResult private func park() -> Bool {
        guard !draft.isEmpty else { return true }
        guard let record = DesktopVoiceSettings.draftRecord() else {
            status = "上一条输入无法读取，请先核对。"; return false
        }
        do {
            try DesktopVoiceSettings.saveParked(record)
            try keep(""); parked = DesktopVoiceSettings.parked(); return true
        } catch {
            parked = DesktopVoiceSettings.parked(); status = "上一条输入未能保存，已保留原文。"
            present(status, draft); return false
        }
    }
    func sendDraft() throws {
        guard !LockScreenInput.locked, taskID == nil, !draft.isEmpty else { throw CocoaError(.userCancelled) }
        let text = draft
        // 明确点发送才清草稿；提交失败保留原文与本次意图。
        guard let requestID = DesktopVoiceSettings.draftRequestID() else { throw CocoaError(.fileReadCorruptFile) }
        let task = try submitUnlocked(text, requestID)
        taskID = task.id; pendingTasks.insert(task.id)
        do { try keep("") }
        catch { draft = text; status = "任务已接收，草稿清理失败；请核对结果，不会重复发送。" }
        presentTask(task)
        if settings.enabled && !running { start(requestPermission: false) }
    }
    private var watcherActive = false

    func acquireWatcher() -> Bool {
        guard !watcherActive, !capturing, !finishing, !dictationActive,
              !externalDictationRecording(), !LockScreenInput.locked else { return false }
        watcherActive = true
        stopRecognition()
        return true
    }

    func releaseWatcher() {
        watcherActive = false
        lastBegin = 0
    }

    func submitWatcher(_ text: String) throws {
        guard !LockScreenInput.locked, canWake(), !capturing, taskID == nil, draft.isEmpty,
              !externalDictationRecording(), !text.isEmpty else { throw CocoaError(.userCancelled) }
        let task = try submitUnlocked(text, UUID().uuidString)
        taskID = task.id; pendingTasks.insert(task.id); lastTaskID = task.id; lastTaskAt = now; submittedCount += 1
        presentTask(task)
        if settings.enabled && !running { start(requestPermission: false) }
    }
    func sendParked() throws {
        guard !LockScreenInput.locked, let record = DesktopVoiceSettings.parkedRecord() else { throw CocoaError(.userCancelled) }
        let task = try submitUnlocked(record.text, record.requestID)
        taskID = task.id; pendingTasks.insert(task.id); lastTaskID = task.id; lastTaskAt = now; submittedCount += 1
        try DesktopVoiceSettings.saveParked(nil); parked = DesktopVoiceSettings.parked()
        presentTask(task)
        if settings.enabled && !running { start(requestPermission: false) }
    }
    func discardParked() throws {
        try DesktopVoiceSettings.saveParked(nil); parked = DesktopVoiceSettings.parked()
    }
    func discardDraft() throws { guard taskID == nil else { throw CocoaError(.userCancelled) }; try keep(""); if settings.enabled { retry() } }
    @objc private func willSleep() { stop(preserve: true); status = "电脑睡眠期间已暂停" }
    @objc private func didWake() { if settings.enabled { start(requestPermission: false) } }
    @objc private func locked() { closeConversation(); closeReplyWindow(); if !settings.allowLocked { stop(preserve: true); status = "锁屏期间已暂停" } }
    @objc private func unlocked() { if !running && settings.enabled { start(requestPermission: false) } }
    @objc private func willTerminate() { stop(preserve: true) }
}
