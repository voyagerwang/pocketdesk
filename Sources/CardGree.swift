/**
 * [INPUT]: 本机小 E 单句、任务控制许可、CardGreeLAN 绑定路径与无线配对、私有 USB 序列号绑定和 CardGree/1 串口回执。
 * [OUTPUT]: 温度越界就地提示，模式和温度单句仅确认红外已发送，发送前失败和未知回执分别结算，失联不重试，不把空调实际状态当成已知。
 * [POS]: AgentRunner 本机设备快路，与米家插座分离；只对已绑定的开发板写入白名单命令。
 * [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
 */
import Foundation
import IOKit
import Darwin

enum CardGree {
    static let queue = DispatchQueue(label: "dev.voicedeck.cardgree")
    static let binding = CardGreeLAN.binding

    enum Intent: Equatable {
        case send(String)
        case outsideRange
    }

    static func intent(_ text: String) -> Intent? {
        let s = text.components(separatedBy: .whitespacesAndNewlines).joined()
            .trimmingCharacters(in: CharacterSet(charactersIn: "。！!，,"))
        let start = #"^(?:请|麻烦)?(?:你)?(?:帮我|给我)?(?:把|将)?"#
        let target = #"(?:格力)?空调(?:，|,)?"#
        let end = #"(?:一下)?(?:吧)?$"#
        func matches(_ pattern: String) -> Bool {
            s.range(of: start + pattern + end, options: .regularExpression) != nil
        }
        for (verb, cmd) in [("打开|开启|开机|开","GON"), ("关掉|关闭|关机|关","GOFF")] {
            let action = "(?:" + verb + ")"
            if matches(action + "(?:一下)?" + target) || matches(target + action) { return .send(cmd) }
        }
        let change = "(?:调到|调成|调为|调至|设置成|设置为|设为|设成|切换到|切换成|切到|换成|改成|改为|开到|开成|打开|开启|开)"
        for (mode, cmd) in [("制冷","GCOOL"), ("制热","GHEAT"), ("除湿","GDRY")] {
            let value = mode + "(?:模式)?"
            if matches(target + "(?:的?模式)?" + change + "?" + value)
                || matches(change + target + "(?:的)?" + value) { return .send(cmd) }
        }
        let pattern = start + target + "(?:的?温度)?" + change + "?" +
            #"([0-9]{1,3}|[零一二三四五六七八九十]{1,3})(?:度|摄氏度|℃|°C)"# + end
        guard let m = try? NSRegularExpression(pattern: pattern).firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
              let range = Range(m.range(at: 1), in: s) else { return nil }
        let value = String(s[range])
        let digits = Array("零一二三四五六七八九")
        for n in 16...30 {
            let cn = (n < 20 ? "" : String(digits[n / 10])) + "十" + (n % 10 == 0 ? "" : String(digits[n % 10]))
            if String(n) == value || cn == value { return .send("GT\(n)") }
        }
        return .outsideRange
    }

    static func port(_ serial: String) -> String? {
        var iter: io_iterator_t = 0
        guard !serial.isEmpty, IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOSerialBSDClient"), &iter) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iter) }
        while case let service = IOIteratorNext(iter), service != 0 {
            defer { IOObjectRelease(service) }
            func property(_ name: String) -> Any? {
                IORegistryEntrySearchCFProperty(service, kIOServicePlane, name as CFString, nil,
                    IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents))
            }
            if property("USB Serial Number") as? String == serial,
               property("idVendor") as? Int == 0x303a, property("idProduct") as? Int == 0x1001,
               let path = property("IOCalloutDevice") as? String, path.hasPrefix("/dev/cu.usbmodem") { return path }
        }
        return nil
    }

    static func exchange(_ fd: Int32, _ cmd: String, expected: String) -> Bool {
        let bytes = Array(("!" + cmd + "\n").utf8)
        guard write(fd, bytes, bytes.count) == bytes.count else { return false }
        var data = [UInt8](), buffer = [UInt8](repeating: 0, count: 128)
        let deadline = ProcessInfo.processInfo.systemUptime + 1.2
        while ProcessInfo.processInfo.systemUptime < deadline && data.count < 1024 {
            let count = read(fd, &buffer, buffer.count)
            if count > 0 {
                data += buffer.prefix(count)
                if String(decoding: data, as: UTF8.self).split(whereSeparator: { $0.isNewline }).contains(Substring(expected)),
                   data.last == 10 { return true }
            } else if count < 0 && errno != EAGAIN && errno != EINTR { return false }
            usleep(12000)
        }
        return false
    }

    static func send(_ cmd: String, serial: String, allowed: () -> Bool) -> CardGreeLAN.Receipt {
        guard allowed() else { return .failed("控制许可已失效，未发送。") }
        if let result = CardGreeLAN.send(cmd, allowed: allowed) { return result }
        guard let path = port(serial) else { return .failed("没能连接格力遥控板，请检查 Wi-Fi 或 USB 连接。") }
        let fd = open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard fd >= 0 else { return .failed("遥控板串口无法打开。") }
        defer { close(fd) }
        var saved = termios()
        guard tcgetattr(fd, &saved) == 0 else { return .failed("无法读取串口配置。") }
        var raw = saved
        cfmakeraw(&raw)
        cfsetspeed(&raw, speed_t(B115200))
        guard tcsetattr(fd, TCSAFLUSH, &raw) == 0 else { return .failed("无法配置遥控板。") }
        defer { tcsetattr(fd, TCSANOW, &saved) }
        guard exchange(fd, "G?", expected: "CardGree/1") else { return .failed("遥控板未就绪，未发送空调指令。") }
        guard allowed() else { return .failed("控制许可已失效，未发送。") }
        guard exchange(fd, cmd, expected: "TX " + cmd) else { return .unknown("遥控板没有回执，请核对空调状态。") }
        return .sent("已发出格力空调红外指令。")
    }
}

extension AgentRunner {
    static func cardGreeOutcome(_ receipt: CardGreeLAN.Receipt) -> Outcome {
        switch receipt {
        case .sent(let text):
            return Outcome(content: text, usage: .zero, error: nil, pages: [], rounds: 0, drifted: false)
        case .failed(let reason):
            return Outcome(content: nil, usage: .zero, error: reason, pages: [], rounds: 0, drifted: false,
                           recovery: .init(kind: .executionFailure))
        case .unknown(let reason):
            return Outcome(content: reason, usage: .zero, error: nil, pages: [], rounds: 0, drifted: false,
                           needsInput: true, recovery: .init(kind: .unconfirmed))
        }
    }

    static func tryCardGree(_ task: AgentTask, completion: @escaping (Outcome) -> Void) -> Bool {
        guard task.attempt == 1, task.supplementCount == 0, task.context == nil,
              task.transcript?.isEmpty != false,
              SpriteDesktopInput.authorizes(task) || DesktopVoice.lockedTask(task),
              let intent = CardGree.intent(task.text),
              let serial = try? String(contentsOf: CardGree.binding, encoding: .utf8)
                  .trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        guard case let .send(cmd) = intent else {
            completion(cardGreeOutcome(.failed("遥控板支持 16 到 30 度，请换个温度。没有发送指令。")))
            return true
        }
        CardGree.queue.async {
            let result = CardGree.send(cmd, serial: serial) {
                canControl(task.id) && TaskStore.task(id: task.id)?.attempt == task.attempt
            }
            completion(cardGreeOutcome(result))
        }
        return true
    }
}
