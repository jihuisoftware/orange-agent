import Foundation

// Isolated file handoff for the acceptance harness. Never part of the app.
@main struct PersonalMediaProbe {
  static func main() throws {
    let args = CommandLine.arguments
    guard args.count == 4, ["png","wav","txt"].contains(args[2]) else { throw PersonalAttachment.Failure.invalid }
    let dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    let ext = args[2]
    switch args[1] {
    case "read":
      let file = dir.appendingPathComponent("sample."+ext)
      FileHandle.standardOutput.write(try PersonalAttachment.read(file))
    case "save":
      let raw = try FileHandle.standardInput.readToEnd() ?? Data()
      try PersonalAttachment.save(raw, to: dir.appendingPathComponent("saved."+ext), ext: ext, digest: args[3])
    default:
      throw PersonalAttachment.Failure.invalid
    }
  }
}
