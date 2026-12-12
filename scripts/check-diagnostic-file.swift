import Foundation

@main
struct CheckDiagnosticFile {
  static func main() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let text = """
    {
      "schema": "orange.personal-diagnostics.v1",
      "system": "macos",
      "os_version": "27.2.0",
      "desktop_version": "0.1.0",
      "logical_processors": 8,
      "host_contract": "desktop-host.v1",
      "runtime_version": "0.1.0",
      "runtime_revision": "0123456789abcdef0123456789abcdef01234567",
      "read_tools": 6,
      "edit_tools": 2,
      "model_events": [{"phase":"failed","failure":"MODEL_HOST_EXITED","installed":true}]
    }
    """
    guard let report = DiagnosticFile(text) else { fatalError("Valid report refused") }
    let url = root.appendingPathComponent("preview.json")
    try report.write(to: url)
    let saved = try Data(contentsOf: url)
    precondition(saved == Data(text.utf8))
    let invalid = [
      text.replacingOccurrences(of: "failed", with: "file:///Users/private"),
      text.replacingOccurrences(of: "MODEL_HOST_EXITED", with: "secret?token=123"),
      text.replacingOccurrences(of: "27.2.0", with: "27.2.0?sig=abcdef"),
      text.replacingOccurrences(of: "\"read_tools\": 6", with: "\"read_tools\": true"),
      text.replacingOccurrences(of: "\"edit_tools\": 2", with: "\"owner\": \"private\""),
      text.replacingOccurrences(of: "\"system\":", with: "\"system\":\"untrusted\",\"system\":"),
      text.replacingOccurrences(of: "\"installed\":true", with: "\"installed\":1"),
      text + String(repeating:" ", count:8192)
    ]
    for rejected in invalid { precondition(DiagnosticFile(rejected) == nil) }
    do {
      try report.write(to: root.appendingPathComponent("blocked.txt"))
      fatalError("Unexpected extension accepted")
    } catch {}
    let unchanged = try Data(contentsOf: url)
    precondition(unchanged == saved)
    print("PASS exact preview bytes, private fields, duplicate keys, type, size, extension and failed write isolation")
  }
}
