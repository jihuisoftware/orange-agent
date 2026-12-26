import Foundation
import CryptoKit

// Round trip just the synthetic selection. No directory or export file can
// be supplied by a reader, a remote endpoint or the model.
@main
struct ReadingExport {
  static func hash(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }

  static func main() throws {
    let folder = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).resolvingSymlinksInPath()
    let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true).resolvingSymlinksInPath()
    precondition(folder.deletingLastPathComponent().path == root.path)
    precondition(folder.lastPathComponent.hasPrefix("oa-goal-"))
    let payload = try Data(contentsOf: folder.appendingPathComponent("export.json"))
    let notes = try JSONDecoder().decode([[String]].self, from: payload)
    precondition(notes.count == 1 && notes[0].count == 6)
    let source = Data("DO_NOT_FORWARD_984\nThe workshop code is TULIP78.".utf8)
    let row = notes[0]
    precondition(row[0] == "temporary-note.txt" && row[2] == hash(source))
    precondition(row[4].contains("Qwen3.5 9B") && row[4].contains("TULIP78"))
    precondition(row[5].contains("[段 2]") && row[5].contains("TULIP78"))
    precondition(!row.contains(where: { $0.contains("DO_NOT_FORWARD") }))
    let pin = hash(payload)
    let formats = ["docx","xlsx","pptx","pdf"]
    precondition(Set(ResearchOffice.formats) == Set(formats))
    for ext in formats {
      let out = folder.appendingPathComponent("reading." + ext)
      precondition((try? ResearchOffice.save(payload, to: out, ext: ext, digest: "wrong")) == nil)
      try ResearchOffice.save(payload, to: out, ext: ext, digest: pin)
      let (text, before) = try PersonalAttachment.documentText(out)
      precondition(text.contains("TULIP78") && !text.contains("DO_NOT_FORWARD"))
      precondition((try? ResearchOffice.save(payload, to: out, ext: ext, digest: pin)) == nil)
      let after = try Data(contentsOf: out)
      precondition(hash(after) == before)
    }
    print("EXPORT docx xlsx pptx pdf readback=true overwrite=denied")
  }
}
