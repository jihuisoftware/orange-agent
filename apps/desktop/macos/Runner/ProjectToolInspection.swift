import CryptoKit
import Darwin
import Foundation

/// Inspect a single user-selected Orange-Project directory without launching it.
/// Only files named by the pinned program manifest, launcher, and optional
/// default model are read. Never return a path, token, or executable handle.
enum ProjectToolInspection {
  // Orange-Project 734f7ad, packaged with the personal Mac development image.
  static let manifest = "a25c07fa0d9420952b522a1be62af20bb0a1d35ca104add67259fbc03353516d"
  static let launcher = "62827971bb08a269a0ba6c4efc0e68dbf4ec905920280c536c4fb24a6c1e8c99"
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

  static func inspect(_ root: URL) -> [String: String] {
    guard root.isFileURL, root.path.hasPrefix("/"), !root.path.utf8.contains(0) else {
      return ["state": "unsafe"]
    }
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
      for (component, original) in inspected {
        name = component
        let fd = WorkerInspection.openFile(root.appendingPathComponent(component).path)
        guard fd >= 0 else { throw Failure.changed }
        defer { Darwin.close(fd) }
        var final = stat()
        guard fstat(fd, &final) == 0, WorkerInspection.sameFile(original, final) else { throw Failure.changed }
      }
      let readOnly = (try? root.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly == true
      return ["state": "verified", "coder": model, "volume": readOnly ? "readOnly" : "local"]
    } catch let error as Failure {
      return ["state": error.rawValue, "component": name]
    } catch {
      return ["state": "unreadable", "component": name]
    }
  }
}
