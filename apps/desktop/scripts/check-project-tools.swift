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
    precondition(first.report["state"] == "verified" && first.report["coder"] == "missing", String(describing: first))
    precondition(ProjectToolInspection.launchURL(folder, check: first)?.lastPathComponent == "Orange-Project.command")
    let originalMode = try manager.attributesOfItem(atPath: folder.path)[.posixPermissions] as! NSNumber
    defer { try? manager.setAttributes([.posixPermissions: originalMode], ofItemAtPath: folder.path) }
    try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
    let locked = ProjectToolInspection.inspect(folder)
    precondition(locked.report["volume"] == "readOnly")
    precondition(ProjectToolInspection.launchURL(folder, check: locked) == nil)
    try manager.setAttributes([.posixPermissions: 0o770], ofItemAtPath: folder.path)
    precondition(ProjectToolInspection.inspect(folder).report["state"] == "unsafeDirectory")
    try manager.setAttributes([.posixPermissions: originalMode], ofItemAtPath: folder.path)
    let helper = folder.appendingPathComponent("bin/llama-server")
    let prior = root.appendingPathComponent("saved-server")
    let checked = ProjectToolInspection.inspect(folder)
    precondition(ProjectToolInspection.launchURL(folder, check: checked) != nil)
    try manager.moveItem(at: helper, to: prior)
    try manager.copyItem(at: prior, to: helper)
    precondition(ProjectToolInspection.launchURL(folder, check: checked) == nil)
    precondition(ProjectToolInspection.launchURL(folder, check: ProjectToolInspection.inspect(folder)) != nil)
    let models = folder.appendingPathComponent("models", isDirectory: true)
    let target = folder.appendingPathComponent(ProjectToolInspection.weight)
    try manager.createDirectory(at: models, withIntermediateDirectories: false)
    let absent = ProjectToolInspection.inspect(folder)
    precondition(ProjectToolInspection.launchURL(folder, check: absent) != nil)
    try manager.createSymbolicLink(atPath: target.path, withDestinationPath: args[2])
    precondition(ProjectToolInspection.launchURL(folder, check: absent) == nil)
    let linked = ProjectToolInspection.inspect(folder)
    precondition(linked.report["state"] == "verified" && linked.report["coder"] == "unsafe", String(describing: linked))
    precondition(ProjectToolInspection.launchURL(folder, check: linked) == nil)
    try manager.removeItem(at: target)
    try manager.copyItem(at: URL(fileURLWithPath: args[2]), to: target)
    let installed = ProjectToolInspection.inspect(folder)
    precondition(installed.report["state"] == "verified" && installed.report["coder"] == "verified", String(describing: installed))
    precondition(ProjectToolInspection.launchURL(folder, check: installed) != nil)
    let file = folder.appendingPathComponent("Orange-Project.command")
    let stream = try FileHandle(forWritingTo: file)
    try stream.seekToEnd()
    try stream.write(contentsOf: Data("# changed fixture".utf8))
    try stream.close()
    precondition(ProjectToolInspection.launchURL(folder, check: installed) == nil)
    let edited = ProjectToolInspection.inspect(folder)
    precondition(edited.report["state"] == "mismatch" && edited.report["component"] == "Orange-Project.command")
    print("SETUP_TOOLS verified=true missing=true linkedDenied=true coder=true modifiedDenied=true replacedHelperDenied=true lateModelDenied=true sharedWritableDenied=true")
  }
}
