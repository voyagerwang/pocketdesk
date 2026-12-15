/**
 * [INPUT]: AgentRunner 的明确片名、授权闭包，AppKit 屏幕身份、AX 窗口、ScreenCaptureKit 单窗口图像与 InputExecutor 串行按键。
 * [OUTPUT]: 只处理已安装的 Guazi Media，按外屏几何核实全屏，定位搜索栏并回读片名后才提交搜索。
 * [POS]: 本机媒体应用适配器，截图仅在内存分析，不向网页工具或模型提供窗口内容。
 * [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
 */
import AppKit
import ScreenCaptureKit

enum GuaziMedia {
    static let bundleID = "com.qinghai.desktop.mediaPlayer"
    typealias Finish = (String, Bool) -> Void
    static var run: (String, String?, @escaping () -> Bool, @escaping Finish) -> Void = { _,_,_,done in
        done("瓜子影视控制暂不可用。", false)
    }

    // ---- 只接受明确的单条搜索，不把后续操作拼进片名 ----
    static func query(_ text: String) -> String? {
        let pattern = #"^\s*(?:请|帮我|请帮我|麻烦你)?\s*(?:打开|启动|在|去|用|进入)?\s*(?:瓜子影视|Guazi\s*Media)\s*(?:里面|里|中|上)?[，,。\s]*(?:帮我|然后|并)?(?:搜索|搜一下|搜搜|查找|搜)(?:一下)?\s*(.+?)\s*[。！!]?\s*$"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        var title = String(text[range]).trimmingCharacters(in: .whitespaces)
        if title.hasPrefix("《") && title.hasSuffix("》") { title = String(title.dropFirst().dropLast()) }
        guard !title.isEmpty, title.count <= 64,
              title.rangeOfCharacter(from: .controlCharacters.union(CharacterSet(charactersIn: "《》；;，,。！？?"))) == nil,
              !["然后","并且","并播放","再打开","并打开","并关闭","并全屏"].contains(where: title.contains) else { return nil }
        return title
    }

