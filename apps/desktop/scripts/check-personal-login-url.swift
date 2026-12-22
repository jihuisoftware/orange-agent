import Foundation

@main struct TestLoginURL {
  static func main() {
    let service = "https://127.0.0.1:43122"
    let start = service + "/api/v1/auth/desktop-job?grant=" + UUID().uuidString.lowercased() + "&verifier="
    let safe = start + String(repeating: "b", count: 64)
    precondition(PersonalLoginURL.checked(safe, origin: service)?.absoluteString == safe)
    for route in ["desktop-supply","desktop-supply-control", "desktop-supply-interrupt", "desktop-supply-settings","desktop-supply-statement", "desktop-delivery-review", "desktop-supply-sharing", "desktop-text-order", "desktop-text-result", "desktop-text-stream", "desktop-media", "desktop-text-cancel", "desktop-test-checkout", "desktop-test-refund", "desktop-wallet-activity"] {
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
    let checkout = "https://checkout.stripe.com/c/pay/cs_test_Example1#opaque"
    precondition(PersonalLoginURL.testCheckout(checkout)?.absoluteString == checkout)
    for bad in [safe, checkout.replacingOccurrences(of: "cs_test", with: "cs_live"),
                checkout.replacingOccurrences(of: "stripe.com", with: "stripe.com.invalid"),
                checkout.replacingOccurrences(of: "checkout.", with: "user@checkout."),
                checkout.replacingOccurrences(of: "/c/", with: ":443/c/"),
                checkout.replacingOccurrences(of: "#opaque", with: "?return=bad"),
                checkout.replacingOccurrences(of: "Example1", with: ""),
                checkout.replacingOccurrences(of: "Example1", with: "a%2Fb"),
                checkout + "\n", checkout + String(repeating: "x", count: 8192)] {
      precondition(PersonalLoginURL.testCheckout(bad) == nil)
    }
    print("PASS test-only Stripe destination and rejection of ten invalid transitions")
    print("PASS pinned macOS login route and rejection of eight unexpected destinations")
  }
}
