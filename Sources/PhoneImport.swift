// [INPUT]: SwiftUI、IOKit 设备列表与 PhoneAlbum 分页预览、PhoneArchive 批量备份
// [OUTPUT]: 按修改日分组与常用相册入口、跨页勾选与可选删除确认、手机导入面板、目录偏好与按设备绑定的自动导入
// [POS]: 用户交互入口，非绑定设备仅按页浏览，写入前由传输层核对绑定
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
#if canImport(PhoneMTP)
import PhoneMTP
import SwiftUI
import IOKit

private func usbDevices() -> Set<UInt64> {
    var iterator: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault,IOServiceMatching("IOUSBHostDevice"),&iterator) == 0 else { return [] }
    defer { IOObjectRelease(iterator) }
    var result = Set<UInt64>()
    while true {
        let item = IOIteratorNext(iterator)
        if item == 0 { return result }
        var id: UInt64 = 0
        IORegistryEntryGetRegistryEntryID(item,&id)
        result.insert(id)
        IOObjectRelease(item)
    }
}


final class PhoneImport: NSObject, ObservableObject, NSWindowDelegate {
    static let shared = PhoneImport()
    private let queue = DispatchQueue(label:"dev.voicedeck.import", qos:.utility)
    private var window: NSWindow?
    private var timer: Timer?
    private let defaults = UserDefaults(suiteName:"local.yz.PhotoPort")!
    @Published var folder: String { didSet { defaults.set(folder,forKey:"folder") } }
    @Published var photo: Bool { didSet { defaults.set(photo,forKey:"photo") } }
    @Published var video: Bool { didSet { defaults.set(video,forKey:"video") } }
    @Published var pictures: Bool { didSet { defaults.set(pictures,forKey:"pictures") } }
    @Published var movies: Bool { didSet { defaults.set(movies,forKey:"movies") } }
    @Published var download: Bool { didSet { defaults.set(download,forKey:"download") } }
    @Published var bound: String { didSet { defaults.set(bound,forKey:"bound") } }
    private override init() {
        folder = defaults.string(forKey:"folder") ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures/手机相册").path
        photo = defaults.object(forKey:"photo") as? Bool ?? true
        video = defaults.object(forKey:"video") as? Bool ?? true
        pictures = defaults.bool(forKey:"pictures")
        movies = defaults.bool(forKey:"movies")
        download = defaults.bool(forKey:"download")
        bound = defaults.string(forKey:"bound") ?? ""
        super.init()
        deleteAfter = defaults.bool(forKey:"deleteSelectedAfterImport")
        queue.async { LIBMTP_Init() }
    }
    func monitor() {
        known = usbDevices()
        if !bound.isEmpty { retry = 3 }
        timer = Timer.scheduledTimer(withTimeInterval:3,repeats:true) { _ in PhoneImport.shared.check() }
    }
    @objc func openPanel() {
        guard !LockScreenInput.locked else { return }
        present()
        if job == nil && entries.isEmpty && !browsing { browse(fresh:true) }
    }
    private func present(activate: Bool = true) {
        if window == nil {
            let panel = NSWindow(contentViewController:NSHostingController(rootView:ImportPanel(model:self)))
            panel.title = "PocketDesk · 从手机导入"
            panel.styleMask = [.titled,.closable,.miniaturizable]
            panel.isReleasedWhenClosed = false
            panel.delegate = self
            panel.center()
            window = panel
        }
        if activate {
            NSApp.activate(ignoringOtherApps:true)
            window?.makeKeyAndOrderFront(nil)
        } else { window?.orderFront(nil) }
    }
    static func handle(_ task: AgentTask, completion: @escaping (AgentRunner.Outcome)->Void) -> Bool {
        guard task.attempt == 1, task.supplementCount == 0, task.context == nil,
              task.transcript?.isEmpty != false, SpriteDesktopInput.authorizes(task) else { return false }
        let words = DesktopVoiceTurn.dictated(task.text,wake:DesktopVoiceSettings.load().wakeWord)
            .filter { !$0.isWhitespace && !"，,。！!.".contains($0) }
        let media = "手机(?:里|上)?的?(?:照片和视频|照片|相片|视频|相册)"
        guard words.range(of:"^(?:请)?(?:帮我)?(?:(?:把)?"+media+"(?:都|全部)?(?:导出|导入|备份)|(?:导出|导入|备份)"+media+")(?:来|出来|一下|到电脑)?[吧呗]?$",options:.regularExpression) != nil else { return false }
        DispatchQueue.main.async {
            let ok = SpriteDesktopInput.authorizes(task) && AgentRunner.canControl(task.id) && TaskStore.task(id:task.id)?.attempt == task.attempt
            let started = ok && shared.job == nil && shared.selected.isEmpty
            if started {
                shared.present()
                shared.start(true, types:(!words.contains("视频") || words.contains("照片"),words.contains("视频") || words.contains("相册")))
            }
            completion(.init(content:started ? "已开始检查手机，导入进度请看 PocketDesk。" : nil,usage:.zero,error:started ? nil : (ok ? "请先完成当前的手机文件选择或导入。" : "任务已取消或电脑已锁定。"),pages:[],rounds:0,drifted:false))
        }
        return true
    }
    @Published var known = Set<UInt64>()
    @Published var token = ""
    @Published var status = "正在检测 USB 设备…"
    @Published var title = "手机相册"
    @Published var job: Progress?
    @Published var retry = 0