    static func display() -> (frame: CGRect, external: Bool)? {
        let read = { () -> (CGRect, Bool)? in
            guard let primary = NSScreen.screens.first else { return nil }
            let external = NSScreen.screens.filter { screen in
                guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return false }
                return CGDisplayIsBuiltin(id.uint32Value) == 0
            }
            let screen = external.first(where: { $0 !== primary }) ?? external.first ?? primary
            let f = screen.frame
            return (CGRect(x: f.minX, y: primary.frame.maxY - f.maxY, width: f.width, height: f.height), !external.isEmpty)
        }
        return Thread.isMainThread ? read() : DispatchQueue.main.sync(execute: read)
    }

    static func wait(_ seconds: Double, _ check: () -> Bool) -> Bool {
        let end = ProcessInfo.processInfo.systemUptime + seconds
        repeat {
            if check() { return true }
            Thread.sleep(forTimeInterval: 0.08)
        } while ProcessInfo.processInfo.systemUptime < end
        return check()
    }

    static func mainWindow(_ app: NSRunningApplication) -> AXUIElement? {
        let windows = AgentDesktopActions.windows(app).filter {
            guard let r = DesktopWindowLayout.axRect($0) else { return false }
            return r.width >= 600 && r.height >= 350
        }
        return windows.count == 1 ? windows.first : nil
    }

    static func arrange(_ window: AXUIElement, frame: CGRect, valid: () -> Bool) -> Bool {
        func full() -> Bool { DesktopMenuActions.attribute(window, "AXFullScreen") as? Bool == true }
        func placed() -> Bool {
            guard let r = DesktopWindowLayout.axRect(window) else { return false }
            return DesktopWindowLayout.matches(r, frame)
        }
        func set(_ key: String, _ value: CFTypeRef) -> Bool {
            valid() && AXUIElementSetAttributeValue(window, key as CFString, value) == .success
        }
        if DesktopMenuActions.attribute(window, kAXMinimizedAttribute) as? Bool == true {
            guard set(kAXMinimizedAttribute, kCFBooleanFalse) else { return false }
        }
        if full() && placed() { return true }
        if full() {
            guard set("AXFullScreen", kCFBooleanFalse), wait(2, { !full() }) else { return false }
            Thread.sleep(forTimeInterval: 0.65)
        }
        guard let r = DesktopWindowLayout.axRect(window) else { return false }
        var point = CGPoint(x: frame.minX + max(0,(frame.width-r.width)/2), y: frame.minY + max(0,(frame.height-r.height)/2))
        guard let position = AXValueCreate(.cgPoint, &point), set(kAXPositionAttribute, position),
              wait(1, { DesktopWindowLayout.axRect(window).map { frame.contains(CGPoint(x: $0.midX,y: $0.midY)) } == true }) else { return false }
        if set("AXFullScreen", kCFBooleanTrue), wait(2, { full() && placed() }) { return true }
        // 有些版本只接受铺满，只有实测覆盖整屏才能报成功。
        guard !full() else { return false }
        var origin = frame.origin, size = frame.size
        guard let p = AXValueCreate(.cgPoint,&origin), let s = AXValueCreate(.cgSize,&size),
              set(kAXPositionAttribute,p), set(kAXSizeAttribute,s) else { return false }
        return wait(1, placed)
    }

    // ---- 从 G U A Z I 深色标题栏寻找长条输入框，避免按固定屏幕坐标点击 ----
    static func searchPoint(_ image: CGImage, frame: CGRect) -> CGPoint? {
        let w = image.width, h = image.height
        guard w >= 600, h >= 350 else { return nil }
        guard let ctx = CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:w,
                                  space:CGColorSpaceCreateDeviceGray(),bitmapInfo:0) else { return nil }
        ctx.draw(image,in:CGRect(x:0,y:0,width:w,height:h))
        guard let pixels = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        var best: Range<Int> = 0..<0, row = 0
        for y in 15...85 {
            var start = 0
            for x in 0..<(w-1) {
                let value = Int(pixels[y*w+x])
                if value < 47 || value > 100 {
                    if x-start > best.count, start > 125, x-start >= 185, x-start < 550,
                       Int(pixels[y*w+start-10])+12 < Int(pixels[y*w+start+10]) {
                        best = start..<x; row = y
                    }
                    start = x+1
                }
            }
        }
        guard !best.isEmpty else { return nil }
        let x = best.lowerBound + 25
        var top = row, bottom = row
        while top > 0 && (47...100).contains(pixels[(top-1)*w+x]) { top -= 1 }
        while bottom < 100 && (47...100).contains(pixels[(bottom+1)*w+x]) { bottom += 1 }
        guard (26...55).contains(bottom-top), top > 2 else { return nil }
        return CGPoint(x:frame.minX+CGFloat(best.lowerBound+best.count/2),y:frame.minY+CGFloat(top+bottom)/2)
    }

    @available(macOS 14.0, *)
    static func locate(_ pid: pid_t, frame: CGRect) async -> CGPoint? {
        guard CGPreflightScreenCaptureAccess(),
              let content = try? await SCShareableContent.excludingDesktopWindows(false,onScreenWindowsOnly:true) else { return nil }
        let windows = content.windows.filter { $0.owningApplication?.processID == pid && DesktopWindowLayout.matches($0.frame,frame) }
        guard windows.count == 1, let target = windows.first else { return nil }
        let config = SCStreamConfiguration()
        config.width = Int(frame.width); config.height = Int(frame.height)
        config.showsCursor = false; config.ignoreShadowsSingleWindow = true
        let filter = SCContentFilter(desktopIndependentWindow: target)
        guard let image = try? await SCScreenshotManager.captureImage(contentFilter:filter, configuration:config) else { return nil }
        return searchPoint(image, frame:frame)
    }
}

