// [INPUT]: PhoneArchive.Session 串行 MTP 会话、ImageIO 缩略图及 CryptoKit
// [OUTPUT]: 先预览再按全目录修改时间分页、识别常用相册，按选中对象导入，可选校验后移除手机原件
// [POS]: 手动相册浏览专用，批量备份与语音路径不进入删除逻辑
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
#if canImport(PhoneMTP)
import PhoneMTP
import Foundation
import ImageIO
import CryptoKit

final class PhoneAlbum {
    typealias Media = PhoneArchive.Media
    typealias Problem = PhoneArchive.Problem
    struct Entry: Identifiable {
        let media: Media
        let parent: UInt32
        var id: UInt32 { media.id }
        var displayTime: Int = 0
        var video: Bool { PhoneArchive.videos.contains((media.name as NSString).pathExtension.lowercased()) }
    }
    struct Page {
        var items = [Entry]()
        var folders = [String]()
        var next = 0
        var more = false
    }
    let session: PhoneArchive.Session
    private var dev: UnsafeMutablePointer<LIBMTP_mtpdevice_t> { session.dev }
    private let storage: UInt32
    private var directories: [String:UInt32] = ["":.max]
    private var lists = [UInt32:[UInt32]]()
    private var ordered = Set<UInt32>()
    private var dateKeys = [UInt32:Int]()
    private var discovered = false
    static let roots = ["DCIM/Camera","DCIM","Pictures","Movies","Download"]
    private static let names = [
        "dcim/camera":"相机拍摄", "dcim":"相机与应用相册", "pictures":"图片与截图",
        "movies":"视频与录屏", "download":"下载的图片和视频",
        "screenshots":"屏幕截图", "screenshot":"屏幕截图", "screenrecord":"屏幕录制",
        "screenrecords":"屏幕录制", "screenrecordings":"屏幕录制", "screenrecorder":"屏幕录制",
        "weixin":"微信图片", "wechat":"微信图片", "weixinwork":"企业微信",
        "douyin":"抖音", "bili":"哔哩哔哩", "bilibili":"哔哩哔哩", "jianying":"剪映",
        "lark":"飞书", "feishu":"飞书", "qqmail":"QQ 邮箱", "qq":"QQ 图片",
        "vivogallery":"vivo 相册", "vivophoto":"vivo 照片", "weibo":"微博",
        "alipay":"支付宝", "taobao":"淘宝", "notes":"笔记", "douban":"豆瓣",
        "dji album":"大疆相册", "dji export":"大疆导出", "jovi translate":"Jovi 翻译"
    ]
    static func name(_ path: String) -> String {
        let leaf = (path as NSString).lastPathComponent
        return names[path.lowercased()] ?? names[leaf.lowercased()] ?? leaf
    }
    static func label(_ path: String, among paths: [String]) -> String {
        let title = name(path)
        guard paths.contains(where: { $0 != path && name($0) == title }) else { return title }
        switch path.split(separator:"/").first {
        case "DCIM": return title + " · 相机目录"
        case "Pictures": return title + " · 图片目录"
        case "Movies": return title + " · 视频目录"
        case "Download": return title + " · 下载目录"
        default: return title
        }
    }
    static func newest(_ ids: [UInt32], dates: [UInt32:Int]) -> [UInt32] {
        ids.sorted { a,b in
            let x = dates[a] ?? 0, y = dates[b] ?? 0
            return x == y ? a > b : x > y
        }
    }
    init() throws {
        session = try PhoneArchive.Session()
        storage = session.dev.pointee.storage.pointee.id
    }