    // album 的创建、访问和释放均在串行队列，界面只保留当前页和跨页选择。
    private var album: PhoneAlbum?
    private var loading: Progress?
    @Published var browsing = false
    @Published var path = "DCIM/Camera"
    @Published var pages = [0]
    @Published var next: Int?
    @Published var entries = [PhoneAlbum.Entry]()
    @Published var thumbnails = [UInt32:CGImage]()
    @Published var selected = [UInt32:PhoneAlbum.Entry]()
    @Published var imported = Set<UInt32>()
    @Published var shortcuts = [String]()
    @Published var subfolders = [String]()
    @Published var deleteAfter: Bool = false { didSet { defaults.set(deleteAfter,forKey:"deleteSelectedAfterImport") } }

    func windowWillClose(_ notification: Notification) { resetAlbum() }
    private func stopLoading() {
        loading?.cancel()
        loading = nil
        browsing = false
    }
    private func resetAlbum() {
        stopLoading()
        queue.async { self.album = nil }
        entries = []; thumbnails = [:]; selected = [:]; imported = []; subfolders = []
        pages = [0]; next = nil; token = ""; shortcuts = []
    }
    func browse(fresh: Bool = false, auto: Bool = false) {
        guard job == nil, !LockScreenInput.locked else { return }
        known = usbDevices()
        if fresh { resetAlbum() }
        stopLoading()
        retry = 0
        entries = []; thumbnails = [:]; next = nil; subfolders = []
        guard valid else { status = "请选择照片或视频"; return }
        let request = Progress(totalUnitCount:1)
        loading = request
        browsing = true
        let folderName = path, offset = pages.last ?? 0, images = photo, clips = video
        let destination = URL(fileURLWithPath:folder)
        status = "正在读取相册…"
        queue.async { [self] in
            do {
                if request.isCancelled { return }
                if album == nil { album = try PhoneAlbum() }
                guard let album else { return }
                let report = album.session.report
                let archive = album.session.archive(destination)
                DispatchQueue.main.async { [self] in
                    guard loading === request else { return }
                    title = report.model.isEmpty ? "手机相册" : report.model
                    token = report.serial.isEmpty || report.serial.allSatisfy({$0 == "0"}) ? "" : PhoneArchive.digest(report.serial)
                    if auto && !LockScreenInput.locked { present(activate:false) }
                }
                func stopped() -> Bool { request.isCancelled || LockScreenInput.locked }
                var previewImages = [UInt32:CGImage]()
                func readPage(preview: Bool) throws -> PhoneAlbum.Page {
                    var imagesByID = [UInt32:CGImage]()
                    var saved = Set<UInt32>()
                    let page = try album.page(folderName,offset:offset,photo:images,video:clips,cached:previewImages,stop:stopped) { entry,image in
                        let exists = archive.exists(entry.media)
                        imagesByID[entry.id] = image
                        if exists { saved.insert(entry.id) }
                        if preview {
                            DispatchQueue.main.async { [self] in
                                guard loading === request else { return }
                                thumbnails[entry.id] = image
                                if exists { imported.insert(entry.id) }
                                entries.append(entry)
                                entries.sort { $0.displayTime > $1.displayTime }
                            }
                        }
                    }
                    if preview {
                        previewImages = imagesByID
                    } else {
                        DispatchQueue.main.async { [self,imagesByID,saved] in
                            guard loading === request else { return }
                            entries = page.items
                            thumbnails = imagesByID
                            imported.formUnion(saved)
                        }
                    }
                    return page
                }
                if album.needsOrder(folderName) {
                    let preview = try readPage(preview:true)
                    DispatchQueue.main.async { [self] in
                        guard loading === request else { return }
                        subfolders = preview.folders
                        status = "可先勾选 · 正在整理相册日期…"
                    }
                    let shortcuts = album.shortcuts(stop:stopped)
                    DispatchQueue.main.async { [self] in
                        guard loading === request else { return }
                        self.shortcuts = shortcuts
                    }
                    try album.order(folderName,stop:stopped) { index,total in
                        DispatchQueue.main.async { [self] in
                            guard loading === request else { return }
                            status = "可先勾选 · 正在按日期排序  "+String(index)+" / "+String(total)
                        }
                    }
                }
                let page = try readPage(preview:false)
                DispatchQueue.main.async { [self] in
                    guard loading === request else { return }
                    subfolders = page.folders
                    next = page.more ? page.next : nil
                    status = entries.isEmpty ? (subfolders.isEmpty ? "本页没有匹配的照片或视频，可切换相册或翻页" : "请选择下方相册") : "本页 \(entries.count) 项 · 可跨页选择"
                    stopLoading()
                }
            } catch {
                DispatchQueue.main.async { [self] in
                    guard loading === request else { return }
                    status = error.localizedDescription
                    stopLoading()
                }
            }
        }
    }
    func switchFolder(_ name: String) {
        path = name
        pages = [0]
        browse()
    }
    func importSelected() {
        guard job == nil, !selected.isEmpty, !LockScreenInput.locked else { return }
        let items = selected.values.sorted { $0.id > $1.id }
        let remove = deleteAfter
        let destination = URL(fileURLWithPath:folder)
        if remove {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "导入并删除手机上的 \(items.count) 个原件？"
            alert.informativeText = "保存到 \(folder)\n逐个校验成功后永久删除，可能无法恢复。跳过和校验失败的文件会保留。"
            alert.addButton(withTitle:"取消")
            alert.addButton(withTitle:"导入并删除").hasDestructiveAction = true
            guard alert.runModal() == .alertSecondButtonReturn, !LockScreenInput.locked,
                  job == nil, selected.count == items.count, items.allSatisfy({selected[$0.id]?.media == $0.media}) else { return }
        }
        let unfinishedPage = browsing
        stopLoading()
        let progress = Progress(totalUnitCount:Int64(items.count))
        job = progress
        status = "正在准备导入…"
        queue.async { [self] in
            do {
                guard let album else { throw PhoneArchive.Problem("请刷新后重新选择") }
                if destination.path.hasPrefix("/Volumes/") && !FileManager.default.fileExists(atPath:destination.path) {
                    throw PhoneArchive.Problem("目标磁盘未连接，请重新选择")
                }
                var count = 0
                try album.save(items,root:destination,delete:remove,stop:{progress.isCancelled || LockScreenInput.locked},
                    update:{ message in DispatchQueue.main.async { self.status = message } },
                    saved:{ id,added in
                        if added { count += 1 }
                        DispatchQueue.main.async { [self] in
                            selected[id] = nil
                            imported.insert(id)
                            if remove && added { entries.removeAll { $0.id == id }; thumbnails[id] = nil }
                        }
                    })
                let result = "已导入 \(count) 项" + (remove ? " · 已删除手机原件 \(count) 项" : "") + " · 跳过 \(items.count-count) 项"
                DispatchQueue.main.async {
                    self.job = nil
                    if unfinishedPage && self.window?.isVisible == true { self.browse() }
                    self.status = result
                }
            } catch {
                DispatchQueue.main.async { self.status = error.localizedDescription; self.job = nil }
            }
        }
    }

