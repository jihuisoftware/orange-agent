import CryptoKit
import Darwin
import Foundation

// Intercept every request inside a private ephemeral NSURLSession. This fixture
// cannot open a socket or change any system network or trust setting.
final class Fixture: URLProtocol {
  static var manifests: [Data] = []
  static var downloads = 0
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    guard let url = request.url, url.host == "test.invalid" else { fatalError("non-test origin") }
    let status = url.path == "/redirect" ? 302 : 200
    let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                   headerFields: ["Location": "https://untrusted.invalid/"])!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    if url.path == "/desktop/macos-arm64/manifest.json" {
      client?.urlProtocol(self, didLoad: Self.manifests.removeFirst())
      client?.urlProtocolDidFinishLoading(self)
      return
    }
    if url.path.hasPrefix("/desktop/macos-arm64/") { Self.downloads += 1 }
    if url.path == "/lost" {
      client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
      return
    }
    for part in ["trusted", "-package"] { client?.urlProtocol(self, didLoad: Data(part.utf8)) }
    client?.urlProtocolDidFinishLoading(self)
  }
  override func stopLoading() {}
}

@main struct UpdateCheck {
  typealias U = DesktopUpdate
  static func refused(_ expected: U.Failure, line: UInt = #line, _ run: () throws -> Void) {
    do { try run(); fatalError("accepted forbidden update step") }
    catch let e as U.Failure { precondition(e == expected, "line \(line) expected \(expected), got \(e)") }
    catch { fatalError("unexpected error \(error)") }
  }
  static func fetch(_ path: String, _ maximum: Int, _ allowed: Bool) {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [Fixture.self]
    let done = DispatchSemaphore(value: 0)
    UpdateTransfer.fetch(URL(string: "https://test.invalid" + path)!, maximum: maximum, configuration: config) { result in
      switch result {
      case .success(let file):
        let bytes = try? Data(contentsOf: file)
        precondition(allowed && bytes == Data("trusted-package".utf8))
      case .failure:
        precondition(!allowed)
      }
      done.signal()
    }
    precondition(done.wait(timeout: .now() + 8) == .success)
  }
  static func main() throws {
    let args = CommandLine.arguments
    if args.count == 3 && args[1] == "current" {
      let report = try U.running(URL(fileURLWithPath: args[2])).report
      print(String(decoding: try JSONSerialization.data(withJSONObject: report), as: UTF8.self))
      return
    }
    precondition(args.count == 7)
    let policy = try JSONDecoder().decode(U.Policy.self, from: Data(contentsOf: URL(fileURLWithPath: args[1])))
    precondition(policy.feed == nil && policy.local.count == 2)
    let tmp = URL(fileURLWithPath: args[2])
    for (i, pin) in policy.local.enumerated() {
      let archive = URL(fileURLWithPath: args[3+i*2])
      let app = URL(fileURLWithPath: args[4+i*2])
      let archiveReport = try U.inspect(archive, policy: policy, system: "14.0.1")
      let appReport = try U.inspect(app, policy: policy, system: "27.2")
      precondition(archiveReport["state"] == "localArchive" && archiveReport["archive"] == pin.archive)
      precondition(archiveReport["label"] == pin.label && archiveReport["modelCompatible"] == "no")
      precondition(appReport["state"] == "localApp" && appReport["archive"] == pin.archive)
      precondition(appReport["label"] == pin.label && appReport["modelCompatible"] == "yes")
      let link = tmp.appendingPathComponent("link-\(i)")
      try FileManager.default.createSymbolicLink(at: link, withDestinationURL: archive)
      refused(.fileRefused) { _ = try U.inspect(link, policy: policy, system: "27.2") }
      let appLink = tmp.appendingPathComponent("alias-\(i).app")
      try FileManager.default.createSymbolicLink(at: appLink, withDestinationURL: app)
      refused(.fileRefused) { _ = try U.inspect(appLink, policy: policy, system: "27.2") }
      let bad = tmp.appendingPathComponent("damaged-\(i)")
      try FileManager.default.copyItem(at: archive, to: bad)
      let file = try FileHandle(forWritingTo: bad)
      try file.write(contentsOf: Data([0,0,0,0]))
      try file.close()
      refused(.changed) { _ = try U.inspect(bad, policy: policy, system: "27.2") }
      let corrupt = tmp.appendingPathComponent("corrupt-\(i).app")
      try FileManager.default.copyItem(at: app, to: corrupt)
      let resource = corrupt.appendingPathComponent("Contents/Resources/orange-model-embed.json")
      let fd = Darwin.open(resource.path, O_WRONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
      var st = stat()
      precondition(fd >= 0 && fstat(fd, &st) == 0 && st.st_mode & S_IFMT == S_IFREG && st.st_nlink == 1)
      let damage = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
      try damage.write(contentsOf: Data([0]))
      try damage.close()
      refused(.signatureInvalid) { _ = try U.inspect(corrupt, policy: policy, system: "27.2") }
    }
    print("PASS both pinned downloads and signed applications; rejected links, changed bytes and broken signatures")
    let key = Curve25519.Signing.PrivateKey()
    let pub = key.publicKey.rawRepresentation.base64EncodedString()
    let other = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString()
    let fixture = Data("trusted-package".utf8)
    let hash = U.hex(SHA256.hash(data: fixture))
    func signed(_ changes: [String:Any] = [:], duplicate: Bool = false) throws -> Data {
      var row:[String:Any] = [
        "schema":1,"bundle":U.identifier,"platform":"macos-arm64","version":"0.2.0","build":3,
        "minimumOS":"12.0","modelOS":"27.2","minProtocol":1,"maxProtocol":1,"minBuild":1,
        "revokedBuilds":[Int](),"rollbackBuilds":[2],"sequence":15,"issued":999,"expires":1200,
        "size":fixture.count,"archive":hash,"worker":String(repeating:"b",count:64),"runtime":String(repeating:"a",count:40)]
      for (k,v) in changes { row[k] = v }
      // Independently encode the canonical ASCII key order. Foundation's
      // JSONSerialization.sortedKeys uses a different mixed-case ordering.
      let pairs = try row.keys.sorted().map { key -> String in
        let encoded = try JSONSerialization.data(withJSONObject: row[key]!, options: [.fragmentsAllowed,.withoutEscapingSlashes])
        return "\"\(key)\":" + String(decoding: encoded, as: UTF8.self)
      }
      var payload = Data(("{" + pairs.joined(separator: ",") + "}").utf8)
      if duplicate { payload = Data("{\"build\":3,".utf8) + payload.dropFirst() }
      let signature = try key.signature(for: Data("orange.desktop.update.v1\0".utf8) + payload)
      return try U.canonical(U.Envelope(payload: payload.base64EncodedString(), signature: signature.base64EncodedString()))
    }
    let raw = try signed()
    let suite = "orange.update.check." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let feed = U.Feed(origin: "https://test.invalid", team: "AAAAA12345", publicKey: pub)
    let configured = U.Policy(format: 1, platform: policy.platform, protocol: 1, feed: feed, local: policy.local)
    func check(_ bytes: Data, source: U.Policy? = nil, trusted: Bool = true) throws -> U.Report {
      let application = U.Running(policy: source ?? configured, build: 2, system: "27.2.1",
            signature: U.Identity(hash: "test",publisher: trusted),report: [:])
      let manifest = try U.verified(bytes, key: pub, now: 1000)
      return try U.accept(manifest, digest: U.hex(SHA256.hash(data: bytes)), running: application, defaults: defaults)
    }
    refused(.unconfigured) { _ = try check(raw, source: policy) }
    refused(.identityInvalid) { _ = try check(raw, trusted: false) }
    refused(.signatureInvalid) { _ = try U.verified(raw, key: other, now: 1000) }
    refused(.signatureInvalid) { _ = try U.verified(raw + Data([32]), key: pub, now: 1000) }
    refused(.invalidManifest) { _ = try check(signed(duplicate:true)) }
    refused(.invalidManifest) { _ = try check(signed(["downloadURL":"https://untrusted.invalid/a"])) }
    refused(.invalidManifest) { _ = try check(signed(["platform":"linux"])) }
    refused(.invalidManifest) { _ = try check(signed(["size":U.limit+1])) }
    refused(.expired) { _ = try U.verified(raw, key: pub, now: 1200) }
    let accepted = try check(raw)
    precondition(accepted["state"] == "available" && accepted["rollback"] == "allowed")
    refused(.stale) { _ = try check(signed(["sequence":14])) }
    refused(.stale) { _ = try check(signed(["build":4])) }
    let revoked = try check(signed(["sequence":16,"revokedBuilds":[2,3]]))
    precondition(revoked["state"] == "revoked" && revoked["rollback"] == "denied" && revoked["currentAllowed"] == "no")
    refused(.stale) { _ = try check(signed(["sequence":17])) }
    let incompatible = try check(signed(["sequence":17,"build":4,"revokedBuilds":[2,3],"maxProtocol":3,"minProtocol":2]))
    precondition(incompatible["state"] == "incompatible")
    let downgrade = try check(signed(["sequence":18,"build":1,"revokedBuilds":[2,3]]))
    precondition(downgrade["state"] == "stale")
    let floor = try check(signed(["sequence":19,"minBuild":3,"build":4,"revokedBuilds":[2,3]]))
    precondition(floor["rollback"] == "denied")
    print("PASS signed manifests, canonical fields, expiration, protocol, sequence, build floor, revocation and fallback denial")
    fetch("/ok", 15, true)
    fetch("/redirect", 15, false)
    fetch("/lost", 15, false)
    fetch("/large", 14, false)
    let save = tmp.appendingPathComponent("verified.tar.gz")
    refused(.changed) { try U.export(Data("unverified".utf8),digest: hash,to: save) }
    precondition(!FileManager.default.fileExists(atPath: save.path))
    try U.export(fixture,digest: hash,to: save)
    refused(.fileRefused) { try U.export(fixture,digest: hash,to: save) }
    let saved = try Data(contentsOf: save)
    precondition(saved == fixture)
    let now = Int(Date().timeIntervalSince1970)
    let document = try signed(["sequence":20,"build":4,"minBuild":3,"revokedBuilds":[2,3],"issued":now-1,"expires":now+3600])
    let withdrawn = try signed(["sequence":21,"build":4,"minBuild":3,"revokedBuilds":[2,3,4],"issued":now-1,"expires":now+3600])
    let digest = U.hex(SHA256.hash(data: document))
    let current = U.Running(policy:configured,build:2,system:"27.2.1",signature:U.Identity(hash:"test",publisher:true),report:[:])
    func transaction(_ documents: [Data], _ confirmation: String?, _ expected: String) -> URL {
      let target = tmp.appendingPathComponent(UUID().uuidString + ".tar.gz")
      Fixture.manifests = documents
      let config = URLSessionConfiguration.ephemeral
      config.protocolClasses = [Fixture.self]
      let done = DispatchSemaphore(value: 0)
      U.perform(current:current,confirmed:confirmation,destination:target,configuration:config,defaults:defaults) { report in
        precondition(report["state"] == expected, "Unexpected transfer state")
        done.signal()
      }
      precondition(done.wait(timeout:.now()+10) == .success)
      precondition(Fixture.manifests.isEmpty)
      precondition(FileManager.default.fileExists(atPath: target.path) == (expected=="downloaded"))
      return target
    }
    _ = transaction([document],nil,"available")
    _ = transaction([document],hash,"changed")
    precondition(Fixture.downloads == 0)
    let destination = transaction([document,document],digest,"downloaded")
    let actual = try Data(contentsOf:destination)
    precondition(actual == fixture)
    _ = transaction([document,withdrawn],digest,"changed")
    precondition(Fixture.downloads == 2)
    print("PASS complete signed check, explicit consent binding and withdrawal before export")
    print("PASS isolated transport, redirect and size refusal, interrupted fetch and no-clobber export")
  }
}
