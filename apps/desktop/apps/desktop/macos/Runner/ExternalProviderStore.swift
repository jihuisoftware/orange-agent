import CryptoKit
import Foundation
import Security
import SQLite3

/// Used only at profile load and on configuration changes. Each write
/// verifies the last committed record under a SQLite write lock.
final class ExternalProviderStore {
  enum Failure: Error { case database, keychain, changed, localKey }
  private let rootPath: String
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
    rootPath = String(cString:parent)
    let path = rootPath + "/external-models.sqlite"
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
      CREATE TABLE IF NOT EXISTS external_provider_storage_v2(
        scope TEXT PRIMARY KEY,
        mode TEXT NOT NULL CHECK(mode IN ('pending','local'))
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
  // The per-profile key never enters SQLite, Flutter, or the logs. Keep it
  // under a private app directory and reject links or permissive modes.
  private func localKey(create: Bool) throws -> SymmetricKey {
    let folder = rootPath + "/.provider-keys"
    if create && mkdir(folder, 0o700) != 0 && errno != EEXIST { throw Failure.localKey }
    let dir = open(folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard dir >= 0 else { throw Failure.localKey }
    defer { close(dir) }
    var info = stat()
    guard fstat(dir, &info) == 0, info.st_uid == geteuid(),
          (info.st_mode & 0o777) == 0o700 else { throw Failure.localKey }
    let name = scope.uuidString + ".key"
    let flags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK
    var fd = openat(dir, name, flags)
    if fd < 0 && create && errno == ENOENT {
      // Publish only a complete random key. A racing process cannot be
      // overwritten, and a failed migration can reuse its own complete file.
      let temp = UUID().uuidString + ".tmp"
      let out = openat(dir, temp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
      guard out >= 0 else { throw Failure.localKey }
      defer { close(out); unlinkat(dir, temp, 0) }
      let fresh = SymmetricKey(size: .bits256)
      let count = fresh.withUnsafeBytes { Darwin.write(out, $0.baseAddress, $0.count) }
      guard count == 32, fsync(out) == 0 else { throw Failure.localKey }
      if renameatx_np(dir, temp, dir, name, UInt32(RENAME_EXCL)) != 0 && errno != EEXIST {
        throw Failure.localKey
      }
      fd = openat(dir, name, flags)
    }
    guard fd >= 0 else { throw Failure.localKey }
    defer { close(fd) }
    guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
          info.st_nlink == 1, info.st_uid == geteuid(),
          (info.st_mode & 0o777) == 0o600, info.st_size == 32 else { throw Failure.localKey }
    var bytes = Data(count: 32)
    let count = bytes.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
    guard count == 32 else { throw Failure.localKey }
    return SymmetricKey(data:bytes)
  }

  private var legacyAAD: Data { Data("orange.providers.v1/\(scope.uuidString)".utf8) }
  private var aad: Data { Data("orange.providers.local.v2/\(scope.uuidString)".utf8) }

  private func storageMode() throws -> String? {
    let q = try statement("SELECT mode FROM external_provider_storage_v2 WHERE scope=?1")
    defer { sqlite3_finalize(q) }
    let rc = sqlite3_step(q)
    if rc == SQLITE_DONE { return nil }
    guard rc == SQLITE_ROW, let value = sqlite3_column_text(q,0) else { throw Failure.database }
    return String(cString:value)
  }

  private func ciphertext() throws -> Data? {
    let q = try statement("SELECT sealed_book FROM external_providers_v1 WHERE scope=?1")
    defer { sqlite3_finalize(q) }
    let rc = sqlite3_step(q)
    if rc == SQLITE_DONE { return nil }
    guard rc == SQLITE_ROW, let bytes = sqlite3_column_blob(q,0),
          (28...1048576).contains(sqlite3_column_bytes(q,0)) else { throw Failure.database }
    return Data(bytes:bytes, count:Int(sqlite3_column_bytes(q,0)))
  }

  private func decrypt(_ data:Data, key:SymmetricKey, associated:Data) throws -> Data {
    try AES.GCM.open(AES.GCM.SealedBox(combined:data), using:key, authenticating:associated)
  }

  private func commit(_ data:Data, replacing original:Data?, mode:String?) throws {
    let key = try localKey(create:mode != "local")
    guard let bytes = try AES.GCM.seal(data,using:key,authenticating:aad).combined else {
      throw Failure.database
    }
    try exec("BEGIN IMMEDIATE")
    do {
      guard try storageMode() == mode, try ciphertext() == original else { throw Failure.changed }
      let q = try statement("""
        INSERT INTO external_providers_v1(scope,sealed_book) VALUES(?1,?2)
        ON CONFLICT(scope) DO UPDATE SET sealed_book=excluded.sealed_book, legacy_digest=NULL
        """)
      defer { sqlite3_finalize(q) }
      try bind(q,2,bytes)
      guard sqlite3_step(q) == SQLITE_DONE else { throw Failure.database }
      let marker = try statement("INSERT OR REPLACE INTO external_provider_storage_v2 VALUES(?1,'local')")
      defer { sqlite3_finalize(marker) }
      guard sqlite3_step(marker) == SQLITE_DONE, let stored = try ciphertext(),
            try decrypt(stored,key:localKey(create:false),associated:aad) == data else {
        throw Failure.database
      }
      try exec("COMMIT")
    } catch {
      try? exec("ROLLBACK")
      throw error
    }
  }

  func save(_ data:Data, replacing old:Data?) throws {
    let mode = try storageMode()
    let original = try ciphertext()
    if let old {
      guard mode == "local", let original,
            try decrypt(original,key:localKey(create:false),associated:aad) == old else {
        throw Failure.changed
      }
    } else if mode != nil || original != nil { throw Failure.changed }
    try commit(data,replacing:original,mode:mode)
  }

  func load(retryMigration:Bool = false, validate:(Data) throws -> Void) throws -> Data? {
    let mode = try storageMode()
    let original = try ciphertext()
    if mode == "local" {
      guard let original else { throw Failure.database }
      return try decrypt(original,key:localKey(create:false),associated:aad)
    }

    // Never ask for access on a fresh install. A pre-SQLite profile can be
    // imported on an explicit visit to the legacy import action.
    if original == nil && mode == nil && !retryMigration { return nil }
    if mode == "pending" && !retryMigration { throw Failure.keychain }
    if let original {
      // Record the attempt BEFORE asking macOS. Refusal, cancellation and
      // interruption must not keep triggering a password panel on startup.
      if mode == nil {
        let q = try statement("INSERT OR IGNORE INTO external_provider_storage_v2 VALUES(?1,'pending')")
        defer { sqlite3_finalize(q) }
        guard sqlite3_step(q) == SQLITE_DONE, sqlite3_changes(db) == 1 else { throw Failure.changed }
      }
      guard let bytes = try keychainData(legacy:false), bytes.count == 32 else { throw Failure.keychain }
      let plain = try decrypt(original,key:SymmetricKey(data:bytes),associated:legacyAAD)
      try validate(plain)
      try commit(plain,replacing:original,mode:"pending")
      // Leave the old wrapping key untouched for pre-migration backups.
      return plain
    }
    guard retryMigration, mode == nil else { throw Failure.changed }
    guard let legacy = try keychainData(legacy:true) else { return nil }
    try validate(legacy)
    try commit(legacy,replacing:nil,mode:nil)
    // Only clear a direct legacy credential after the durable verified copy.
    if try keychainData(legacy:true) == legacy {
      let rc = SecItemDelete(query(legacy:true) as CFDictionary)
      guard rc == errSecSuccess || rc == errSecItemNotFound else { throw Failure.keychain }
    }
    return legacy
  }
}
