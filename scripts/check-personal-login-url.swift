import Foundation

@main struct TestLoginURL {
  static func main() {
    let service = "https://127.0.0.1:43122"
    let start = service + "/api/v1/auth/desktop-job?grant=" + UUID().uuidString.lowercased() + "&verifier="
    let safe = start + String(repeating: "b", count: 64)
    precondition(PersonalLoginURL.checked(safe, origin: service)?.absoluteString == safe)
    for route in ["desktop-supply","desktop-supply-control", "desktop-supply-interrupt", "desktop-supply-settings","desktop-supply-statement", "desktop-text-order"] {
      let personal = safe.replacingOccurrences(of: "desktop-job", with: route)
      precondition(PersonalLoginURL.checked(personal, origin: service)?.absoluteString == personal)
      precondition(PersonalLoginURL.checked(personal + "&grant=x", origin: service) == nil)
      precondition(PersonalLoginURL.checked(personal.replacingOccurrences(of: route, with: route + "-other"), origin: service) == nil)
    }
    for bad in [safe + "#other", safe + "&return=https://example.invalid",
                safe.replacingOccurrences(of: "43122", with: "43123"),
                safe.replacingOccurrences(of: "https:", with: "http:"),
                safe.replacingOccurrences(of: "127.0.0.1", with: "127.0.0.1@example.invalid"),
                safe.replacingOccurrences(of: "/auth/", with: "/../"),
                start + String(repeating: "x", count: 64), safe + "\n"] {
      precondition(PersonalLoginURL.checked(bad, origin: service) == nil)
    }
    print("PASS pinned macOS login route and rejection of eight unexpected destinations")
  }
}
