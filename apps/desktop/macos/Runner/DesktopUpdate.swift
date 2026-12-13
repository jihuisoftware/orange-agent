import CryptoKit
import Darwin
import Foundation
import Security

// Only the signed application can supply the origin and publisher key.
// Flutter can request a refresh or confirm a digest, never supply an endpoint.
enum DesktopUpdate {
  static let identifier = "dev.orangeagent.orangeDesktop"
  static let limit = 96 * 1024 * 1024
  typealias Report = [String: String]
  enum Failure: String, Error {
    case unconfigured, signatureInvalid, identityInvalid, expired, stale, revoked
    case incompatible, changed, downloadFailed, fileRefused, invalidManifest, unavailable
  }
  struct Feed: Codable {
    let origin: String
    let team: String
    let publicKey: String

    var valid: Bool {
      matches(origin, #"https://[a-z0-9-]+(?:\.[a-z0-9-]+)+"#)
        && matches(team, "[A-Z0-9]{10}") && Data(base64Encoded: publicKey)?.count == 32
    }
  }
  struct Local: Decodable {
    let label: String
    let cdhash: String
    let archive: String
    let size: Int
    let version: String
    let minimumOS: String
    let modelOS: String
    let worker: String
    let runtime: String
  }
  struct Policy: Decodable {
    let format: Int
    let platform: String
    let `protocol`: Int
    let feed: Feed?
    let local: [Local]
  }
  struct Marker: Decodable {
    let schema: String
    let configuration: String
    let desktop_update: Policy
    let runtime_commit: String
    let personal_worker: WorkerInspection.Pin
  }
  struct Manifest: Codable {
    let schema: Int
    let bundle: String
    let platform: String
    let version: String
    let build: Int
    let minimumOS: String
    let modelOS: String
    let minProtocol: Int
    let maxProtocol: Int
    let minBuild: Int
    let revokedBuilds: [Int]
    let rollbackBuilds: [Int]
    let sequence: Int
    let issued: Int
    let expires: Int
    let archive: String
    let size: Int
    let worker: String
    let runtime: String
  }
  struct Envelope: Codable {
    let payload: String
    let signature: String
  }
  struct Identity {
    let hash: String
    let publisher: Bool
  }
  struct Running {
    let policy: Policy
    let build: Int
    let system: String
    let signature: Identity
    let report: Report
  }

  static func matches(_ text: String, _ pattern: String) -> Bool {
    text.range(of: "\\A" + pattern + "\\z", options: .regularExpression) != nil
  }

  static func hex<T: Sequence>(_ bytes: T) -> String where T.Element == UInt8 {
    bytes.map { String(format: "%02x", $0) }.joined()
  }

  static func compatible(_ system: String, _ required: String) -> Bool {
    func parts(_ s: String) -> [Int]? {
      guard matches(s, #"(?:0|[1-9][0-9]{0,3})(?:\.(?:0|[1-9][0-9]{0,3})){1,2}"#) else { return nil }
      var values = s.split(separator: ".").compactMap { Int($0) }
      if values.count == 2 { values.append(0) }
      return values
    }
    guard let os = parts(system), let target = parts(required) else { return false }
    return !os.lexicographicallyPrecedes(target)
  }

  static func signature(_ url: URL, feed: Feed?) throws -> Identity {
    var code: SecStaticCode?
    let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode)
    guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess,
          let code, SecStaticCodeCheckValidity(code, flags, nil) == errSecSuccess else { throw Failure.signatureInvalid }
    var raw: CFDictionary?
    guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &raw) == errSecSuccess,
          let info = raw as? [String: Any], let hash = info[kSecCodeInfoUnique as String] as? Data,
          info[kSecCodeInfoIdentifier as String] as? String == identifier else { throw Failure.identityInvalid }
    var trusted = false
    if let feed, feed.valid, info[kSecCodeInfoTeamIdentifier as String] as? String == feed.team {
      var rule: SecRequirement?
      let expression = "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(feed.team)\""
      trusted = SecRequirementCreateWithString(expression as CFString, [], &rule) == errSecSuccess
        && rule != nil && SecStaticCodeCheckValidity(code, flags, rule) == errSecSuccess
    }
    return Identity(hash: hex(hash), publisher: trusted)
  }