    private func children(_ parent: UInt32) throws -> [UInt32] {
        if let cached = lists[parent] { return cached }
        var ptr: UnsafeMutablePointer<UInt32>?
        LIBMTP_Clear_Errorstack(dev)
        let n = LIBMTP_Get_Children(dev,storage,parent,&ptr)
        defer { free(ptr) }
        guard n >= 0, LIBMTP_Get_Errorstack(dev) == nil, n == 0 || ptr != nil else {
            throw Problem("无法读取相册，请解锁手机后刷新")
        }
        let ids = Array(UnsafeBufferPointer(start:ptr,count:Int(n))).sorted(by:>)
        lists[parent] = ids
        return ids
    }
    private func metadata(_ id: UInt32, _ parent: UInt32, _ path: String) -> Entry? {
        guard let ptr = LIBMTP_Get_Filemetadata(dev,id) else { return nil }
        defer { LIBMTP_destroy_file_t(ptr) }
        let f = ptr.pointee
        guard f.item_id == id, f.storage_id == storage,
              parent == .max || f.parent_id == parent, let str = f.filename else { return nil }
        let name = String(cString:str)
        guard !name.hasPrefix("."), !name.contains("/") else { return nil }
        let full = path.isEmpty ? name : path+"/"+name
        if f.filetype == LIBMTP_FILETYPE_FOLDER {
            directories[full] = id
            return nil
        }
        return Entry(media:Media(id:id,path:"\(storage)/"+full,size:f.filesize,time:f.modificationdate),parent:parent)
    }
    private func directory(_ path: String, stop: ()->Bool) throws -> UInt32 {
        if let id = directories[path] { return id }
        let base = (path as NSString).deletingLastPathComponent
        let parent = try directory(base,stop:stop)
        for id in try children(parent) {
            if stop() { throw Problem("已停止") }
            _ = metadata(id,parent,base)
            if let match = directories[path] { return match }
        }
        throw Problem("没有找到「"+Self.name(path)+"」，请切换相册或刷新")
    }
    // 只探测常用父目录，不递归读取每个相册的媒体。
    func shortcuts(stop: ()->Bool) -> [String] {
        if !discovered {
            for base in ["Pictures","DCIM","Movies"] {
                guard !stop(), let parent = try? directory(base,stop:stop),
                      let ids = try? children(parent) else { continue }
                for id in ids.prefix(180) {
                    if stop() { return [] }
                    _ = metadata(id,parent,base)
                }
            }
            discovered = true
        }
        return directories.keys.filter { path in
            !Self.roots.contains(path) && Self.names[(path as NSString).lastPathComponent.lowercased()] != nil
        }.sorted { a,b in
            let order = Self.name(a).localizedStandardCompare(Self.name(b))
            return order == .orderedSame ? a < b : order == .orderedAscending }
    }
    func needsOrder(_ path: String) -> Bool {
        guard let id = directories[path] else { return true }
        return !ordered.contains(id)
    }
    func order(_ path: String, stop: ()->Bool, progress: (Int,Int)->Void) throws {
        let parent = try directory(path,stop:stop)
        guard !ordered.contains(parent) else { return }
        let ids = try children(parent)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier:"en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss"
        for (index,id) in ids.enumerated() {
            if index % 32 == 0 && stop() { throw Problem("已停止整理日期") }
            if index % 250 == 0 { progress(index,ids.count) }
            if dateKeys[id] != nil { continue }
            LIBMTP_Clear_Errorstack(dev)
            let raw = PhoneArchive.take(LIBMTP_Get_String_From_Object(dev,id,LIBMTP_PROPERTY_DateModified))
            if let date = formatter.date(from:String(raw.prefix(15))) {
                dateKeys[id] = Int(date.timeIntervalSince1970)
            } else {
                dateKeys[id] = metadata(id,parent,path)?.media.time ?? 0
            }
        }
        guard !stop() else { throw Problem("已停止整理日期") }
        lists[parent] = Self.newest(ids,dates:dateKeys)
        ordered.insert(parent)
    }
    func page(_ path: String, offset: Int, photo: Bool, video: Bool, cached: [UInt32:CGImage] = [:], stop: ()->Bool,
              emit: (Entry, CGImage?)->Void) throws -> Page {
        let parent = try directory(path,stop:stop)
        let ids = try children(parent)
        var result = Page(next:offset)
        while result.next < ids.count && result.items.count < 24 && result.next-offset < 120 {
            if stop() { throw Problem("已停止") }
            let id = ids[result.next]
            result.next += 1
            guard var entry = metadata(id,parent,path) else {
                if let sub = directories.first(where:{$0.value == id})?.key { result.folders.append(sub) }
                continue
            }
            let ext = (entry.media.name as NSString).pathExtension.lowercased()
            guard (photo && PhoneArchive.photos.contains(ext)) || (video && entry.video) else { continue }
            entry.displayTime = dateKeys[id] ?? entry.media.time
            result.items.append(entry)
            emit(entry,cached[id] ?? autoreleasepool { thumbnail(entry) })
        }
        result.more = result.next < ids.count
        return result
    }
    private func thumbnail(_ entry: Entry) -> CGImage? {
        func read(_ bytes: UInt32) -> CGImage? {
            var data: UnsafeMutablePointer<UInt8>?
            var size: UInt32 = 0
            LIBMTP_Clear_Errorstack(dev)
            let rc = bytes == 0 ? LIBMTP_Get_Thumbnail(dev,entry.id,&data,&size) :
                LIBMTP_GetPartialObject(dev,entry.id,0,bytes,&data,&size)
            defer { free(data) }
            guard rc == 0, let data, size > 0,
                  let source = CGImageSourceCreateWithData(Data(bytes:data,count:Int(size)) as CFData,nil) else { return nil }
            let options: [CFString:Any] = [kCGImageSourceCreateThumbnailWithTransform:true,
                kCGImageSourceThumbnailMaxPixelSize:320,
                kCGImageSourceCreateThumbnailFromImageIfAbsent: bytes == 0 || UInt64(size) == entry.media.size]
            return CGImageSourceCreateThumbnailAtIndex(source,0,options as CFDictionary)
        }
        if let image = read(0) { return image }
        guard !entry.video, entry.media.size > 0 else { return nil }
        let prefix = min(entry.media.size,256*1024)
        if let image = read(UInt32(prefix)) { return image }
        guard entry.media.size > prefix, entry.media.size <= 24*1024*1024 else { return nil }
        return read(UInt32(entry.media.size))
    }

