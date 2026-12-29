import Foundation

@main
enum CopyChecks {
  static func main() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at:root,withIntermediateDirectories:false)
    defer { try? fm.removeItem(at:root) }
    let files = ["first.md","again.md","rows.csv"].map { root.appendingPathComponent($0) }
    let original = Data("Body".utf8)
    try original.write(to:files[0])
    try original.write(to:files[1])
    try Data("name,count\ntea,3".utf8).write(to:files[2])
    let rows = try PersonalAttachment.fileIndex(files)
    let plan = try DocumentCopies(files,rows)
    let review = plan.preview(rows)
    precondition(review[1]["original"]=="1" && plan.primary==[0,0,2])
    precondition(plan.names[0].hasPrefix("文稿-01-") && plan.names[2].hasPrefix("表格-01-"))
    let target = try SalesFolder(root)
    try Data("changed".utf8).write(to:files[1])
    precondition((try? target.copyDocuments(plan)) == nil)
    let untouched = try fm.contentsOfDirectory(atPath:root.path)
    precondition(untouched.count==3)
    try original.write(to:files[1])
    let count = try target.copyDocuments(plan)
    precondition(count==2)
    let saved = root.appendingPathComponent(plan.directory)
    let names = try fm.contentsOfDirectory(atPath:saved.path)
    precondition(Set(names)==Set(plan.names))
    for i in files.indices {
      let before = try Data(contentsOf:files[i])
      let after = try Data(contentsOf:saved.appendingPathComponent(plan.names[i]))
      precondition(before==after)
    }
    precondition((try? target.copyDocuments(plan)) == nil)
    let final = try fm.contentsOfDirectory(atPath:root.path)
    precondition(final.count==4)
    print("COPIES documents=3 classified=2 deduplicated=1 drift=blocked staging=clean originals=unchanged overwrite=denied")
  }
}