  static func running(_ app: URL = Bundle.main.bundleURL) throws -> Running {
    #if !arch(arm64)
    throw Failure.incompatible
    #else
    let contents = app.appendingPathComponent("Contents")
    let markerPath = contents.appendingPathComponent("Resources/orange-model-embed.json")
    let os = ProcessInfo.processInfo.operatingSystemVersion
    let system = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
    guard let info = NSDictionary(contentsOf: contents.appendingPathComponent("Info.plist")),
          info["CFBundleIdentifier"] as? String == identifier,
          let version = info["CFBundleShortVersionString"] as? String, matches(version, #"[0-9]{1,4}\.[0-9]{1,4}\.[0-9]{1,4}"#),
          let raw = info["CFBundleVersion"] as? String, let build = Int(raw), build > 0, String(build) == raw,
          let minimum = info["LSMinimumSystemVersion"] as? String,
          let data = try? Data(contentsOf: markerPath), data.count <= 65536,
          let marker = try? JSONDecoder().decode(Marker.self, from: data),
          marker.configuration == "Release", marker.schema == "orange-model-embed-v1",
          marker.personal_worker.valid, matches(marker.runtime_commit, "[0-9a-f]{40}"),
          let model = try? Data(contentsOf: contents.appendingPathComponent("Resources/OrangeModelService/manifest.json")),
          let manifest = try? JSONSerialization.jsonObject(with: model) as? [String: Any],
          let modelOS = manifest["minimum_macos"] as? String else { throw Failure.unavailable }
    let policy = marker.desktop_update
    guard policy.format == 1 && policy.platform == "macos-arm64" && policy.protocol == 1,
          policy.feed?.valid != false else { throw Failure.invalidManifest }
    let signer = try signature(app, feed: policy.feed)
    let report: Report = [
      "state": "current", "version": version, "build": raw, "platform": policy.platform,
      "system": system, "minimumOS": minimum, "modelOS": modelOS,
      "appCompatible": compatible(system, minimum) ? "yes" : "no",
      "modelCompatible": compatible(system, modelOS) ? "yes" : "no",
      "identity": signer.hash, "signature": signer.publisher ? "publisher" : "local",
      "channel": policy.feed == nil ? "unconfigured" : signer.publisher ? "configured" : "untrusted",
      "worker": marker.personal_worker.revision, "runtime": marker.runtime_commit,
      "protocol": String(policy.protocol)
    ]
    return Running(policy: policy, build: build, system: system, signature: signer, report: report)
    #endif
  }

  // Inspect without launching or unpacking files. Local pins only identify
  // old development packages; they cannot grant installation or rollback.
  static func inspect(_ url: URL, policy: Policy, system: String) throws -> Report {
    guard url.isFileURL else { throw Failure.fileRefused }
    let pin: Local
    let state: String
    if url.pathExtension.lowercased() == "app" {
      let fd = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
      guard fd >= 0 else { throw Failure.fileRefused }
      defer { Darwin.close(fd) }
      var before = stat()
      var after = stat()
      guard fstat(fd, &before) == 0 else { throw Failure.fileRefused }
      let identity = try signature(url, feed: nil)
      guard Darwin.lstat(url.path, &after) == 0, before.st_dev == after.st_dev, before.st_ino == after.st_ino,
            before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
            before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else { throw Failure.changed }
      guard let found = policy.local.first(where: { $0.cdhash == identity.hash }) else { throw Failure.identityInvalid }
      pin = found
      state = "localApp"
    } else {
      let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC | O_NOCTTY)
      guard fd >= 0 else { throw Failure.fileRefused }
      defer { Darwin.close(fd) }
      var before = stat()
      guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG, before.st_nlink == 1,
            before.st_size > 0, before.st_size <= limit,
            policy.local.contains(where: { $0.size == before.st_size }) else { throw Failure.fileRefused }
      var hash = SHA256()
      var buffer = [UInt8](repeating: 0, count: 65536)
      var remaining = Int(before.st_size)
      while remaining > 0 {
        let n = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, min($0.count, remaining)) }
        if n < 0 && errno == EINTR { continue }
        guard n > 0 else { throw Failure.changed }
        hash.update(data: Data(buffer.prefix(n)))
        remaining -= n
      }
      var after = stat()
      guard Darwin.lstat(url.path, &after) == 0, before.st_dev == after.st_dev, before.st_ino == after.st_ino,
            before.st_size == after.st_size, before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
            before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else { throw Failure.changed }
      let digest = hex(hash.finalize())
      guard let found = policy.local.first(where: { $0.archive == digest && $0.size == after.st_size }) else { throw Failure.changed }
      pin = found
      state = "localArchive"
    }
    return ["state": state, "label": pin.label, "version": pin.version, "archive": pin.archive,
            "worker": pin.worker, "runtime": pin.runtime, "minimumOS": pin.minimumOS, "modelOS": pin.modelOS,
            "appCompatible": compatible(system, pin.minimumOS) ? "yes" : "no",
            "modelCompatible": compatible(system, pin.modelOS) ? "yes" : "no"]
  }

  static func canonical<T: Encodable>(_ value: T) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(value)
  }

  static func verified(_ bytes: Data, key: String, now: Int) throws -> Manifest {
    guard bytes.count <= 65536, let env = try? JSONDecoder().decode(Envelope.self, from: bytes),
          try canonical(env) == bytes, let payload = Data(base64Encoded: env.payload),
          let sig = Data(base64Encoded: env.signature), let publicKey = Data(base64Encoded: key),
          let authority = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey),
          authority.isValidSignature(sig, for: Data("orange.desktop.update.v1\0".utf8) + payload)
    else { throw Failure.signatureInvalid }
    guard let m = try? JSONDecoder().decode(Manifest.self, from: payload), try canonical(m) == payload,
          m.schema == 1, m.bundle == identifier, m.platform == "macos-arm64",
          matches(m.version, #"[0-9]{1,4}\.[0-9]{1,4}\.[0-9]{1,4}"#),
          matches(m.archive, "[0-9a-f]{64}"), matches(m.worker, "[0-9a-f]{64}"),
          matches(m.runtime, "[0-9a-f]{40}"), (1...limit).contains(m.size),
          m.minBuild > 0, m.build > 0, m.minProtocol > 0, m.minProtocol <= m.maxProtocol,
          m.revokedBuilds.allSatisfy({ $0 > 0 }), m.rollbackBuilds.allSatisfy({ $0 > 0 }),
          m.sequence > 0, m.issued >= 0, m.expires > m.issued, m.expires - m.issued <= 604800
    else { throw Failure.invalidManifest }
    guard m.issued <= now && m.expires > now else { throw Failure.expired }
    return m
  }
}

