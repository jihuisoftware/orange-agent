import Darwin
import Foundation

@main
struct CheckPair {
  static func main() throws {
    let fs = FileManager.default
    // macOS aliases /var to /private/var. The reader rejects linked ancestors.
    let root = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("oa-pair-" + UUID().uuidString)
    try fs.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? fs.removeItem(at: root) }
    let file = root.appendingPathComponent("pair.json")
    let other = root.appendingPathComponent("else.json")
    let sample = "{\"fixture\":true}"
    func write(_ data: Data, _ mode: mode_t) throws {
      try data.write(to: file)
      precondition(chmod(file.path, mode) == 0)
    }
    try write(Data(), 0o600)
    precondition(OwnedPairFile.read(file) == nil)
    try write(Data([255]), 0o600)
    precondition(OwnedPairFile.read(file) == nil)
    try write(Data(repeating: 65, count: 20001), 0o600)
    precondition(OwnedPairFile.read(file) == nil)
    try write(Data(repeating: 65, count: 20000), 0o600)
    precondition(OwnedPairFile.read(file)?.utf8.count == 20000)
    try write(Data(sample.utf8), 0o644)
    precondition(OwnedPairFile.read(file) == nil)
    precondition(chmod(file.path, 0o400) == 0)
    precondition(OwnedPairFile.read(file) == sample)
    let linkedParent = root.appendingPathComponent("linked")
    try fs.createSymbolicLink(at: linkedParent, withDestinationURL: root)
    precondition(OwnedPairFile.read(linkedParent.appendingPathComponent("pair.json")) == nil)
    try fs.linkItem(at: file, to: other)
    precondition(OwnedPairFile.read(file) == nil)
    try fs.removeItem(at: file)
    precondition(OwnedPairFile.read(other) == nil)
    try fs.createSymbolicLink(at: file, withDestinationURL: other)
    precondition(OwnedPairFile.read(file) == nil)
    try fs.removeItem(at: file)
    precondition(mkfifo(file.path, 0o600) == 0)
    precondition(OwnedPairFile.read(file) == nil)
    try fs.removeItem(at: file)
    try fs.createDirectory(at: file, withIntermediateDirectories: false)
    precondition(OwnedPairFile.read(file) == nil)
    print("PASS private pair snapshot, limits, UTF-8, permissions, filename, hardlink, symlink, FIFO and directory")
  }
}
