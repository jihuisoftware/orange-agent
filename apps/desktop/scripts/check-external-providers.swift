// Compile after appending this file to ExternalProviders.swift as main.swift,
// with ExternalProviderStore.swift and the FlutterMacOS framework.
// Uses only a disposable directory and randomly scoped synthetic test items.
import Security
import CryptoKit
import SQLite3
extension ExternalProviders {
  static func verifyStorage() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("oa-db-"+UUID().uuidString)
    try fm.createDirectory(at:dir,withIntermediateDirectories:false)
    defer { try? fm.removeItem(at:dir) }
    let scope = UUID().uuidString, id = UUID().uuidString.lowercased()
    let route = String(repeating:"a",count:64)
    let model = "test-chat", secret = "synthetic-" + UUID().uuidString
    let origin = "https://api.example.org", protocolName = "chat_completions"
    let old = "dev.orangeagent.personal.https.v1"
    let key = "dev.orangeagent.personal.https.db-key.v1"
    func query(_ service:String)->[String:Any] {
      [kSecClass as String:kSecClassGenericPassword,kSecAttrService as String:service,
       kSecAttrAccount as String:scope,kSecAttrSynchronizable as String:false]
    }
    defer {
      for service in [old,key] { SecItemDelete(query(service) as CFDictionary) }
    }
    let legacy = Book(revision:"first", preferred:"https:\(id):\(route)", providers:[
      Provider(id:id,name:"Example",origin:origin,protocolName:protocolName,token:secret,
               models:[route:model],limit:512)
    ])
    var item = query(old)
    item[kSecValueData as String] = try JSONEncoder().encode(legacy)
    precondition(SecItemAdd(item as CFDictionary,nil)==errSecSuccess)
    var args:[String:Any] = ["scope":scope,"id":id,"revision":"first",
        "model":model,"origin":origin,"route":route,"protocol":protocolName]
    func call(_ op:String) throws -> Any {
      args["op"] = op
      return try perform(args,directory:dir)
    }
    let empty = try call("list") as! [String:Any]
    precondition((empty["providers"] as! [Any]).isEmpty)
    let listing = try call("migrate") as! [String:Any]
    let providers = listing["providers"] as! [[String:Any]]
    precondition(providers[0]["token"] == nil && listing["preferred"] as? String == legacy.preferred)
    precondition(SecItemCopyMatching(query(old) as CFDictionary,nil)==errSecItemNotFound)
    let file = dir.appendingPathComponent("external-models.sqlite")
    func checkEncrypted() throws {
      let bytes = try Data(contentsOf:file)
      precondition(bytes.starts(with:Data("SQLite format".utf8)))
      for text in [secret,origin,model] { precondition(bytes.range(of:Data(text.utf8)) == nil) }
    }
    try checkEncrypted()
    let folder = dir.appendingPathComponent(".provider-keys")
    func localFile(_ id:String) -> URL { folder.appendingPathComponent(id+".key") }
    func permissions(_ path:URL) throws -> Int {
      try fm.attributesOfItem(atPath:path.path)[.posixPermissions] as! Int
    }
    let directoryMode = try permissions(folder)
    let fileMode = try permissions(localFile(scope))
    precondition(directoryMode == 0o700 && fileMode == 0o600)
    precondition(SecItemCopyMatching(query(key) as CFDictionary,nil)==errSecItemNotFound)

