import Foundation
import Security
import FlutterMacOS

/// One local Keychain item per personal profile. An edit commits credentials
/// and public metadata together. Listing the catalog never returns secrets.
enum ExternalProviders {
  private struct Provider: Codable {
    var id, name, origin, protocolName, token: String
    var models: [String: String]
    var limit: Int
    var outputCaps: [String:Int]?
    var publicFields: [String: Any] {
      ["id": id, "name": name, "origin": origin, "protocol": protocolName,
       "models": models, "limit": limit, "outputCaps": outputCaps ?? [:], "protected": !token.isEmpty]
    }
  }
  private struct Book: Codable {
    var revision = ""
    var preferred = ""
    var providers: [Provider] = []
  }
  private enum Problem: Error { case invalid, changed, unavailable }
  private static let queue = DispatchQueue(label: "orange.personal.providers")
  static func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    guard let args = call.arguments as? [String: Any] else {
      result(FlutterError(code: "PROVIDER_INVALID", message: nil, details: nil))
      return
    }
    queue.async {
      let reply: Any
      do { reply = try perform(args) }
      catch Problem.changed { reply = FlutterError(code: "PROVIDER_CHANGED", message: nil, details: nil) }
      catch { reply = FlutterError(code: "PROVIDER_STORAGE", message: nil, details: nil) }
      DispatchQueue.main.async { result(reply) }
    }
  }
  private static func perform(_ args: [String: Any]) throws -> Any {
    func text(_ name: String) -> String { args[name] as? String ?? "" }
    guard let scope = UUID(uuidString: text("scope")) else { throw Problem.invalid }
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: "dev.orangeagent.personal.https.v1",
      kSecAttrAccount as String: scope.uuidString,
      kSecAttrSynchronizable as String: false
    ]
    var search = query
    search[kSecReturnData as String] = true
    var raw: CFTypeRef?
    let status = SecItemCopyMatching(search as CFDictionary, &raw)
    var book: Book
    if status == errSecItemNotFound { book = Book() }
    else if status == errSecSuccess, let bytes = raw as? Data {
      book = try JSONDecoder().decode(Book.self, from: bytes)
    } else { throw Problem.unavailable }
    let op = text("op")
    if op != "list" {
      guard text("revision") == book.revision else { throw Problem.changed }
      let id = text("id")
      let index = book.providers.firstIndex { $0.id == id }
      if !id.isEmpty && index == nil { throw Problem.changed }
      switch op {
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
        var token = text("token")
        if args["reuse"] as? Bool == true {
          guard let i = index, book.providers[i].origin == origin,
                book.providers[i].protocolName == kind else { throw Problem.changed }
          token = book.providers[i].token
        }
        let same = index.map { book.providers[$0].origin == origin &&
          book.providers[$0].protocolName == kind && book.providers[$0].token == token } ?? false
        let entry = Provider(id: same ? id : UUID().uuidString.lowercased(), name: text("name"),
          origin: origin, protocolName: kind, token: token, models: models, limit: limit, outputCaps: caps)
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
      let bytes = try JSONEncoder().encode(book)
      let written: OSStatus
      if book.providers.isEmpty {
        written = SecItemDelete(query as CFDictionary)
        book = Book()
      } else if status == errSecItemNotFound {
        var item = query
        item[kSecValueData as String] = bytes
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        written = SecItemAdd(item as CFDictionary, nil)
      } else {
        written = SecItemUpdate(query as CFDictionary, [kSecValueData as String:bytes] as CFDictionary)
      }
      guard written == errSecSuccess else { throw Problem.unavailable }
    }
    return ["revision":book.revision, "preferred":book.preferred,
            "providers": book.providers.map { $0.publicFields }] as [String:Any]
  }
}
