import CryptoKit
import Darwin
import Foundation
import Security

/// Read only the user-selected file. This is a point-in-time observation,
/// never a capability for a later launch or a claim about device enrollment.
enum WorkerInspection {
  struct Pin: Decodable {
    let schema: String
    let target: String
    let revision: String
    let archive_sha256: String
    let bytes: Int
    let sha256: String
    let cdhash: String

    var archiveName: String {
      "orange-personal-macos-arm64-\(archive_sha256.prefix(16)).tar.gz"
    }

    var valid: Bool {
      func hex(_ s: String, _ count: Int) -> Bool {
        s.utf8.count == count && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
      }
      return schema == "orange-personal-worker-v1" && target == "aarch64-apple-darwin" &&
        (1...134217728).contains(bytes) && hex(sha256, 64) && hex(cdhash, 40) &&
        hex(revision, 40) && hex(archive_sha256, 64)
    }
  }

  private struct Marker: Decodable {
    let schema: String
    let personal_worker: Pin
  }

  static func bundledPin() -> Pin? {
    guard let url = Bundle.main.url(forResource: "orange-model-embed", withExtension: "json"),
          let data = try? Data(contentsOf: url), data.count <= 65536,
          let marker = try? JSONDecoder().decode(Marker.self, from: data),
          marker.schema == "orange-model-embed-v1", marker.personal_worker.valid else { return nil }
    return marker.personal_worker
  }

  static func parsePID(_ value: String) -> pid_t? {
    guard let pid = Int32(value), pid > 1, String(pid) == value else { return nil }
    return pid
  }

  fileprivate static func sameFile(_ a: stat, _ b: stat) -> Bool {
    a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_nlink == b.st_nlink &&
      a.st_size == b.st_size && a.st_mode == b.st_mode && a.st_uid == b.st_uid &&
      a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec &&
      a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec
  }

  // Query only the PID the user supplied. A denied query, reused PID or a
  // separate copy at a different inode never counts as positive evidence.
  private static func matches(_ pid: pid_t, _ pin: Pin, _ original: stat) -> Bool {
    let flags = SecCSFlags(rawValue: 0)
    let attributes = [kSecGuestAttributePid as String: NSNumber(value: pid)] as CFDictionary
    var guest: SecCode?
    var requirement: SecRequirement?
    var executable: SecStaticCode?
    var location: CFURL?
    var current = stat()
    let expression = "cdhash H\"\(pin.cdhash)\"" as CFString
    guard pid > 1,
          SecRequirementCreateWithString(expression, flags, &requirement) == errSecSuccess, let requirement,
          SecCodeCopyGuestWithAttributes(nil, attributes, flags, &guest) == errSecSuccess, let guest,
          SecCodeCopyStaticCode(guest, flags, &executable) == errSecSuccess, let executable,
          SecCodeCopyPath(executable, flags, &location) == errSecSuccess, let location,
          Darwin.lstat((location as URL).path, &current) == 0, sameFile(original, current),
          SecCodeCheckValidity(guest, flags, requirement) == errSecSuccess else { return false }
    return true
  }

