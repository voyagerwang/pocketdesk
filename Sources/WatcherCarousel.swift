/**
 * [INPUT]: 已认证滚轮方向、确认事件及 NSWorkspace 的可见应用。
 * [OUTPUT]: 无焦点毛玻璃预览、所选名称和显式激活回执。
 * [POS]: WatcherDesktop 的主线程视图，单轮冻结顺序，超时仅撤销。
 * [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
 */
import AppKit

final class WatcherCarousel {
    private let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 476, height: 154),
                                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    private let title = NSTextField(labelWithString: "")
    private var apps = [NSRunningApplication]()
    private var icons = [NSImageView]()
    private var index = 0
    private var timeout: Timer?

    init() {
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.level = .floating
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let glass = NSVisualEffectView(frame: panel.contentView!.bounds)
        glass.material = .hudWindow
        glass.state = .active
        glass.wantsLayer = true
        glass.layer?.cornerRadius = 28
        glass.layer?.masksToBounds = true
        panel.contentView = glass
        title.alignment = .center
        title.font = .systemFont(ofSize: 15, weight: .medium)
        title.frame = NSRect(x: 28, y: 14, width: 420, height: 22)
        glass.addSubview(title)
    }

    func step(_ delta: Int) -> String {
        let fresh = apps.isEmpty
        if fresh {
            let workspace = NSWorkspace.shared
            apps = workspace.runningApplications.filter {
                $0.activationPolicy == .regular && !$0.isTerminated && $0 != .current
            }
            guard !apps.isEmpty else { return "无可用应用" }
            index = apps.firstIndex(where: { $0 == workspace.frontmostApplication }) ?? 0
            icons = apps.map { app in
                let icon = NSImageView()
                icon.image = app.icon
                icon.imageScaling = .scaleProportionallyUpOrDown
                icon.wantsLayer = true
                panel.contentView?.addSubview(icon)
                return icon
            }
            layout(false)
            let bounds = NSScreen.main?.visibleFrame ?? .zero
            panel.setFrameOrigin(NSPoint(x: bounds.midX - 238, y: bounds.midY - 77))
            panel.orderFrontRegardless()
        }
        index = (index + delta + apps.count) % apps.count
        layout(!NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        timeout?.invalidate()
        timeout = Timer.scheduledTimer(withTimeInterval: 5, repeats: false) { [weak self] _ in self?.hide() }
        return title.stringValue
    }

    private func layout(_ animate: Bool) {
        title.stringValue = apps[index].localizedName ?? "App"
        NSAnimationContext.runAnimationGroup { context in
            context.duration = animate ? 0.16 : 0
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            for (i, icon) in icons.enumerated() {
                var offset = i - index
                if offset > apps.count / 2 { offset -= apps.count }
                if offset < -apps.count / 2 { offset += apps.count }
                let size: CGFloat = offset == 0 ? 86 : abs(offset) == 1 ? 66 : 52
                let x = 238 + CGFloat(offset) * 88
                let rect = NSRect(x: x - size / 2, y: 91 - size / 2, width: size, height: size)
                let wrap = abs(icon.frame.midX - x) > 130
                if wrap || !animate { icon.frame = rect }
                else { icon.animator().frame = rect }
                icon.animator().alphaValue = abs(offset) > 2 ? 0 : offset == 0 ? 1 : 0.62
            }
        }
    }

    func confirm() -> String {
        guard apps.indices.contains(index), !LockScreenInput.locked else { hide(); return "请先滚动" }
        let app = apps[index]
        let name = app.localizedName ?? "App"
        hide()
        guard !app.isTerminated else { return "切换失败" }
        if app.activate() { return name }
        // 已运行的应用 activate 返回 false 时，用工作区打开把窗口切到前面。
        if let url = app.bundleURL, NSWorkspace.shared.open(url) { return name }
        WatcherLog.write("切换失败: \(name) activate=false open=false")
        return "切换失败"
    }

    func hide() {
        timeout?.invalidate()
        panel.orderOut(nil)
        icons.forEach { $0.removeFromSuperview() }
        icons.removeAll()
        apps.removeAll()
    }
}
