// [INPUT]: libmtp 文件传输与独立会话、ImageIO 和 AVFoundation 的拍摄元数据
// [OUTPUT]: Session 共用连接、runImport 批量备份，返回设备标识与数量
// [POS]: 串行传输层，归档凭据仅在文件完整落盘后提交
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
#if canImport(PhoneMTP)
import PhoneMTP
import Foundation
import CryptoKit
import ImageIO
import AVFoundation

enum PhoneArchive {
    static let fm = FileManager.default
    struct Problem: LocalizedError {
        let errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }
    struct Media: Identifiable, Equatable {
        let id: UInt32
        let path: String
        let size: UInt64
        let time: Int
        var name: String { (path as NSString).lastPathComponent }
    }
    static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format:"%02x",$0) }.joined()
    }
    static func dateFolder(_ url: URL, _ time: Int) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier:"en_US_POSIX")
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        var date: Date?
        if let src = CGImageSourceCreateWithURL(url as CFURL,nil),
           let props = CGImageSourceCopyPropertiesAtIndex(src,0,nil) as? [String:Any],
           let exif = props[kCGImagePropertyExifDictionary as String] as? [String:Any],
           let original = exif[kCGImagePropertyExifDateTimeOriginal as String] as? String {
            date = formatter.date(from:original)
        } else if videos.contains(url.pathExtension.lowercased()) {
            date = AVURLAsset(url:url).creationDate?.dateValue
        }
        formatter.dateFormat = "yyyy/MM/dd"
        if let date { return formatter.string(from:date) }
        return time > 0 ? formatter.string(from:Date(timeIntervalSince1970:Double(time))) : "日期未知"
    }
    static let videos: Set<String> = ["mp4","mov","m4v","mkv","webm","3gp","avi","mts","3gpp"]
    static let photos: Set<String> = ["jpg","jpeg","heic","heif","png","gif","webp","dng","avif","bmp","tif","tiff","raw"]
    struct Archive {
        let root: URL
        let device: String
        func receipt(_ m: Media) -> URL {
            root.appendingPathComponent(".拾影/"+digest("\(device)|\(m.path)|\(m.size)|\(m.time)"))
        }
        func exists(_ m: Media) -> Bool {
            guard let path = try? String(contentsOf:receipt(m),encoding:.utf8),
                  !path.split(separator:"/").contains(".."),
                  let attrs = try? fm.attributesOfItem(atPath:root.appendingPathComponent(path).path)
            else { return false }
            return attrs[.size] as? UInt64 == m.size
        }
        @discardableResult
        func save(_ m: Media, copy: (URL)throws->Void) throws -> URL {
            let ticket = receipt(m)
            let cache = ticket.deletingLastPathComponent()
            try fm.createDirectory(at:cache,withIntermediateDirectories:true)
            let temp = cache.appendingPathComponent(UUID().uuidString).appendingPathExtension((m.name as NSString).pathExtension)
            defer { try? fm.removeItem(at:temp) }
            try copy(temp)
            guard m.size > 0, try fm.attributesOfItem(atPath:temp.path)[.size] as? UInt64 == m.size else {
                throw Problem("文件大小校验失败 · "+m.name)
            }
            let day = dateFolder(temp,m.time)
            let folder = root.appendingPathComponent(day)
            try fm.createDirectory(at:folder,withIntermediateDirectories:true)
            var dest = folder.appendingPathComponent(m.name)
            if fm.fileExists(atPath:dest.path) {
                dest = folder.appendingPathComponent(String(UUID().uuidString.prefix(8))+"-"+m.name)
            }
            if m.time > 0 { try fm.setAttributes([.modificationDate:Date(timeIntervalSince1970:Double(m.time))],ofItemAtPath:temp.path) }
            try fm.moveItem(at:temp,to:dest)
            try (day+"/"+dest.lastPathComponent).write(to:ticket,atomically:true,encoding:.utf8)
            return dest
        }
    }
    static func take(_ ptr: UnsafeMutablePointer<CChar>?) -> String {
        guard let ptr else { return "" }
        defer { free(ptr) }
        return String(cString:ptr)
    }
    struct Report {
        var serial = "", model = ""
        var total = 0, added = 0
        var bytes: UInt64 = 0
    }
    // 同一会话内的对象编号才有意义，浏览与选中导入共享连接。
    final class Session {
        let dev: UnsafeMutablePointer<LIBMTP_mtpdevice_t>
        let report: Report
        init() throws {
            var raw: UnsafeMutablePointer<LIBMTP_raw_device_t>?
            var count: Int32 = 0
            _ = LIBMTP_Detect_Raw_Devices(&raw,&count)
            defer { free(raw) }
            guard count > 0 else { throw Problem("等待手机连接 · 解锁后选择「文件传输」") }
            guard count == 1 else { throw Problem("请只连接一台 MTP 设备") }
            guard let handle = LIBMTP_Open_Raw_Device_Uncached(raw) else {
                throw Problem("无法打开手机，请退出占用 USB 的应用后重试")
            }
            guard LIBMTP_Get_Storage(handle,0) == 0, handle.pointee.storage != nil else {
                LIBMTP_Release_Device(handle)
                throw Problem("请解锁手机并允许访问文件，再点刷新")
            }
            dev = handle
            report = Report(serial:take(LIBMTP_Get_Serialnumber(handle)),model:take(LIBMTP_Get_Modelname(handle)))
        }
        deinit { LIBMTP_Release_Device(dev) }
        func archive(_ root: URL) -> Archive {
            Archive(root:root,device:report.serial.isEmpty ? report.model : report.serial)
        }
    }
    static func runImport(root: URL, folders: Set<String>, photo: Bool, video: Bool, write: Bool,
                   bound: String?, stopped: ()->Bool, update: (String)->Void) throws -> Report {
        let session = try Session()
        let dev = session.dev
        var r = session.report
        if let bound, bound != digest(r.serial) { throw Problem("手机与绑定记录不符，已跳过自动导入") }
        guard var storage = dev.pointee.storage else { throw Problem("没有可用存储") }
        defer { withExtendedLifetime(session) {} }
        let archive = session.archive(root)
        var pending = [Media]()
        var visited = Set<UInt32>()
        func walk(_ parent: UInt32, _ path: String) throws {
            if stopped() { throw Problem("已停止，已导入的文件会保留") }
            LIBMTP_Clear_Errorstack(dev)
            var node = LIBMTP_Get_Files_And_Folders(dev,storage.pointee.id,parent)
            let failed = LIBMTP_Get_Errorstack(dev) != nil
            defer {
                while let item = node { node = item.pointee.next; LIBMTP_destroy_file_t(item) }
            }
            if failed { throw Problem("读取目录失败 · "+path+"，请检查手机连接") }
            while let item = node {
                let f = item.pointee
                node = f.next
                defer { LIBMTP_destroy_file_t(item) }
                guard let ptr = f.filename else { continue }
                let name = String(cString:ptr)
                guard !name.hasPrefix("."), !name.contains("/") else { continue }
                let full = path+"/"+name
                if f.filetype == LIBMTP_FILETYPE_FOLDER {
                    if path.isEmpty && !folders.contains(name.lowercased()) { continue }
                    if visited.insert(f.item_id).inserted { try walk(f.item_id,full) }
                    continue
                }
                guard !path.isEmpty else { continue }
                let ext = (name as NSString).pathExtension.lowercased()
                guard (photo && photos.contains(ext)) || (video && videos.contains(ext)) else { continue }
                let m = Media(id:f.item_id,path:"\(storage.pointee.id)"+full,size:f.filesize,time:f.modificationdate)
                r.total += 1
                if stopped() { throw Problem("已停止扫描") }
                if !archive.exists(m) { pending.append(m); r.bytes += m.size }
                if r.total % 100 == 0 { update("已扫描 \(r.total) 项") }
            }
        }
        while true {
            visited.removeAll()
            try walk(UInt32.max,"")
            guard let next = storage.pointee.next else { break }
            storage = next
        }
        r.added = pending.count
        if write {
            for (i,m) in pending.enumerated() {
                if stopped() { throw Problem("已停止，已导入的文件会保留") }
                update("正在导入 \(i+1) / \(pending.count) · "+m.name)
                _ = try autoreleasepool {
                    try archive.save(m) { url in
                        guard LIBMTP_Get_File_To_File(dev,m.id,url.path,nil,nil) == 0 else {
                            throw Problem("传输中断 · "+m.name+"，检查连接和磁盘空间后重试")
                        }
                    }
                }
            }
        }
        return r
    }
}
#endif