    var valid: Bool { photo || video }
    func check() {
        guard job == nil else { return }
        guard !LockScreenInput.locked else { return }
        let now = usbDevices()
        if known != now {
            let attached = !now.subtracting(known).isEmpty
            resetAlbum()
            known = now
            token = ""
            title = "手机相册"
            retry = attached ? (bound.isEmpty ? 1 : 4) : 0
            status = "设备已变化，请连接手机并选择文件传输"
        }
        if retry > 0 && valid {
            retry -= 1
            if bound.isEmpty { browse(auto:true) } else { start(true,auto:true) }
        }
    }
    func start(_ write: Bool, auto: Bool = false, types: (Bool,Bool)? = nil) {
        guard job == nil, !LockScreenInput.locked else { return }
        resetAlbum()
        if !auto { retry = 0 }
        let progress = Progress(totalUnitCount:1)
        job = progress
        status = write ? "正在查找新增文件…" : "正在扫描手机…"
        let destination = URL(fileURLWithPath:folder)
        let dirs = Set(["dcim",pictures ? "pictures":"",movies ? "movies":"",download ? "download":""])
        let binding = auto && write ? bound : nil
        let images = types?.0 ?? photo, clips = types?.1 ?? video
        queue.async { [self] in
            do {
                if destination.path.hasPrefix("/Volumes/") && !FileManager.default.fileExists(atPath:destination.path) {
                    throw PhoneArchive.Problem("目标磁盘未连接或目录不存在，请重新选择")
                }
                var nextLockCheck = Date.distantPast
                func cancelled() -> Bool {
                    if progress.isCancelled { return true }
                    guard Date() >= nextLockCheck else { return false }
                    nextLockCheck = Date().addingTimeInterval(0.5)
                    return LockScreenInput.locked
                }
                let r = try PhoneArchive.runImport(root:destination,folders:dirs,photo:images,video:clips,write:write,bound:binding,stopped:cancelled) { message in
                    DispatchQueue.main.async { [self] in status = message }
                }
                let size = ByteCountFormatter.string(fromByteCount:Int64(clamping:r.bytes),countStyle:.file)
                DispatchQueue.main.async { [self] in
                    if auto && r.total > 0 && !LockScreenInput.locked { present(activate:false) }
                    title = r.model.isEmpty ? "手机相册" : r.model
                    token = r.serial.isEmpty || r.serial.allSatisfy({$0 == "0"}) ? "" : PhoneArchive.digest(r.serial)
                    status = r.total == 0 ? "未找到媒体，请确认手机已解锁并检查目录" :
                        "共 \(r.total) 项   ·   "+(write ? "已导入 " : "待导入 ")+"\(r.added) 项   ·   "+size
                    job = nil
                    retry = 0
                }
            } catch {
                DispatchQueue.main.async { [self] in
                    token = ""
                    status = error.localizedDescription
                    job = nil
                    if !auto || progress.isCancelled || !status.hasPrefix("等待手机") && !status.hasPrefix("请解锁手机") { retry = 0 }
                }
            }
        }
    }
}

