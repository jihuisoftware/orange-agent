import CryptoKit
import Darwin
import Foundation

/// Inspect a single user-selected Orange-Project directory without launching it.
/// Only files named by the pinned program manifest, launcher, and optional
/// default model are read. Never return a path, token, or executable handle.
enum ProjectToolInspection {
  // The unified app pins the accompanying programs in its signed Info.plist.
  // Older development checkouts use the original static kit pins.
  static let manifest = (Bundle.main.object(forInfoDictionaryKey: "OrangeProjectManifest") as? String) ?? "4e812f20e39e3695d3eb4c1c878d05a11112e3ef0d3ccc6f3478ef96d66bbe8e"
  static let launcher = (Bundle.main.object(forInfoDictionaryKey: "OrangeProjectLauncher") as? String) ?? "27e7b059c679733d1cb8230222bbad53ae9d6772065bdd1c231ecd1f9b53b988"
  static let coder = "1d9614638d18024d0fbb36575a15f1302a3adf044df10345688ec4f6e1c4ff32"
  static let weight = "models/qwen2.5-coder-0.5b-instruct-q4_k_m.gguf"

  private enum Failure: String, Error {
    case missing, unsafe, unreadable, changed, mismatch, notExecutable
  }

  private static func file(_ path: String, digest: String, executable: Bool = false,
                           limit: Int = 32 * 1024 * 1024, capture: Bool = false) throws -> (stat, Data) {
    let fd = WorkerInspection.openFile(path)
    guard fd >= 0 else {
      if errno == ENOENT { throw Failure.missing }
      throw errno == ELOOP ? Failure.unsafe : Failure.unreadable
    }
    defer { Darwin.close(fd) }
    var original = stat()
    guard fstat(fd, &original) == 0, original.st_mode & S_IFMT == S_IFREG,
          original.st_nlink == 1, original.st_mode & 0o7022 == 0,
          original.st_uid == geteuid() || original.st_uid == 0 else { throw Failure.unsafe }
    guard !executable || original.st_mode & 0o111 != 0 else { throw Failure.notExecutable }
    guard (1...limit).contains(Int(original.st_size)) else { throw Failure.mismatch }
    var hash = SHA256(), buffer = [UInt8](repeating: 0, count: 131072)
    var remaining = Int(original.st_size), content = Data()
    while remaining > 0 {
      let n = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, min($0.count, remaining)) }
      if n < 0 && errno == EINTR { continue }
      guard n > 0 else { throw Failure.changed }
      buffer.withUnsafeBytes { hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[..<n])) }
      if capture { content.append(contentsOf: buffer.prefix(n)) }
      remaining -= n
    }
    var after = stat()
    guard fstat(fd, &after) == 0, WorkerInspection.sameFile(original, after) else { throw Failure.changed }
    guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == digest else { throw Failure.mismatch }
    return (original, content)
  }

  // This evidence lives only for the duration of the native picker callback.
  // Dart receives the display report, never the file identities or a URL.
  struct Check {
    let report: [String: String]
    fileprivate let files: [(String, stat)]
    fileprivate let directory: stat

    fileprivate init(_ report: [String: String], files: [(String, stat)] = [],
                     directory: stat = stat()) {
      self.report = report
      self.files = files
      self.directory = directory
    }
  }

  private static func directory(_ root: URL) -> (stat, Bool)? {
    guard root.isFileURL, root.path.hasPrefix("/"), !root.path.utf8.contains(0) else { return nil }
    var url = root
    url.removeAllCachedResourceValues()
    guard let volume = try? url.resourceValues(forKeys: [
      .volumeIsLocalKey, .volumeIsReadOnlyKey, .isUbiquitousItemKey
    ]), volume.volumeIsLocal == true, volume.isUbiquitousItem != true,
      let readOnly = volume.volumeIsReadOnly else { return nil }
    let fd = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
    guard fd >= 0 else { return nil }
    defer { Darwin.close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & 0o022 == 0,
          info.st_uid == geteuid() || info.st_uid == 0 else { return nil }
    return (info, readOnly || !FileManager.default.isWritableFile(atPath: root.path))
  }

  private static func unchanged(_ root: URL, files: [(String, stat)]) -> Bool {
    for (component, original) in files {
      let fd = WorkerInspection.openFile(root.appendingPathComponent(component).path)
      guard fd >= 0 else { return false }
      defer { Darwin.close(fd) }
      var final = stat()
      guard fstat(fd, &final) == 0, WorkerInspection.sameFile(original, final) else { return false }
    }
    return true
  }

  // The selection can change between the background hash pass and the
  // main-thread handoff. Check every observed identity, including absence.
  static func launchURL(_ root: URL, check: Check) -> URL? {
    let report = check.report
    guard report["state"] == "verified", report["volume"] == "local",
          report["coder"] == "verified" || report["coder"] == "missing",
          let (latest, readOnly) = directory(root), !readOnly,
          WorkerInspection.sameFile(check.directory, latest),
          !check.files.isEmpty, unchanged(root, files: check.files) else { return nil }
    if report["coder"] == "missing" {
      let fd = WorkerInspection.openFile(root.appendingPathComponent(weight).path)
      if fd >= 0 { Darwin.close(fd); return nil }
      guard errno == ENOENT else { return nil }
    }
    let command = root.appendingPathComponent("Orange-Project.command")
    guard (try? file(command.path, digest: launcher, executable: true, limit: 65536)) != nil,
          (try? file(root.appendingPathComponent("PROGRAMS.sha256").path,
                     digest: manifest, limit: 4096)) != nil else { return nil }
    return command
  }

  static func inspect(_ root: URL) -> Check {
    guard let (folder, readOnly) = directory(root) else { return Check(["state": "unsafeDirectory"]) }
    var inspected: [(String, stat)] = []
    var name = "PROGRAMS.sha256"
    do {
      let (info, data) = try file(root.appendingPathComponent(name).path, digest: manifest,
                                  limit: 4096, capture: true)
      inspected.append((name, info))
      name = "Orange-Project.command"
      inspected.append((name, try file(root.appendingPathComponent(name).path,
                                       digest: launcher, executable: true).0))
      for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
        let fields = line.components(separatedBy: "  ")
        guard fields.count == 2 else { throw Failure.mismatch }
        name = fields[1]
        let isProgram = name == "orange-project" || name == "bin/llama-server"
        guard isProgram || (name.hasPrefix("archives/") && !name.contains("..")) else {
          throw Failure.mismatch
        }
        let checked = try file(root.appendingPathComponent(name).path, digest: fields[0], executable: isProgram)
        inspected.append((name, checked.0))
      }
      var model = "verified"
      do {
        let check = try file(root.appendingPathComponent(weight).path, digest: coder, limit: 491400064)
        inspected.append((weight, check.0))
      } catch let error as Failure {
        model = error.rawValue
      }
      guard unchanged(root, files: inspected) else { throw Failure.changed }
      return Check(["state": "verified", "coder": model, "volume": readOnly ? "readOnly" : "local"],
                   files: inspected, directory: folder)
    } catch let error as Failure {
      return Check(["state": error.rawValue, "component": name])
    } catch {
      return Check(["state": "unreadable", "component": name])
    }
  }
}
