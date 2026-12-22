import Foundation

/// Validates the narrow report contract once, before presenting the save panel.
/// Only the bytes seen in the preview can reach the user-selected destination.
struct DiagnosticFile {
  private let bytes: Data

  private static let phases: Set<String> = [
    "idle", "starting", "ready", "stopping", "stopped", "failed", "recovering", "unknown"
  ]
  private static let failures: Set<String> = [
    "MODEL_CONTROL_HEARTBEAT_LOST", "MODEL_CONTROL_SEND_FAILED", "MODEL_HOST_EXITED",
    "MODEL_BACKEND_EXITED", "MODEL_CONTROL_AUTH_FAILED", "MODEL_DIAGNOSTIC_UNAVAILABLE",
    "MODEL_SERVICE_NOT_PACKAGED", "MODEL_RECOVERY_REQUIRED", "MODEL_CLEANUP_UNCONFIRMED",
    "MODEL_INSTANCE_CHANGED", "MODEL_COMMAND_LIMIT", "unknown"
  ]

  init?(_ text: String) {
    let data = Data(text.utf8)
    guard data.count <= 8192,
          let report = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          Set(report.keys) == ["schema", "system", "logical_processors", "host_contract",
                               "os_version", "desktop_version", "runtime_version", "runtime_revision",
                               "read_tools", "edit_tools", "model_events"],
          report["schema"] as? String == "orange.personal-diagnostics.v1",
          report["system"] as? String == "macos",
          let contract = report["host_contract"] as? String, ["desktop-host.v1", "unknown"].contains(contract),
          let revision = report["runtime_revision"] as? String,
          revision == "unknown" || revision.range(of: #"\A[a-f0-9]{40}\z"#, options: .regularExpression) != nil,
          let events = report["model_events"] as? [[String: Any]], events.count <= 20 else { return nil }
    for field in ["desktop_version", "os_version", "runtime_version"] {
      guard let version = report[field] as? String,
            version == "unknown" || version.range(of: #"\A[0-9]{1,4}\.[0-9]{1,4}\.[0-9]{1,4}\z"#, options: .regularExpression) != nil
      else { return nil }
    }
    for field in ["logical_processors", "read_tools", "edit_tools"] {
      guard let number = report[field] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
            let count = report[field] as? Int, (0...65535).contains(count) else { return nil }
    }
    for event in events {
      guard Set(event.keys).isSubset(of: ["phase", "installed", "failure"]),
            let state = event["phase"] as? String, Self.phases.contains(state),
            let installed = event["installed"] as? NSNumber, CFGetTypeID(installed) == CFBooleanGetTypeID() else { return nil }
      if let failure = event["failure"] {
        guard let code = failure as? String, Self.failures.contains(code) else { return nil }
      }
    }
    // Dart emits unescaped ASCII keys and values. Reject duplicate keys, including
    // attempts to smuggle ignored fields into the raw bytes we are about to save.
    let expectedFields = report.count + events.reduce(0) { $0 + $1.count }
    guard !text.contains("\\"), text.filter({ $0 == ":" }).count == expectedFields else { return nil }
    bytes = data
  }

  func write(to url: URL) throws {
    guard url.isFileURL, url.pathExtension.lowercased() == "json" else {
      throw CocoaError(.fileWriteInvalidFileName)
    }
    try bytes.write(to: url, options: .atomic)
  }
}
