import Foundation
import CryptoKit

@main struct CheckPersonalAttachment {
  static func rejected(_ body: () throws -> Void) {
    do { try body(); fatalError("Unexpected file acceptance") } catch { }
  }
  static func main() throws {
    let fm = FileManager.default
    let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? fm.removeItem(at: directory) }
    let bytes = Data("orange 🍊".utf8)
    let expected = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    let url = directory.appendingPathComponent("test.txt")
    let link = directory.appendingPathComponent("other.txt")
    rejected { try PersonalAttachment.save(bytes, to: url, ext: "png", digest: expected) }
    rejected { try PersonalAttachment.save(bytes, to: url, ext: "txt", digest: "wrong") }
    precondition(!fm.fileExists(atPath: url.path))
    try PersonalAttachment.save(bytes, to: url, ext: "txt", digest: expected)
    let found = try PersonalAttachment.read(url)
    let attributes = try fm.attributesOfItem(atPath: url.path)
    precondition(found == bytes && attributes[.posixPermissions] as? Int == 0o600)
    rejected { try PersonalAttachment.save(bytes, to: url, ext: "txt", digest: expected) }
    try fm.createSymbolicLink(at: link, withDestinationURL: url)
    rejected { _ = try PersonalAttachment.read(link) }
    rejected { try PersonalAttachment.save(bytes, to: link, ext: "txt", digest: expected) }
    try fm.removeItem(at: link)
    try fm.linkItem(at: url, to: link)
    rejected { _ = try PersonalAttachment.read(url) }
    try fm.removeItem(at: link)
    let original = try Data(contentsOf: url)
    precondition(original == bytes)
    try Data(repeating: 65, count: 65537).write(to: link)
    rejected { _ = try PersonalAttachment.read(link) }
    print("PASS native file snapshot, size, integrity, 0600, extension, no overwrite and link rejection")
  }
}
