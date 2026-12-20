// Compile with Runner/WorkerInspection.swift and Runner/ProjectToolInspection.swift.
// The supplied directory must be a disposable extraction of the pinned kit.
import Foundation
import Darwin

@main struct CheckProjectTools {
  static func main() throws {
    let args = CommandLine.arguments
    precondition(args.count == 3)
    let folder = URL(fileURLWithPath: args[1], isDirectory: true)
    let root = folder.deletingLastPathComponent()
    let manager = FileManager.default
    guard let canonical = realpath(folder.path, nil) else { throw CocoaError(.fileReadUnknown) }
    defer { free(canonical) }
    precondition(root.path.hasPrefix("/private/tmp/oa-tool-inspect-") &&
      root.deletingLastPathComponent().path == "/private/tmp" &&
      folder.lastPathComponent == "Orange-Project" &&
      String(cString: canonical) == folder.path)
    let first = ProjectToolInspection.inspect(folder)
    precondition(first["state"] == "verified" && first["coder"] == "missing", String(describing: first))
    precondition(ProjectToolInspection.launchURL(folder, report: first)?.lastPathComponent == "Orange-Project.command")
    precondition(ProjectToolInspection.launchURL(folder, report: ["state":"verified","volume":"readOnly","coder":"verified"]) == nil)
    let models = folder.appendingPathComponent("models", isDirectory: true)
    let target = folder.appendingPathComponent(ProjectToolInspection.weight)
    try manager.createDirectory(at: models, withIntermediateDirectories: false)
    try manager.createSymbolicLink(atPath: target.path, withDestinationPath: args[2])
    let linked = ProjectToolInspection.inspect(folder)
    precondition(linked["state"] == "verified" && linked["coder"] == "unsafe", String(describing: linked))
    precondition(ProjectToolInspection.launchURL(folder, report: linked) == nil)
    try manager.removeItem(at: target)
    try manager.copyItem(at: URL(fileURLWithPath: args[2]), to: target)
    let installed = ProjectToolInspection.inspect(folder)
    precondition(installed["state"] == "verified" && installed["coder"] == "verified", String(describing: installed))
    let file = folder.appendingPathComponent("Orange-Project.command")
    let stream = try FileHandle(forWritingTo: file)
    try stream.seekToEnd()
    try stream.write(contentsOf: Data("# changed fixture".utf8))
    try stream.close()
    precondition(ProjectToolInspection.launchURL(folder, report: installed) == nil)
    let edited = ProjectToolInspection.inspect(folder)
    precondition(edited["state"] == "mismatch" && edited["component"] == "Orange-Project.command")
    print("SETUP_TOOLS verified=true missing=true linkedDenied=true coder=true modifiedDenied=true")
  }
}