extension DesktopUpdate {
  // Each check must observe a recent signature. Persist only the highest
  // sequence, digest, minimum build and revocations. No URLs or payloads.
  private static let sequenceLock = NSLock()

  static func accept(_ m: Manifest, digest: String, running: Running, defaults: UserDefaults) throws -> Report {
    guard let feed = running.policy.feed, feed.valid else { throw Failure.unconfigured }
    guard running.signature.publisher else { throw Failure.identityInvalid }
    sequenceLock.lock()
    defer { sequenceLock.unlock() }
    let key = "orange.release.\(running.policy.platform).sequence"
    if let record = defaults.object(forKey: key) {
      guard let last = record as? [String: Any], let sequence = last["sequence"] as? Int,
            let prior = last["digest"] as? String,
            let floor = last["minimum"] as? Int, m.minBuild >= floor,
            let revoked = last["revoked"] as? [Int], Set(revoked).isSubset(of: Set(m.revokedBuilds)),
            m.sequence > sequence || (m.sequence == sequence && prior == digest) else { throw Failure.stale }
    }
    defaults.set(["sequence": m.sequence, "digest": digest, "minimum": m.minBuild, "revoked": m.revokedBuilds], forKey: key)

    let rollback = running.build >= m.minBuild && !m.revokedBuilds.contains(running.build)
      && m.rollbackBuilds.contains(running.build)
    var result: Report = [
      "state": "available", "manifest": digest, "version": m.version, "build": String(m.build), "archive": m.archive,
      "size": String(m.size), "rollback": rollback ? "allowed" : "denied",
      "minimumOS": m.minimumOS, "modelOS": m.modelOS, "expires": String(m.expires),
      "appCompatible": compatible(running.system, m.minimumOS) ? "yes" : "no",
      "modelCompatible": compatible(running.system, m.modelOS) ? "yes" : "no",
      "worker": m.worker, "runtime": m.runtime, "minProtocol": String(m.minProtocol),
      "maxProtocol": String(m.maxProtocol),
      "currentAllowed": running.build >= m.minBuild && !m.revokedBuilds.contains(running.build) ? "yes" : "no"
    ]
    if m.revokedBuilds.contains(m.build) || m.build < m.minBuild { result["state"] = "revoked" }
    else if m.build < running.build { result["state"] = "stale" }
    else if m.build == running.build { result["state"] = "upToDate" }
    else if result["appCompatible"] != "yes" || result["modelCompatible"] != "yes"
      || !(m.minProtocol...m.maxProtocol).contains(running.policy.protocol) { result["state"] = "incompatible" }
    return result
  }

