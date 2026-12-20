import Foundation

enum PersonalLoginURL {
  static func checked(_ supplied: String, origin: String) -> URL? {
    let starts = ["desktop-job", "desktop-supply", "desktop-supply-control", "desktop-supply-interrupt", "desktop-supply-settings","desktop-supply-statement", "desktop-delivery-review", "desktop-supply-sharing", "desktop-text-order", "desktop-text-result", "desktop-text-stream", "desktop-media", "desktop-text-cancel", "desktop-test-checkout", "desktop-test-refund", "desktop-wallet-activity"].map { origin + "/api/v1/auth/" + $0 + "?grant=" }
    guard let target = URLComponents(string: origin), target.scheme == "https",
          target.host != nil, target.user == nil, target.password == nil,
          target.path.isEmpty, target.query == nil, target.fragment == nil,
          let start = starts.first(where: { supplied.hasPrefix($0) }), supplied.utf8.count <= 1024 else { return nil }
    let fields = supplied.dropFirst(start.count).components(separatedBy: "&verifier=")
    guard fields.count == 2, let grant = UUID(uuidString: fields[0]),
          grant.uuidString.lowercased() == fields[0],
          fields[1].utf8.count == 64, fields[1].utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
          let result = URL(string: supplied), result.absoluteString == supplied else { return nil }
    return result
  }
}

extension PersonalLoginURL {
  static func testCheckout(_ raw: String) -> URL? {
    let prefix = "https://checkout.stripe.com/c/pay/cs_test_"
    guard raw.hasPrefix(prefix), raw.utf8.count <= 8192,
          raw.utf8.allSatisfy({ (33...126).contains($0) && $0 != 92 }),
          let url = URL(string: raw), url.absoluteString == raw,
          url.user == nil, url.password == nil, url.port == nil, url.query == nil,
          url.host == "checkout.stripe.com", url.scheme == "https" else { return nil }
    let session = raw.dropFirst(prefix.count).prefix(while: { $0 != "#" })
    guard !session.isEmpty, session.utf8.count <= 172,
          session.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 95 }) else { return nil }
    return url
  }
}
