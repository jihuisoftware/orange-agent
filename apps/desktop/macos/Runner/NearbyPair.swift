import Foundation
import CryptoKit
import Darwin

/// Browse only on request. Never connect to an advertiser from a delegate callback.
final class NearbyPair: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
  private let browser = NetServiceBrowser()
  private var pending = [NetService]()
  private var results = [String: [String: String]]()
  private var completion: (([[String: String]]?) -> Void)?

  func browse(_ reply: @escaping ([[String: String]]?) -> Void) {
    guard completion == nil else { reply(nil); return }
    completion = reply
    browser.delegate = self
    browser.searchForServices(ofType: "_orangepair._tcp.", inDomain: "local.")
    DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
      self?.finish(true)
    }
  }

  private func finish(_ success: Bool) {
    guard let reply = completion else { return }
    completion = nil
    browser.delegate = nil
    browser.stop()
    for service in pending { service.delegate = nil; service.stop() }
    pending.removeAll()
    reply(success ? Array(results.values) : nil)
    results.removeAll()
  }

  func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errors: [String: NSNumber]) {
    finish(false)
  }

  func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
    guard completion != nil, pending.count < 20 else { return }
    pending.append(service)
    service.delegate = self
    service.resolve(withTimeout: 3)
  }

  func netServiceDidResolveAddress(_ sender: NetService) {
    guard completion != nil, let raw = sender.txtRecordData(), raw.count <= 1450,
          (1024...65535).contains(sender.port) else { return }
    let txt = NetService.dictionary(fromTXTRecord: raw)
    func field(_ key: String) -> String {
      String(data: txt[key] ?? Data(), encoding: .ascii) ?? ""
    }
    let ip = field("ip")
    guard field("v") == "1", sender.addresses?.contains(where: { data in
      guard data.count >= MemoryLayout<sockaddr_in>.size else { return false }
      var address = sockaddr_in()
      _ = withUnsafeMutableBytes(of: &address) { data.copyBytes(to: $0) }
      return address.sin_family == AF_INET && String(cString: inet_ntoa(address.sin_addr)) == ip
    }) == true else { return }
    let b64 = (0..<5).map { field("c" + String($0)) }.joined()
    guard let cert = Data(base64Encoded: b64), (100...675).contains(cert.count) else { return }
    let mark = SHA256.hash(data: cert).prefix(6).map { String(format: "%02X", $0) }.joined()
    results[field("device")] = ["ip": ip, "port": String(sender.port), "target": field("target"),
      "device": field("device"), "model": field("model"), "cert": b64, "mark": mark]
  }
}
