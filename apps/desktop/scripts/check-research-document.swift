import Foundation
import CryptoKit
import CoreGraphics
import CoreText

@main
enum DocumentChecks {
  static func main() throws {
    let fm = FileManager.default
    let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: folder) }
    let pdf = folder.appendingPathComponent("sample.pdf")
    var rect = CGRect(x: 0, y: 0, width: 300, height: 140)
    guard let context = CGContext(pdf as CFURL, mediaBox: &rect, nil) else { fatalError("fixture PDF") }
    for page in 1...2 {
      context.beginPDFPage(nil)
      let value = NSAttributedString(string: "Orange report page \(page)")
      context.textPosition = CGPoint(x: 10, y: 30)
      CTLineDraw(CTLineCreateWithAttributedString(value), context)
      context.endPDFPage()
    }
    context.closePDF()
    let (text, hash) = try PersonalAttachment.documentText(pdf)
    precondition(text.contains("Orange report page 1") && text.contains("Orange report page 2"))
    precondition(text.contains("第 2 页") && hash.count == 64)
    let file = folder.appendingPathComponent("sample.md")
    try Data("# 个人任务".utf8).write(to: file)
    let (content, _) = try PersonalAttachment.documentText(file)
    precondition(content == "# 个人任务")
    let index = try PersonalAttachment.fileIndex([file,pdf])
    precondition(index.count == 2 && index[1]["sha256"] == hash && index[0]["name"] == "sample.md")
    precondition((try? PersonalAttachment.fileIndex(Array(repeating: file, count: 9))) == nil)
    for ext in ["md","csv"] {
      let output = folder.appendingPathComponent("report." + ext)
      let data = Data((ext == "csv" ? "department,total\nOrange,3" : "# 研究摘要\n").utf8)
      let digest = SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined()
      precondition((try? PersonalAttachment.save(data,to:output,ext:ext,digest:"wrong")) == nil)
      try PersonalAttachment.save(data,to:output,ext:ext,digest:digest)
      let actual = try Data(contentsOf:output)
      precondition(actual == data)
      precondition((try? PersonalAttachment.save(data,to:output,ext:ext,digest:digest)) == nil)
    }
    let link = folder.appendingPathComponent("link.txt")
    try fm.createSymbolicLink(at: link, withDestinationURL: file)
    precondition((try? PersonalAttachment.documentText(link)) == nil)
    try Data(repeating: 65, count: 524289).write(to: file)
    precondition((try? PersonalAttachment.documentText(file)) == nil)
    print("PASS two-page PDF, batch index, Markdown and CSV saves, denied overwrite, drift, symlink and oversized input")
  }
}