    // 再读手机端字节流，与已落盘文件独立计算的摘要比较，避免把同大小损坏文件当成成功。
    private final class Stream {
        var hash = SHA256()
        var count: UInt64 = 0
    }
    private func sourceHash(_ item: Entry) throws -> SHA256.Digest {
        let stream = Stream()
        let rc = LIBMTP_Get_File_To_Handler(dev,item.id,{ _,ctx,len,bytes,used in
            guard let ctx, let bytes, let used else { return 1 }
            let sink = Unmanaged<Stream>.fromOpaque(ctx).takeUnretainedValue()
            sink.hash.update(bufferPointer:UnsafeRawBufferPointer(start:bytes,count:Int(len)))
            sink.count += UInt64(len)
            used.pointee = len
            return 0
        },Unmanaged.passUnretained(stream).toOpaque(),nil,nil)
        guard rc == 0, stream.count == item.media.size else { throw Problem("无法复核手机原件，已保留") }
        return stream.hash.finalize()
    }
    static func removeVerified(_ url: URL, expected: SHA256.Digest, unchanged: ()->Bool,
                               remove: ()->Bool) throws {
        let file = try FileHandle(forUpdating:url)
        defer { try? file.close() }
        try file.synchronize()
        var hash = SHA256()
        while let data = try file.read(upToCount:1024*1024), !data.isEmpty { hash.update(data:data) }
        guard hash.finalize() == expected, unchanged() else { throw Problem("校验未通过或操作已停止，已保留手机原件") }
        guard remove() else { throw Problem("已导入，但未确认手机端删除成功") }
    }
    func save(_ entries: [Entry], root: URL, delete: Bool, stop: ()->Bool, update: (String)->Void,
              saved: (UInt32,Bool)->Void) throws {
        let archive = session.archive(root)
        for (index,item) in entries.enumerated() {
            let m = item.media
            let path = ((m.path as NSString).deletingLastPathComponent as NSString).pathComponents.dropFirst().joined(separator:"/")
            func current() -> Bool { metadata(m.id,item.parent,path)?.media == m }
            if stop() { throw Problem("已停止，已完成的导入会保留") }
            guard current() else { throw Problem("手机文件已变化，请刷新后重新选择") }
            guard !archive.exists(m) else { saved(m.id,false); continue }
            update("正在导入 \(index+1) / \(entries.count) · "+m.name)
            let local = try archive.save(m) { url in
                guard LIBMTP_Get_File_To_File(dev,m.id,url.path,nil,nil) == 0 else { throw Problem("传输中断 · "+m.name) }
            }
            if delete {
                guard !stop() else { throw Problem("已停止，当前原件已保留") }
                update("正在校验 · "+m.name)
                let expected = try sourceHash(item)
                try Self.removeVerified(local,expected:expected,unchanged:{
                    current() && archive.exists(m) && !stop()
                },remove:{ LIBMTP_Delete_Object(dev,m.id) == 0 })
            }
            saved(m.id,true)
        }
    }
}
#endif