  static func failure(_ error: Error) -> Report {
    ["state": (error as? Failure ?? .unavailable).rawValue]
  }

  // An explicit confirmation authorizes only the displayed digest. Recheck
  // the feed both before transfer and before exporting the downloaded bytes.
  private static func latest(_ running: Running, _ configuration: URLSessionConfiguration, _ defaults: UserDefaults, _ completion: @escaping (Result<(Manifest, Report), Error>) -> Void) {
    guard let feed = running.policy.feed, feed.valid else {
      completion(.failure(Failure.unconfigured)); return
    }
    guard running.signature.publisher,
          let url = URL(string: feed.origin + "/desktop/macos-arm64/manifest.json") else {
      completion(.failure(Failure.identityInvalid)); return
    }
    UpdateTransfer.fetch(url, maximum: 65536, configuration: configuration) { response in
      do {
        let temporary = try response.get()
        let raw = try Data(contentsOf: temporary)
        let manifest = try verified(raw, key: feed.publicKey, now: Int(Date().timeIntervalSince1970))
        let report = try accept(manifest, digest: hex(SHA256.hash(data: raw)), running: running, defaults: defaults)
        completion(.success((manifest, report)))
      } catch { completion(.failure(error)) }
    }
  }

  static func check(confirmed: String? = nil, destination: URL? = nil, completion: @escaping (Report) -> Void) {
    do {
      try perform(current: running(), confirmed: confirmed, destination: destination,
                  configuration: .ephemeral, defaults: .standard, completion: completion)
    } catch { completion(failure(error)) }
  }

