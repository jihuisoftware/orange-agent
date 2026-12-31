import CryptoKit
import Foundation
import Security
import SQLite3

/// Used only at profile load and on configuration changes. Each write
/// verifies the last committed record under a SQLite write lock.
final class ExternalProviderStore {
  enum Failure: Error { case database, keychain, changed }
  private static var unlocked: (UUID, SymmetricKey)?
  private let scope: UUID
  private let db: OpaquePointer
  private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

  init(_ scope: UUID, directory: URL? = nil) throws {
    self.scope = scope
    let root = try directory ?? FileManager.default.url(
      for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
    ).appendingPathComponent("OrangeAgent", isDirectory: true)
    // macOS can spell the application or temporary directory through a
    // system alias (/var -> /private/var). Resolve only the trusted parent.
    guard let parent = realpath(root.path, nil) else { throw Failure.database }
    defer { free(parent) }
    let path = String(cString:parent) + "/external-models.sqlite"
    let fd = open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw Failure.database }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
          info.st_uid == geteuid(), info.st_nlink == 1, info.st_mode & 0o077 == 0
    else { throw Failure.database }
    var handle: OpaquePointer?
    guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK,
          let opened = handle else {
      sqlite3_close(handle)
      throw Failure.database
    }
    db = opened
    sqlite3_busy_timeout(db, 3000)
    try exec("""
      PRAGMA trusted_schema=OFF;
      PRAGMA secure_delete=ON;
      PRAGMA synchronous=FULL;
      CREATE TABLE IF NOT EXISTS external_providers_v1(
        scope TEXT PRIMARY KEY,
        sealed_book BLOB NOT NULL CHECK(length(sealed_book) BETWEEN 28 AND 1048576),
        legacy_digest BLOB
      );
      """)
  }
  deinit { sqlite3_close(db) }

  private func exec(_ sql: String) throws {
    guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw Failure.database }
  }
  private func statement(_ sql: String) throws -> OpaquePointer {
    var s: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &s, nil) == SQLITE_OK, let q = s else {
      throw Failure.database
    }
    guard sqlite3_bind_text(q, 1, scope.uuidString, -1, transient) == SQLITE_OK else {
      sqlite3_finalize(q)
      throw Failure.database
    }
    return q
  }
  private func bind(_ q: OpaquePointer, _ index: Int32, _ data: Data) throws {
    let rc = data.withUnsafeBytes {
      sqlite3_bind_blob(q, index, $0.baseAddress, Int32($0.count), transient)
    }
    guard rc == SQLITE_OK else { throw Failure.database }
  }
  private func query(legacy: Bool) -> [String:Any] {
    [kSecClass as String:kSecClassGenericPassword,
     kSecAttrService as String:legacy ? "dev.orangeagent.personal.https.v1" : "dev.orangeagent.personal.https.db-key.v1",
     kSecAttrAccount as String:scope.uuidString,
     kSecAttrSynchronizable as String:false]
  }
  private func keychainData(legacy: Bool) throws -> Data? {
    var search = query(legacy: legacy)
    search[kSecReturnData as String] = true
    var raw: CFTypeRef?
    let status = SecItemCopyMatching(search as CFDictionary, &raw)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let data = raw as? Data else { throw Failure.keychain }
    return data
  }
  private func key(create: Bool) throws -> SymmetricKey {
    if let (owner, key) = Self.unlocked, owner == scope { return key }
    let value: SymmetricKey
    if let bytes = try keychainData(legacy: false) {
      guard bytes.count == 32 else { throw Failure.keychain }
      value = SymmetricKey(data: bytes)
    } else {
      guard create else { throw Failure.keychain }
      value = SymmetricKey(size: .bits256)
      var item = query(legacy: false)
      item[kSecValueData as String] = value.withUnsafeBytes { Data($0) }
      item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
      guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw Failure.keychain }
    }
    Self.unlocked = (scope, value)
    return value
  }
  private var aad: Data { Data("orange.providers.v1/\(scope.uuidString)".utf8) }

  private func read() throws -> (data: Data, pending: Data?)? {
    let q = try statement("SELECT sealed_book,legacy_digest FROM external_providers_v1 WHERE scope=?1")
    defer { sqlite3_finalize(q) }
    let rc = sqlite3_step(q)
    if rc == SQLITE_DONE { return nil }
    guard rc == SQLITE_ROW, let bytes = sqlite3_column_blob(q, 0),
          (28...1048576).contains(sqlite3_column_bytes(q, 0)) else { throw Failure.database }
    let box = try AES.GCM.SealedBox(combined: Data(bytes:bytes, count:Int(sqlite3_column_bytes(q, 0))))
    let data = try AES.GCM.open(box, using: key(create: false), authenticating: aad)
    let pending = sqlite3_column_blob(q, 1).map { Data(bytes:$0, count:Int(sqlite3_column_bytes(q, 1))) }
    return (data,pending)
  }

  /// Compare the authenticated input inside the write transaction. Never
  /// hold the write lock during model discovery, chat or a Keychain prompt.
  func save(_ data: Data, replacing old: Data?, migration: Bool = false) throws {
    let box = try AES.GCM.seal(data, using:key(create:old == nil), authenticating:aad)
    guard let bytes = box.combined else { throw Failure.database }
    try exec("BEGIN IMMEDIATE")
    do {
      guard try read()?.data == old else { throw Failure.changed }
      let q = try statement("""
        INSERT INTO external_providers_v1(scope,sealed_book,legacy_digest) VALUES(?1,?2,?3)
        ON CONFLICT(scope) DO UPDATE SET sealed_book=excluded.sealed_book
        """)
      defer { sqlite3_finalize(q) }
      try bind(q, 2, bytes)
      if migration { try bind(q, 3, Data(SHA256.hash(data:data))) }
      guard sqlite3_step(q) == SQLITE_DONE, try read()?.data == data else { throw Failure.database }
      try exec("COMMIT")
    } catch {
      try? exec("ROLLBACK")
      throw error
    }
  }

  func load(validate: (Data) throws -> Void) throws -> Data? {
    var row = try read()
    if row == nil {
      guard let legacy = try keychainData(legacy:true) else { return nil }
      try validate(legacy)
      try save(legacy, replacing:nil, migration:true)
      row = try read()
      guard row?.data == legacy else { throw Failure.database }
    }
    guard let row else { throw Failure.database }
    if let expected = row.pending {
      // A crash between commit and cleanup must not re-import an old key.
      // Never remove a legacy entry edited independently in the meantime.
      if let legacy = try keychainData(legacy:true), Data(SHA256.hash(data:legacy)) == expected {
        let status = SecItemDelete(query(legacy:true) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure.keychain }
      }
      let q = try statement("UPDATE external_providers_v1 SET legacy_digest=NULL WHERE scope=?1 AND legacy_digest=?2")
      defer { sqlite3_finalize(q) }
      try bind(q,2,expected)
      guard sqlite3_step(q) == SQLITE_DONE else { throw Failure.database }
    }
    return row.data
  }
}