  fileprivate static func openFile(_ path: String) -> Int32 {
    Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK | O_NOCTTY)
  }

  static func inspect(_ url: URL, pin: Pin, pid: pid_t?) -> [String: String] {
    verify(url, pin: pin, pid: pid, archive: false)
  }

  static func inspectArchive(_ url: URL, pin: Pin) -> [String: String] {
    verify(url, pin: pin, pid: nil, archive: true)
  }

  private static func verify(_ url: URL, pin: Pin, pid: pid_t?, archive: Bool) -> [String: String] {
    #if !arch(arm64)
    return ["state": "unsupported"]
    #else
    guard pin.valid else { return ["state": "invalidPin"] }
    guard url.isFileURL, url.lastPathComponent == (archive ? pin.archiveName : "orange-worker"),
          url.path.hasPrefix("/"), !url.path.utf8.contains(0) else { return ["state": "wrongFile"] }
    let path = url.path
    var initial = stat()
    guard Darwin.lstat(path, &initial) == 0 else { return ["state": "unavailable"] }
    guard initial.st_mode & S_IFMT == S_IFREG, initial.st_nlink == 1,
          initial.st_uid == geteuid() || initial.st_uid == 0,
          initial.st_mode & 0o7022 == 0 else { return ["state": "unsafe"] }
    if archive {
      guard (1...268435456).contains(initial.st_size) else { return ["state": "mismatch"] }
    } else {
      guard initial.st_mode & 0o100 != 0 else { return ["state": "notExecutable"] }
      guard initial.st_size == pin.bytes else { return ["state": "mismatch"] }
    }

    let fd = openFile(path)
    guard fd >= 0 else { return ["state": "unavailable"] }
    defer { Darwin.close(fd) }
    var opened = stat()
    guard fstat(fd, &opened) == 0, sameFile(initial, opened) else { return ["state": "changed"] }
    var hash = SHA256()
    var remaining = Int(initial.st_size)
    var buffer = [UInt8](repeating: 0, count: 65536)
    while remaining > 0 {
      let count = buffer.withUnsafeMutableBytes {
        Darwin.read(fd, $0.baseAddress, min($0.count, remaining))
      }
      if count < 0 && errno == EINTR { continue }
      guard count > 0 else { return ["state": "changed"] }
      buffer.withUnsafeBytes { hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[..<count])) }
      remaining -= count
    }
    let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
    guard digest == (archive ? pin.archive_sha256 : pin.sha256) else { return ["state": "mismatch"] }
    let observation = pid.map { matches($0, pin, opened) ? "matched" : "unknown" } ?? "notRequested"

    var final = stat()
    let again = openFile(path)
    guard again >= 0 else { return ["state": "changed"] }
    defer { Darwin.close(again) }
    guard fstat(fd, &final) == 0, sameFile(opened, final),
          fstat(again, &final) == 0, sameFile(opened, final) else { return ["state": "changed"] }
    if archive {
      return ["state": "archiveVerified", "revision": String(pin.revision.prefix(12)), "digest": digest]
    }
    return ["state": "verified", "revision": String(pin.revision.prefix(12)), "process": observation]
    #endif
  }
}

/// Snapshot only. Rust validates the offer and issues the short-lived review.
/// No path or reusable file permission crosses the channel.
enum OwnedPairFile {
  static func read(_ url: URL) -> String? {
    guard url.isFileURL, url.lastPathComponent == "pair.json" else { return nil }
    let path = url.path
    var initial = stat()
    guard Darwin.lstat(path, &initial) == 0, initial.st_mode & S_IFMT == S_IFREG,
          initial.st_uid == geteuid(), initial.st_nlink == 1,
          [0o600, 0o400].contains(initial.st_mode & 0o7777),
          (1...20000).contains(initial.st_size) else { return nil }
    let fd = WorkerInspection.openFile(path)
    guard fd >= 0 else { return nil }
    defer { Darwin.close(fd) }
    var actual = stat()
    guard fstat(fd, &actual) == 0, WorkerInspection.sameFile(initial, actual),
          let values = try? url.resourceValues(forKeys: [.volumeIsLocalKey, .isUbiquitousItemKey]),
          values.volumeIsLocal == true, values.isUbiquitousItem != true else { return nil }
    let count = Int(initial.st_size)
    var buffer = [UInt8](repeating: 0, count: count)
    guard Darwin.read(fd, &buffer, count) == count,
          fstat(fd, &actual) == 0, WorkerInspection.sameFile(initial, actual) else { return nil }
    let again = WorkerInspection.openFile(path)
    guard again >= 0 else { return nil }
    defer { Darwin.close(again) }
    guard fstat(again, &actual) == 0, WorkerInspection.sameFile(initial, actual) else { return nil }
    return String(bytes: buffer, encoding: .utf8)
  }
}