  static func perform(current: Running, confirmed: String?, destination: URL?,
                      configuration: URLSessionConfiguration, defaults: UserDefaults,
                      completion: @escaping (Report) -> Void) {
    latest(current, configuration, defaults) { response in
      do {
        let (manifest, report) = try response.get()
        guard let confirmed, let destination else { completion(report); return }
        guard report["manifest"] == confirmed, report["state"] == "available",
              let origin = current.policy.feed?.origin,
              let url = URL(string: origin + "/desktop/macos-arm64/" + manifest.archive + ".tar.gz")
        else { throw Failure.changed }
        UpdateTransfer.fetch(url, maximum: manifest.size, configuration: configuration) { result in
          do {
            let temp = try result.get()
            let data = try Data(contentsOf: temp, options: .mappedIfSafe)
            guard data.count == manifest.size && hex(SHA256.hash(data: data)) == manifest.archive else { throw Failure.changed }
            latest(current, configuration, defaults) { updated in
              do {
                let (final, status) = try updated.get()
                guard status["state"] == "available", status["manifest"] == confirmed, final.archive == manifest.archive,
                      final.size == data.count, final.sequence == manifest.sequence,
                      final.expires > Int(Date().timeIntervalSince1970) else { throw Failure.changed }
                try export(data, digest: final.archive, to: destination)
                var success = status
                success["state"] = "downloaded"
                completion(success)
              } catch { completion(failure(error)) }
            }
          } catch { completion(failure(error)) }
        }
      } catch { completion(failure(error)) }
    }
  }

  static func export(_ data: Data, digest: String, to destination: URL) throws {
    guard destination.isFileURL, destination.lastPathComponent.hasSuffix(".tar.gz"),
          data.count <= limit, hex(SHA256.hash(data: data)) == digest else { throw Failure.changed }
    let scoped = destination.startAccessingSecurityScopedResource()
    defer { if scoped { destination.stopAccessingSecurityScopedResource() } }
    do { try data.write(to: destination, options: .withoutOverwriting) }
    catch { throw Failure.fileRefused }
  }
}

// One ephemeral connection per resource, bounded as bytes arrive. No ambient
// cookies, shared URL cache, credentials, redirects or user-controlled hosts.
final class UpdateTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
  let url: URL
  let maximum: Int
  let file: URL
  let output: FileHandle
  var received = 0
  var accepted = false
  let completion: (Result<URL, Error>) -> Void

  init(_ url: URL, maximum: Int, completion: @escaping (Result<URL, Error>) -> Void) throws {
    self.url = url
    self.maximum = maximum
    self.completion = completion
    file = FileManager.default.temporaryDirectory.appendingPathComponent("oa-update-" + UUID().uuidString)
    let fd = Darwin.open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw DesktopUpdate.Failure.fileRefused }
    output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    super.init()
  }

  static func fetch(_ url: URL, maximum: Int, configuration: URLSessionConfiguration = .ephemeral, completion: @escaping (Result<URL, Error>) -> Void) {
    do {
      guard url.scheme == "https", url.host != nil, url.user == nil, url.password == nil, url.port == nil,
            url.fragment == nil, url.query == nil, maximum > 0, maximum <= DesktopUpdate.limit else {
        throw DesktopUpdate.Failure.invalidManifest
      }
      let delegate = try UpdateTransfer(url, maximum: maximum, completion: completion)
      let config = configuration
      config.httpCookieStorage = nil
      config.urlCredentialStorage = nil
      config.urlCache = nil
      config.timeoutIntervalForRequest = 15
      config.timeoutIntervalForResource = 120
      let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
      session.dataTask(with: url).resume()
      session.finishTasksAndInvalidate()
    } catch { completion(.failure(error)) }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                  newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
    completionHandler(nil)
  }
  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                  completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
    accepted = response.url == url && (response as? HTTPURLResponse)?.statusCode == 200
      && response.expectedContentLength <= maximum
    completionHandler(accepted ? .allow : .cancel)
  }
  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    guard accepted && data.count <= maximum - received else {
      accepted = false
      dataTask.cancel()
      return
    }
    do { try output.write(contentsOf: data); received += data.count }
    catch { accepted = false; dataTask.cancel() }
  }
  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    defer { try? FileManager.default.removeItem(at: file) }
    do {
      try output.close()
      guard accepted, error == nil, received > 0 else { throw DesktopUpdate.Failure.downloadFailed }
      completion(.success(file))
    } catch { completion(.failure(DesktopUpdate.Failure.downloadFailed)) }
  }
}
