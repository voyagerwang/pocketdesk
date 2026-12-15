// [INPUT]: PhoneArchive.swift、PhoneAlbum 校验门禁与临时目录
// [OUTPUT]: 验证跨页日期顺序、相册命名、归档与删除保护，断言失败退出
// [POS]: 独立验证归档逻辑，无手机写入
// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import Foundation
import CryptoKit
#if canImport(PhoneMTP)
@main enum ArchiveChecks {
static let fm = FileManager.default
static let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
static func main() throws {
    defer { try? fm.removeItem(at:root) }
    // 新拍的照片可具有更小的编号，先排全相册再切页。
    let ids = (1...49).map(UInt32.init)
    let dates = Dictionary(uniqueKeysWithValues:ids.map { ($0, Int(50-$0)) })
    let ordered = PhoneAlbum.newest(Array(ids.reversed()),dates:dates)
    precondition(ordered == ids && ordered[23] == 24 && ordered[24] == 25)
    precondition(PhoneAlbum.newest([2,7,3,9],dates:[2:100,7:100,3:200]) == [3,7,2,9])
    precondition(PhoneAlbum.name("DCIM/Camera") == "相机拍摄")
    precondition(PhoneAlbum.name("Pictures/WeiXin") == "微信图片")
    precondition(PhoneAlbum.name("Pictures/Screenshots") == "屏幕截图")
    precondition(PhoneAlbum.name("Pictures/旅行") == "旅行")
    let duplicate = ["Pictures/douyin","DCIM/douyin"]
    precondition(Set(duplicate.map { PhoneAlbum.label($0,among:duplicate) }).count == 2)
    precondition(PhoneAlbum.label("Pictures/WeiXin",among:["Pictures/WeiXin"]) == "微信图片")
    let a = PhoneArchive.Archive(root:root,device:"test")
    let m = PhoneArchive.Media(id:1,path:"DCIM/a.jpg",size:3,time:1700000000)
    let n = PhoneArchive.Media(id:2,path:"Pictures/a.jpg",size:3,time:m.time)
    do { try a.save(m) { try Data([1]).write(to:$0) }; fatalError() } catch is PhoneArchive.Problem {}
    precondition(!a.exists(m))
    try a.save(m) { try Data([1,2,3]).write(to:$0) }
    precondition(a.exists(m) && !a.exists(n))
    try a.save(n) { try Data([4,5,6]).write(to:$0) }
    let file = root.appendingPathComponent(try String(contentsOf:a.receipt(m),encoding:.utf8))
    let data = try Data(contentsOf:file)
    precondition(data == Data([1,2,3]) && a.exists(n))
    try Data([0]).write(to:file)
    precondition(!a.exists(m))
    var calls = 0
    let expected = SHA256.hash(data:data)
    func attempt(_ valid: Bool) throws {
        try PhoneAlbum.removeVerified(file,expected:expected,unchanged:{valid},remove:{ calls += 1; return true })
    }
    try Data([3,2,1]).write(to:file)
    do { try attempt(true); fatalError("同大小内容不符") } catch is PhoneArchive.Problem {}
    try data.write(to:file)
    do { try attempt(false); fatalError("已取消或文件变化") } catch is PhoneArchive.Problem {}
    precondition(calls == 0)
    try attempt(true)
    precondition(calls == 1)
    do {
        try PhoneAlbum.removeVerified(file,expected:expected,unchanged:{true},remove:{false})
        fatalError("未报告删除失败")
    } catch is PhoneArchive.Problem {}
    print("Date order + album names + archive + deletion guards PASS")
}
}
#else
@main enum ArchiveChecks {
    static func main() { print("SKIP: 需要打包脚本生成的 PhoneMTP 模块") }
}
#endif