    // Seed the previous encrypted-SQLite format. All credentials are random
    // and all test rows use this throwaway directory.
    func migrateDatabase(cancel:Bool) throws {
      let profile = UUID()
      let legacyKey = SymmetricKey(size:.bits256)
      let clear = try JSONEncoder().encode(legacy)
      let oldBytes = try AES.GCM.seal(clear,using:legacyKey,
          authenticating:Data("orange.providers.v1/\(profile.uuidString)".utf8)).combined!
      let oldKey = legacyKey.withUnsafeBytes { Data($0) }
      var existing = query(key)
      existing[kSecAttrAccount as String] = profile.uuidString
      defer { SecItemDelete(existing as CFDictionary) }
      var db:OpaquePointer?
      precondition(sqlite3_open(file.path,&db)==SQLITE_OK)
      let hex = oldBytes.map { String(format:"%02x",$0) }.joined()
      let sql = "INSERT INTO external_providers_v1(scope,sealed_book) VALUES('\(profile.uuidString)',X'\(hex)')"
      precondition(sqlite3_exec(db,sql,nil,nil,nil)==SQLITE_OK)
      sqlite3_close(db)
      func load(_ retry:Bool = false) throws -> Data? {
        let store = try ExternalProviderStore(profile,directory:dir)
        return try store.load(retryMigration:retry) { _ = try JSONDecoder().decode(Book.self,from:$0) }
      }
      if cancel {
        do { _ = try load(); fatalError("missing old key") }
        catch ExternalProviderStore.Failure.keychain {}
        precondition(!fm.fileExists(atPath:localFile(profile.uuidString).path))
      }
      var entry=existing
      entry[kSecValueData as String]=oldKey
      precondition(SecItemAdd(entry as CFDictionary,nil)==errSecSuccess)
      if cancel {
        // Even though a credential now exists, a restart must not retry.
        do { _ = try load(); fatalError("automatic retry") }
        catch ExternalProviderStore.Failure.keychain {}
      }
      let migrated = try load(cancel)
      precondition(migrated == clear)
      let keyPath=localFile(profile.uuidString)
      let fresh=try Data(contentsOf:keyPath)
      precondition(fresh.count==32 && fresh != oldKey)
      precondition(SecItemDelete(existing as CFDictionary)==errSecSuccess)
      let restarted=try load()
      precondition(restarted==clear)
      let backup=keyPath.appendingPathExtension("old")
      try fm.moveItem(at:keyPath,to:backup)
      do { _ = try load(); fatalError("missing local key silently replaced") }
      catch ExternalProviderStore.Failure.localKey {}
      precondition(!fm.fileExists(atPath:keyPath.path))
      try fm.createSymbolicLink(at:keyPath,withDestinationURL:backup)
      do { _ = try load(); fatalError("symbolic key accepted") }
      catch ExternalProviderStore.Failure.localKey {}
      try fm.removeItem(at:keyPath)
      try fm.moveItem(at:backup,to:keyPath)
      try fm.setAttributes([.posixPermissions:0o644],ofItemAtPath:keyPath.path)
      do { _ = try load(); fatalError("unsafe permissions accepted") }
      catch ExternalProviderStore.Failure.localKey {}
      try fm.setAttributes([.posixPermissions:0o600],ofItemAtPath:keyPath.path)
      let recovered=try load()
      precondition(recovered==clear)
    }
    try migrateDatabase(cancel:false)
    try migrateDatabase(cancel:true)
    try checkEncrypted()
    print("PASS database rotation, pending retry, no Keychain on restart, local permissions and recovery")
    let snapshot:[String:Any] = ["maxOutput":8192,"identity":String(repeating:"b",count:64)]
    args["snapshot"]=snapshot
    _ = try call("cache")
    // A warm send must not recreate or open the database.
    let moved = dir.appendingPathComponent("offline")
    try fm.moveItem(at:file,to:moved)
    for _ in 0..<3 {
      let value = try call("resolve") as! [String:Any]
      precondition(value["token"] as? String == secret && value["snapshot"] != nil)
    }
    precondition(!fm.fileExists(atPath:file.path))
    try fm.moveItem(at:moved,to:file)
    session = nil
    let reloaded = try call("resolve") as! [String:Any]
    precondition(reloaded["token"] as? String == secret && reloaded["snapshot"] != nil)
    args["origin"]="https://other.example.org"
    do { _ = try call("resolve"); fatalError("changed origin") } catch Problem.changed {}
    args["origin"]=origin
    args["reuse"]=true
    args["models"]=[route:model]
    args["outputCaps"]=[route:8192]
    args["snapshots"]=[route:snapshot]
    args["limit"]=0
    args["name"]="Edited"
    let updated = try call("save") as! [String:Any]
    do { _ = try call("resolve"); fatalError("stale revision") } catch Problem.changed {}
    args["revision"] = updated["revision"]
    let edited = try call("resolve") as! [String:Any]
    precondition(edited["token"] as? String == secret)
    try checkEncrypted()
    _ = try call("delete")
    do { _ = try call("resolve"); fatalError("deleted") } catch Problem.changed {}
    session = nil
    let cleared = try call("list") as! [String:Any]
    precondition((cleared["providers"] as! [Any]).isEmpty)
    var db:OpaquePointer?
    precondition(sqlite3_open(file.path,&db)==SQLITE_OK)
    precondition(sqlite3_exec(db,"UPDATE external_providers_v1 SET sealed_book=randomblob(64)",nil,nil,nil)==SQLITE_OK)
    sqlite3_close(db)
    session = nil
    do { _ = try call("list"); fatalError("unauthenticated data") } catch {}
    print("PASS legacy migration, encrypted SQLite, warm offline reads, restart, stale edit, delete, corruption refused")
  }
}
try ExternalProviders.verifyStorage()