extension GuaziMedia {
    // ---- 串行输入队列负责焦点和剪贴板，异步捕获只返回窗口内坐标 ----
    static func perform(path: String, query: String?, authorized: @escaping () -> Bool,
                        click: (CGPoint) -> Bool, key: (CGKeyCode, CGEventFlags) -> Bool,
                        done: @escaping Finish) {
        guard authorized(), LockScreenInput.state == "unlocked", Bundle(path:path)?.bundleIdentifier == bundleID else {
            done("未打开：请确认瓜子影视已安装且电脑已解锁。",false); return
        }
        guard case .success = AppOperator.open(path) else { done("未打开：瓜子影视启动失败。",false); return }
        var pair: (NSRunningApplication, AXUIElement)?
        _ = wait(6) {
            guard let app = NSRunningApplication.runningApplications(withBundleIdentifier:bundleID)
                .first(where: { $0.bundleURL?.path == path && $0.isActive }), let window = mainWindow(app) else { return false }
            pair = (app,window); return true
        }
        guard let (app,window) = pair, let screen = display() else {
            done("已请求打开瓜子影视，未确认主窗口。请检查辅助功能权限。",false); return
        }
        func valid() -> Bool {
            authorized() && !app.isTerminated && LockScreenInput.state == "unlocked" &&
            mainWindow(app).map { CFEqual($0,window) } == true
        }
        let full = arrange(window,frame:screen.frame,valid:valid)
        let status = full ? (screen.external ? "瓜子影视已在扩展屏全屏打开。" : "未连接扩展屏，瓜子影视已在当前屏幕全屏打开。") :
            "瓜子影视已打开，但未确认全屏位置。"
        guard let query else { done(status,full); return }
        guard #available(macOS 14.0,*), valid(), let frame = DesktopWindowLayout.axRect(window) else {
            done(status+"未能定位搜索框。",false); return
        }
        Thread.sleep(forTimeInterval:0.7)
        let pid = app.processIdentifier
        let result = Location()
        Task {
            let point = await locate(pid, frame:frame)
            result.point = point
            result.ready.signal()
        }
        guard result.ready.wait(timeout:.now()+5) == .success, let point = result.point else {
            done(status+"没找到搜索框，请确认瓜子影视首页可见且已允许屏幕录制。",false); return
        }
        func focused() -> Bool {
            valid() && app.isActive && InputFocus.focusedApplicationPID() == pid &&
                DesktopWindowLayout.axRect(window).map { DesktopWindowLayout.matches($0,frame) } == true
        }
        var hit: AXUIElement?, owner: pid_t = 0
        guard focused(), AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(),Float(point.x),Float(point.y),&hit) == .success,
              let hit, AXUIElementGetPid(hit,&owner) == .success, owner == pid, click(point) else {
            done(status+"搜索框被遮挡或焦点变化，未输入片名。",false); return
        }
        Thread.sleep(forTimeInterval:0.3)
        guard focused(), key(0,.maskCommand), pasteAndVerify(query,key:key,focused:focused) else {
            done(status+"未确认搜索框里的片名，没有提交搜索。",false); return
        }
        guard focused(), key(36,[]) else { done(status+"片名已填入，未提交搜索。",false); return }
        done(status+"已在应用内提交《"+query+"》的搜索。",full)
    }

    private final class Location: @unchecked Sendable {
        let ready = DispatchSemaphore(value:0)
        var point: CGPoint?
    }

    private static func pasteAndVerify(_ query: String, key: (CGKeyCode,CGEventFlags)->Bool, focused: ()->Bool) -> Bool {
        let board = NSPasteboard.general
        let original = board.changeCount
        let saved = (board.pasteboardItems ?? []).map { item -> NSPasteboardItem in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType:type) { copy.setData(data,forType:type) }
            }
            return copy
        }
        guard focused(), board.changeCount == original else { return false }
        var stamp = board.clearContents()
        defer {
            if board.changeCount == stamp {
                board.clearContents()
                if !saved.isEmpty { board.writeObjects(saved) }
            }
        }
        guard board.setString(query,forType:.string) else { return false }
        stamp = board.changeCount
        guard focused(), board.changeCount == stamp, key(9,.maskCommand) else { return false }
        Thread.sleep(forTimeInterval:0.35)
        guard focused(), board.changeCount == stamp, key(0,.maskCommand) else { return false }
        Thread.sleep(forTimeInterval:0.12)
        guard focused(), board.changeCount == stamp, key(8,.maskCommand),
              wait(0.8,{ board.changeCount != stamp && board.string(forType:.string) == query }) else { return false }
        stamp = board.changeCount
        return true
    }
}
