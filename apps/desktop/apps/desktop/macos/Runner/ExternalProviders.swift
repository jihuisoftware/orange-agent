import Foundation
import FlutterMacOS

/// One encrypted SQLite record per personal profile. An edit commits credentials
/// and public metadata together. Listing the catalog never returns secrets.
enum ExternalProviders {
  private struct Snapshot: Codable {
    let identity: String
    let context: Int?
    let maxOutput: Int
    init(_ fields: [String:Any]) throws {
      guard let pin = fields["identity"] as? String, pin.count == 64, pin.allSatisfy({ $0.isHexDigit }),
            let cap = fields["maxOutput"] as? Int, (64...393216).contains(cap)
      else { throw Problem.invalid }
      identity = pin
      maxOutput = cap
      context = fields["context"] as? Int
      if let n = context, !(128...16777216).contains(n) || n <= cap { throw Problem.invalid }
    }
    var fields: [String:Any] {
      var row: [String:Any] = ["identity":identity,"maxOutput":maxOutput]
      if let n = context { row["context"] = n }
      return row
    }
  }
  private struct Provider: Codable {
    var id, name, origin, protocolName, token: String
    var models: [String: String]
    var limit: Int
    var outputCaps: [String:Int]?
    var snapshots: [String:Snapshot]?
    var publicFields: [String: Any] {
      ["id": id, "name": name, "origin": origin, "protocol": protocolName,
       "models": models, "limit": limit, "outputCaps": outputCaps ?? [:],
       "contexts": snapshots?.compactMapValues { $0.context } ?? [:], "protected": !token.isEmpty]
    }
  }
  private struct Book: Codable {
    var revision = ""
    var preferred = ""
    var providers: [Provider] = []
  }
  private enum Problem: Error { case invalid, changed }
  // Access only on queue. Never keep multiple personal profiles unlocked.
  private struct Session {
    let scope: UUID
    let book: Book
    let committed: Data?
  }
  private static var session: Session?
  private static let queue = DispatchQueue(label: "orange.personal.providers")
  static func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    guard let args = call.arguments as? [String: Any] else {
      result(FlutterError(code: "PROVIDER_INVALID", message: nil, details: nil))
      return
    }
    queue.async {
      let reply: Any
      do { reply = try perform(args) }
      catch ExternalProviderStore.Failure.keychain { reply = FlutterError(code: "PROVIDER_UNLOCK", message:nil, details:nil) }
      catch ExternalProviderStore.Failure.localKey { reply = FlutterError(code: "PROVIDER_LOCAL_KEY", message:nil, details:nil) }
      catch ExternalProviderStore.Failure.changed { reply = FlutterError(code: "PROVIDER_CHANGED", message:nil, details:nil) }
      catch Problem.changed { reply = FlutterError(code: "PROVIDER_CHANGED", message: nil, details: nil) }
      catch { reply = FlutterError(code: "PROVIDER_STORAGE", message: nil, details: nil) }
      DispatchQueue.main.async { result(reply) }
    }
  }
  private static func perform(_ args: [String: Any], directory: URL? = nil) throws -> Any {
    func text(_ name: String) -> String { args[name] as? String ?? "" }
    guard let scope = UUID(uuidString: text("scope")) else { throw Problem.invalid }
    let op = text("op")
    let retry = op == "migrate"
    if session?.scope != scope || (retry && session?.committed == nil) {
      session = nil
      let store = try ExternalProviderStore(scope, directory:directory)
      let bytes = try store.load(retryMigration:retry) { _ = try JSONDecoder().decode(Book.self, from:$0) }
      let decoded = try bytes.map { try JSONDecoder().decode(Book.self, from:$0) } ?? Book()
      session = Session(scope:scope, book:decoded, committed:bytes)
    }
    guard let current = session else { throw Problem.changed }
    var book = current.book
    func commit() throws {
      let data = try JSONEncoder().encode(book)
      let store = try ExternalProviderStore(scope, directory:directory)
      do { try store.save(data, replacing:current.committed) }
      catch ExternalProviderStore.Failure.changed {
        session = nil
        throw Problem.changed
      }
      session = Session(scope:scope, book:book, committed:data)
    }
    if op != "list" && !retry {
      guard text("revision") == book.revision else { throw Problem.changed }
      let id = text("id")
      let index = book.providers.firstIndex { $0.id == id }
      if !id.isEmpty && index == nil { throw Problem.changed }
      switch op {
      case "resolve", "cache":
        let route = text("route")
        guard let i = index, book.providers[i].origin == text("origin"),
              book.providers[i].protocolName == text("protocol"),
              book.providers[i].models[route] == text("model") else { throw Problem.changed }
        let p = book.providers[i]
        if op == "cache" {
          guard let fields = args["snapshot"] as? [String:Any] else { throw Problem.invalid }
          let snapshot = try Snapshot(fields)
          // Hydrating an old entry only fills in its missing receipt. All
          // user edits still invalidate the revision, even for the same URL.
          guard p.snapshots?[route] == nil else { throw Problem.changed }
          var entries = p.snapshots ?? [:]
          entries[route] = snapshot
          book.providers[i].snapshots = entries
          try commit()
          return true
        }
        var result: [String:Any] = ["origin":p.origin,"protocol":p.protocolName,
          "token":p.token,"model":text("model"),"route":route]
        if let info = p.snapshots?[route] { result["snapshot"] = info.fields }
        return result
      case "key":
        guard let i = index, book.providers[i].origin == text("origin"),
              book.providers[i].protocolName == text("protocol") else { throw Problem.changed }
        return book.providers[i].token
      case "delete":
        guard let i = index else { throw Problem.invalid }
        book.providers.remove(at: i)
      case "default":
        book.preferred = text("model")
      case "save":
        let origin = text("origin"), kind = text("protocol")
        guard let models = args["models"] as? [String:String], (1...32).contains(models.count),
              models.allSatisfy({ $0.key.count == 64 && (1...160).contains($0.value.utf8.count) }),
              let limit = args["limit"] as? Int, [0,64,128,256,512,1024,2048,4096,8192,16384,32768,65536,98304,131072,262144,393216].contains(limit),
              let caps = args["outputCaps"] as? [String:Int], Set(caps.keys) == Set(models.keys),
              caps.values.allSatisfy({ (64...393216).contains($0) }),
              (1...60).contains(text("name").count), origin.hasPrefix("https://"),
              origin.utf8.count <= 261, ["chat_completions","responses"].contains(kind),
              text("token").utf8.count <= 2048 else { throw Problem.invalid }
        guard let rows = args["snapshots"] as? [String:[String:Any]],
              Set(rows.keys) == Set(models.keys) else { throw Problem.invalid }
        let snapshots = try rows.mapValues { try Snapshot($0) }
        guard snapshots.allSatisfy({ caps[$0.key] == $0.value.maxOutput }) else { throw Problem.invalid }
        var token = text("token")
        if args["reuse"] as? Bool == true {
          guard let i = index, book.providers[i].origin == origin,
                book.providers[i].protocolName == kind else { throw Problem.changed }
          token = book.providers[i].token
        }
        let same = index.map { book.providers[$0].origin == origin &&
          book.providers[$0].protocolName == kind && book.providers[$0].token == token } ?? false
        let entry = Provider(id: same ? id : UUID().uuidString.lowercased(), name: text("name"),
          origin: origin, protocolName: kind, token: token, models: models, limit: limit, outputCaps: caps, snapshots:snapshots)
        if let i = index { book.providers[i] = entry }
        else if book.providers.count < 16 { book.providers.append(entry) }
        else { throw Problem.invalid }
      default: throw Problem.invalid
      }
      let preferred = book.preferred
      if !book.providers.contains(where: { p in
        p.models.keys.contains { preferred == "https:\(p.id):\($0)" }
      }) { book.preferred = "" }
      book.revision = UUID().uuidString
      try commit()
    }
    return ["revision":book.revision, "preferred":book.preferred,
            "providers": book.providers.map { $0.publicFields }] as [String:Any]
  }
}