private struct ImportPanel: View {
    @ObservedObject var model: PhoneImport
    private var available: [PhoneAlbum.Entry] { model.entries.filter { !model.imported.contains($0.id) } }
    private var all: Bool { !available.isEmpty && available.allSatisfy { model.selected[$0.id] != nil } }
    @State private var settings = false

    private var frequent: [String] {
        model.shortcuts.filter { ["屏幕截图","微信图片","屏幕录制"].contains(PhoneAlbum.name($0)) }
    }
    private var applications: [String] {
        model.shortcuts.filter { !frequent.contains($0) }
    }
    private func albumButton(_ path: String) -> some View {
        Button(PhoneAlbum.label(path,among:model.shortcuts)) { model.switchFolder(path) }.help(path)
    }
    private static let dayFormat: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier:"zh_CN")
        f.dateFormat = "yyyy年M月d日  EEEE"
        return f
    }()
    private func dayName(_ item: PhoneAlbum.Entry) -> String {
        guard item.displayTime > 0 else { return "日期未知" }
        return Self.dayFormat.string(from:Date(timeIntervalSince1970:Double(item.displayTime)))
    }
    private struct Day: Identifiable {
        let id: String
        var items: [PhoneAlbum.Entry]
    }
    private var days: [Day] {
        var groups = [Day]()
        for entry in model.entries {
            let name = dayName(entry)
            if groups.last?.id != name { groups.append(Day(id:name,items:[])) }
            groups[groups.count-1].items.append(entry)
        }
        return groups
    }

    private func tile(_ item: PhoneAlbum.Entry) -> some View {
        let picked = model.selected[item.id] != nil
        let done = model.imported.contains(item.id)
        return Button {
            model.selected[item.id] = picked ? nil : item
        } label: {
            VStack(spacing:4) {
                ZStack {
                    Color(nsColor:.controlBackgroundColor)
                    if let image = model.thumbnails[item.id] {
                        Image(decorative:image,scale:1).resizable().scaledToFill()
                    } else {
                        Image(systemName:item.video ? "film" : "photo").font(.title2).foregroundStyle(.secondary)
                    }
                }.frame(width:118,height:88).clipped()
                .overlay(alignment:.topTrailing) {
                    Image(systemName:done ? "checkmark.seal.fill" : (picked ? "checkmark.circle.fill" : "circle"))
                        .font(.title3).foregroundStyle(.white,picked ? Color.accentColor : .gray)
                        .background(.black.opacity(0.3),in:Circle()).padding(5)
                }
                .overlay(alignment:.bottomLeading) {
                    if done || item.video {
                        Text(done ? "已导入" : "视频").font(.caption2).padding(3).foregroundStyle(.white).background(.black.opacity(0.6))
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius:8))
                .overlay(RoundedRectangle(cornerRadius:8).stroke(picked ? Color.accentColor : .clear,lineWidth:3))
                Text(item.media.name).font(.caption).lineLimit(1).truncationMode(.middle).frame(width:116)
            }
        }.buttonStyle(.plain).disabled(done || model.job != nil).help(item.media.path)
    }
    private var options: some View {
        VStack(alignment:.leading,spacing:14) {
            Text("全部新增与自动备份").font(.headline)
            Text("包含相机目录及下列选中相册的子文件夹。\n批量备份始终保留手机原件。").foregroundStyle(.secondary)
            HStack { Toggle("图片与截图",isOn:$model.pictures); Toggle("视频与录屏",isOn:$model.movies); Toggle("下载内容",isOn:$model.download) }
            Toggle("连接已绑定手机时自动备份",isOn:Binding(get:{!model.bound.isEmpty},set:{model.bound = $0 ? model.token : ""}))
                .disabled(model.bound.isEmpty && model.token.isEmpty)
            Button("扫描并备份全部新增…") { settings = false; model.start(true) }.disabled(!model.valid || !model.selected.isEmpty)
        }.padding(20)
    }
    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                Text(model.title).font(.title2.bold())
                if model.browsing || model.job != nil { ProgressView().controlSize(.small) }
                Spacer()
                Button("刷新") { model.browse(fresh:true) }.disabled(model.job != nil || !model.selected.isEmpty).help("刷新前请先导入或清空选择")
                Button("批量备份") { settings = true }.popover(isPresented:$settings) { options }.disabled(model.job != nil)
            }
            HStack(spacing:18) {
                Menu {
                    albumButton("DCIM/Camera")
                    ForEach(frequent,id:\.self) { path in
                        albumButton(path)
                    }
                    Divider()
                    ForEach(PhoneAlbum.roots.dropFirst(),id:\.self) { path in albumButton(path) }
                    if !applications.isEmpty {
                        Menu("应用相册") {
                            ForEach(applications,id:\.self) { path in albumButton(path) }
                        }
                    }
                    if !model.subfolders.isEmpty {
                        Menu("当前相册下的文件夹") {
                            ForEach(model.subfolders,id:\.self) { path in albumButton(path) }
                        }
                    }
                } label: { Label(PhoneAlbum.name(model.path),systemImage:"photo.on.rectangle") }.frame(width:194).help(model.path)
                Toggle("照片",isOn:$model.photo)
                Toggle("视频",isOn:$model.video)
                Text("修改日期 ↓").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button(all ? "取消本页" : "全选本页") {
                    let clear = all
                    for item in available { model.selected[item.id] = clear ? nil : item }
                }.disabled(available.isEmpty)
            }.disabled(model.job != nil)
            Divider()
            ScrollView {
                LazyVStack(alignment:.leading,spacing:14) {
                    ForEach(days) { day in
                        Text(day.id).font(.headline).padding(.leading,4)
                        LazyVGrid(columns:Array(repeating:GridItem(.fixed(118),spacing:10),count:6),spacing:12) {
                            ForEach(day.items) { tile($0) }
                        }.padding(.horizontal,4)
                    }
                }.padding(.vertical,4)
                if !model.subfolders.isEmpty {
                    LazyVGrid(columns:[GridItem(.adaptive(minimum:160))]) {
                        ForEach(model.subfolders,id:\.self) { path in
                            Button { model.switchFolder(path) } label: { Label(PhoneAlbum.name(path),systemImage:"folder").help(path) }
                        }
                    }.disabled(model.job != nil)
                }
            }.id(model.path+String(model.pages.count)).frame(height:334)
            .overlay {
                if model.entries.isEmpty && model.subfolders.isEmpty {
                    VStack(spacing:12) {
                        Image(systemName:"photo.on.rectangle.angled").font(.largeTitle)
                        Text(model.status)
                    }.foregroundStyle(.secondary)
                }
            }
            HStack {
                Text(model.status).lineLimit(1).truncationMode(.middle).help(model.status).foregroundStyle(.secondary)
                Spacer()
                Button("上一页") { model.pages.removeLast(); model.browse() }.disabled(model.pages.count < 2)
                Text("第 \(model.pages.count) 页")
                Button("下一页") { if let next = model.next { model.pages.append(next); model.browse() } }.disabled(model.next == nil)
            }.disabled(model.job != nil)
            Divider()
            HStack {
                Image(systemName:"folder")
                Text(model.folder).lineLimit(1).truncationMode(.middle).help(model.folder)
                Button("更改…") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    panel.canCreateDirectories = true
                    if panel.runModal() == .OK, let url = panel.url { model.folder = url.path; model.browse(fresh:true) }
                }.disabled(model.job != nil || !model.selected.isEmpty)
                Button("打开") { NSWorkspace.shared.open(URL(fileURLWithPath:model.folder)) }.disabled(!FileManager.default.fileExists(atPath:model.folder))
            }
            HStack {
                Toggle("导入后删除手机原件",isOn:$model.deleteAfter).disabled(model.job != nil)
                Spacer()
                if let job = model.job {
                    Button("停止") { model.retry = 0; job.cancel() }
                } else {
                    Button("清空选择") { model.selected = [:] }.disabled(model.selected.isEmpty)
                    Button(model.deleteAfter ? "导入并删除 (\(model.selected.count))…" : "导入所选 (\(model.selected.count))") { model.importSelected() }
                        .buttonStyle(.borderedProminent).disabled(model.selected.isEmpty)
                }
            }.controlSize(.large)
        }.padding(22).frame(width:820)
        .onChange(of:[model.photo,model.video]) { _,_ in model.switchFolder(model.path) }
    }
}
#endif
