import Darwin
import Foundation

/// One read-only selection. Only content digests and scoped URLs are retained
/// natively, and no path can be supplied by the tool or the model.
final class SalesSelection {
  typealias Failure = PersonalAttachment.Failure
  private let files: [(URL, String)]
  private let allowed: Set<String>
  private let access: [URL]
  private let directory: URL?
  private let directoryID: stat?
  private let expires = ProcessInfo.processInfo.systemUptime + 900
  private let lock = NSLock()
  private var revoked = false
  let token = UUID().uuidString
  var active: Bool {
    lock.lock()
    defer { lock.unlock() }
    return !revoked && expires > ProcessInfo.processInfo.systemUptime
  }
  func invalidate() {
    lock.lock()
    revoked = true
    lock.unlock()
  }
  func publish(_ action: () throws -> Void) throws {
    lock.lock()
    defer { lock.unlock() }
    guard !revoked && expires > ProcessInfo.processInfo.systemUptime else {
      throw Failure.unavailable
    }
    try action()
  }
  private init(
    _ files: [(URL, String)], _ allowed: Set<String>, _ access: [URL], _ directory: URL?,
    _ identity: stat?
  ) {
    self.files = files
    self.allowed = allowed
    self.access = access
    self.directory = directory
    self.directoryID = identity
  }
  deinit { for url in access { url.stopAccessingSecurityScopedResource() } }

  private static func members(_ directory: URL, _ expected: stat) throws -> [URL] {
    var root = stat()
    guard lstat(directory.path, &root) == 0, root.st_mode & S_IFMT == S_IFDIR,
      root.st_dev == expected.st_dev, root.st_ino == expected.st_ino
    else { throw Failure.unavailable }
    let listed = try FileManager.default.contentsOfDirectory(
      at: directory, includingPropertiesForKeys: nil,
      options: [.skipsHiddenFiles])
    let matches = listed.filter {
      ["csv", "xlsx"].contains($0.pathExtension.lowercased())
        && !$0.lastPathComponent.hasPrefix("~$")
    }
    guard (1...8).contains(matches.count) else {
      throw matches.isEmpty ? Failure.invalid : Failure.oversize
    }
    for url in matches {
      var entry = stat()
      guard lstat(url.path, &entry) == 0, entry.st_mode & S_IFMT == S_IFREG, entry.st_nlink == 1
      else { throw Failure.unavailable }
    }
    return matches.sorted {
      $0.lastPathComponent.utf8.lexicographicallyPrecedes($1.lastPathComponent.utf8)
    }
  }

  static func read(_ urls: [URL]) throws -> (SalesSelection, Data) {
    guard (1...8).contains(urls.count) else { throw Failure.oversize }
    var files = [(URL, String)]()
    var tables = [[String: Any]]()
    var granted = [URL]()
    var allowed = Set<String>()
    var count = 0
    do {
      var list = urls
      var directory: URL?
      var identity: stat?
      for url in urls {
        guard url.isFileURL else { throw Failure.invalid }
        if url.startAccessingSecurityScopedResource() { granted.append(url) }
        var entry = stat()
        guard lstat(url.path, &entry) == 0 else { throw Failure.unavailable }
        if entry.st_mode & S_IFMT == S_IFDIR {
          guard urls.count == 1 else { throw Failure.invalid }
          directory = url
          identity = entry
          list = try members(url, entry)
        }
      }
      for url in list {
        let name = url.lastPathComponent
        let ext = url.pathExtension.lowercased()
        guard ["csv", "xlsx"].contains(ext), SalesOffice.safe(name, 512) else {
          throw Failure.invalid
        }
        let data = try PersonalAttachment.read(url, document: true)
        let digest = SalesOffice.hash(data)
        files.append((url, digest))
        let rows: [[String: Any]]
        if ext == "csv" {
          guard let text = String(data: data, encoding: .utf8), !text.contains("\0") else {
            throw Failure.invalid
          }
          rows = [
            ["sheet": "CSV", "calendar": "csv", "csv": text, "hidden_rows": 0, "hidden_columns": 0]
          ]
        } else {
          rows = try OfficeReader.tables(data)
        }
        for var row in rows {
          guard let sheet = row["sheet"] as? String, SalesOffice.safe(sheet, 128),
            allowed.insert(digest + sheet).inserted
          else { throw Failure.invalid }
          row["name"] = name
          row["digest"] = digest
          count += try JSONSerialization.data(withJSONObject: row).count
          guard tables.count < 8, count <= 8 * 1024 * 1024 else { throw Failure.oversize }
          tables.append(row)
        }
      }
      let data = try JSONSerialization.data(withJSONObject: tables)
      let selection = SalesSelection(files, allowed, granted, directory, identity)
      granted = []
      try selection.verifyList()
      return (selection, data)
    } catch {
      for url in granted { url.stopAccessingSecurityScopedResource() }
      throw error
    }
  }

  private func verifyList() throws {
    guard let directory = directory, let identity = directoryID else { return }
    let actual = try Self.members(directory, identity)
    guard actual.map(\.path) == files.map({ $0.0.path }) else { throw Failure.unavailable }
  }

  // Match every selected source after the chooser closes. A file with the
  // same path, date or byte count is insufficient.
  func verify(_ bundle: SalesOffice) throws {
    guard active else { throw Failure.unavailable }
    try verifyList()
    for source in bundle.report.sources {
      guard allowed.contains(source.digest + source.sheet),
        files.contains(where: { $0.0.lastPathComponent == source.name && $0.1 == source.digest })
      else {
        throw Failure.invalid
      }
    }
    for (url, digest) in files {
      let bytes = try PersonalAttachment.read(url, document: true)
      guard SalesOffice.hash(bytes) == digest else { throw Failure.unavailable }
    }
    try verifyList()
    guard active else { throw Failure.unavailable }
  }
}

final class SalesFolder {
  typealias Failure = PersonalAttachment.Failure
  let token = UUID().uuidString
  private let url: URL, scoped: Bool, parent: Int32
  private let expires = ProcessInfo.processInfo.systemUptime + 120
  init(_ url: URL) throws {
    guard url.isFileURL else { throw Failure.invalid }
    let access = url.startAccessingSecurityScopedResource()
    let fd = Darwin.open(url.path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else {
      if access { url.stopAccessingSecurityScopedResource() }
      throw Failure.unavailable
    }
    parent = fd
    self.url = url
    scoped = access
  }
  deinit {
    Darwin.close(parent)
    if scoped { url.stopAccessingSecurityScopedResource() }
  }
  private func same(_ info: stat, _ fd: Int32) -> Bool {
    var actual = stat()
    return fstat(fd, &actual) == 0 && actual.st_dev == info.st_dev && actual.st_ino == info.st_ino
  }
  private func current() -> Bool {
    var info = stat()
    return expires > ProcessInfo.processInfo.systemUptime && lstat(url.path, &info) == 0
      && info.st_mode & S_IFMT == S_IFDIR && same(info, parent)
  }
  func canPublish(_ bundle: SalesOffice) -> Bool {
    var info = stat()
    return current() && fstatat(parent, bundle.directory, &info, AT_SYMLINK_NOFOLLOW) != 0
      && errno == ENOENT
  }
  /// This code path never creates or rewrites either file. Read only the
  /// two fixed names, relative to the descriptor selected for this check.
  func readProof(_ report: String, matching expected: [String: String]? = nil) throws -> [String: String] {
    guard current(), report.count == 64, report.allSatisfy(\.isHexDigit),
      url.lastPathComponent == "Orange-Sales-" + report.prefix(12)
    else { throw Failure.invalid }
    func readFile(_ file: String) throws -> Data {
      let fd = openat(parent, file, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
      guard fd >= 0 else { throw Failure.unavailable }
      defer { Darwin.close(fd) }
      var initial = stat()
      var final = stat()
      guard fstat(fd, &initial) == 0, initial.st_mode & S_IFMT == S_IFREG, initial.st_nlink == 1,
        (1...8 * 1024 * 1024).contains(Int(initial.st_size))
      else { throw Failure.unavailable }
      var data = Data(count: Int(initial.st_size))
      try data.withUnsafeMutableBytes { raw in
        guard let base = raw.baseAddress else { throw Failure.invalid }
        var pos = 0
        while pos < raw.count {
          let n = Darwin.read(fd, base.advanced(by: pos), raw.count - pos)
          if n < 0 && errno == EINTR { continue }
          guard n > 0 else { throw Failure.unavailable }
          pos += n
        }
      }
      guard fstatat(parent, file, &final, AT_SYMLINK_NOFOLLOW) == 0, same(final, fd),
        final.st_nlink == 1,
        initial.st_size == final.st_size, initial.st_mtimespec.tv_sec == final.st_mtimespec.tv_sec,
        initial.st_mtimespec.tv_nsec == final.st_mtimespec.tv_nsec
      else { throw Failure.unavailable }
      return data
    }
    let document = try readFile(SalesOffice.wordName)
    let word = SalesOffice.hash(document)
    if let expected, expected["docx"] != word { throw Failure.invalid }
    let embedded = try OfficeReader.embeddedSales(document)
    let workbook = try embedded ?? readFile(SalesOffice.excelName)
    let excel = SalesOffice.hash(workbook)
    var proof = ["report": report, "directory": url.lastPathComponent, "xlsx": excel, "docx": word]
    if embedded != nil { proof["format"] = "word" }
    if let expected {
      guard expected["xlsx"] == excel, expected["docx"] == word else { throw Failure.invalid }
      // Parse only the same in-memory bytes that matched this session's receipt.
      proof["summary"] = try SalesOffice.readSummary(workbook, report: report)
    }
    guard current() else { throw Failure.unavailable }
    return proof
  }
  private func write(_ bytes: Data, to name: String, in folder: Int32) throws {
    let fd = openat(folder, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw Failure.unavailable }
    defer { Darwin.close(fd) }
    try bytes.withUnsafeBytes { raw in
      guard let start = raw.baseAddress else { throw Failure.invalid }
      var offset = 0
      while offset < raw.count {
        let n = Darwin.write(fd, start.advanced(by: offset), raw.count - offset)
        if n < 0 && errno == EINTR { continue }
        guard n > 0 else { throw Failure.unavailable }
        offset += n
      }
    }
    var info = stat()
    guard fsync(fd) == 0, fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
      info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, same(info, fd),
      info.st_size == bytes.count, lseek(fd, 0, SEEK_SET) == 0
    else { throw Failure.unavailable }
    var saved = Data(count: bytes.count)
    try saved.withUnsafeMutableBytes { buffer in
      guard let base = buffer.baseAddress else { throw Failure.invalid }
      var offset = 0
      while offset < buffer.count {
        let n = Darwin.read(fd, base.advanced(by: offset), buffer.count - offset)
        if n < 0 && errno == EINTR { continue }
        guard n > 0 else { throw Failure.unavailable }
        offset += n
      }
    }
    guard saved == bytes else { throw Failure.unavailable }
  }

  /// Publish the pair in a single exclusive rename on the selected filesystem.
  /// A failure can remove only the two entries inside our own staging directory.
  func commit(_ bundle: SalesOffice, sources: SalesSelection) throws -> [String: String] {
    try sources.verify(bundle)
    let stage = ".orange-report-" + UUID().uuidString
    guard current(), mkdirat(parent, stage, 0o700) == 0 else { throw Failure.unavailable }
    let dir = openat(parent, stage, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard dir >= 0 else { throw Failure.unavailable }
    var done = false
    var info = stat()
    defer {
      if !done && fstatat(parent, stage, &info, AT_SYMLINK_NOFOLLOW) == 0 && same(info, dir) {
        unlinkat(dir, SalesOffice.excelName, 0)
        unlinkat(dir, SalesOffice.wordName, 0)
        unlinkat(parent, stage, AT_REMOVEDIR)
      }
      Darwin.close(dir)
    }
    if bundle.report.word_only != true { try write(bundle.excel, to: SalesOffice.excelName, in: dir) }
    try write(bundle.word, to: SalesOffice.wordName, in: dir)
    try sources.verify(bundle)
    try sources.publish {
      guard current(), fstatat(parent, stage, &info, AT_SYMLINK_NOFOLLOW) == 0, same(info, dir),
        renameatx_np(parent, stage, parent, bundle.directory, UInt32(RENAME_EXCL)) == 0
      else { throw Failure.unavailable }
    }
    done = true
    guard fstatat(parent, bundle.directory, &info, AT_SYMLINK_NOFOLLOW) == 0, same(info, dir) else {
      throw Failure.unavailable
    }
    var proof = [
      "report": bundle.fingerprint, "directory": bundle.directory,
      "xlsx": SalesOffice.hash(bundle.excel), "docx": SalesOffice.hash(bundle.word),
    ]
    if bundle.report.word_only == true { proof["format"] = "word" }
    return proof
  }
}

/// A review contains only fixed, generated names. The renderer cannot
/// supply a source, path component, extension or any bytes to be written.
final class DocumentCopies {
  typealias Failure = PersonalAttachment.Failure
  private let urls: [URL]
  private let access: [URL]
  private let hashes: [String]
  private let expiry = ProcessInfo.processInfo.systemUptime + 600
  let token = UUID().uuidString
  let directory: String
  let names: [String]
  let primary: [Int]
  var valid: Bool { ProcessInfo.processInfo.systemUptime < expiry }

  init(_ files: [URL], _ rows: [[String:String]]) throws {
    guard files.count == rows.count, (1...8).contains(files.count) else { throw Failure.invalid }
    var targets = [String](), first = [Int](), digests = [String]()
    var groups = [String:Int]()
    let classes = ["pdf":"阅读","docx":"文稿","md":"文稿","txt":"文稿",
                   "csv":"表格","xlsx":"表格","pptx":"演示"]
    for (i, url) in files.enumerated() {
      let ext = url.pathExtension.lowercased()
      guard url.isFileURL, let category = classes[ext],
        let hash = rows[i]["sha256"], hash.utf8.count == 64, hash.allSatisfy(\.isHexDigit),
        rows[i]["name"] == url.lastPathComponent, rows[i]["extension"] == ext,
        !url.lastPathComponent.unicodeScalars.contains(where: {
          CharacterSet.controlCharacters.contains($0) || (0x202a...0x202e).contains($0.value)
            || (0x2066...0x2069).contains($0.value)
        })
      else { throw Failure.invalid }
      // Do not give the same bytes a different interpretation by changing
      // extensions. Collapse only identical files in the same format.
      let previous = first.indices.first { digests[$0] == hash && rows[$0]["extension"] == ext }
      if let previous {
        first.append(previous)
        targets.append(targets[previous])
      } else {
        groups[category,default:0] += 1
        first.append(i)
        targets.append("\(category)-0\(groups[category]!)-\(hash.prefix(8)).\(ext)")
      }
      digests.append(hash)
    }
    directory = "Orange-Files-" + SalesOffice.hash(Data(targets.joined(separator:"\n").utf8)).prefix(12)
    urls = files
    access = files.filter { $0.startAccessingSecurityScopedResource() }
    names = targets
    hashes = digests
    primary = first
  }
  deinit { for url in access { url.stopAccessingSecurityScopedResource() } }
  func preview(_ rows: [[String:String]]) -> [[String:String]] {
    rows.enumerated().map { i,row in
      var output = row
      output["copyToken"] = token
      output["directory"] = directory
      output["copyName"] = names[i]
      output["original"] = String(primary[i]+1)
      return output
    }
  }
  func read(_ i: Int) throws -> Data {
    guard valid, urls.indices.contains(i) else { throw Failure.invalid }
    let bytes = try PersonalAttachment.read(urls[i], document:true)
    guard SalesOffice.hash(bytes) == hashes[i] else { throw Failure.unavailable }
    return bytes
  }
}

extension SalesFolder {
  /// The user chooses the parent. Publish all verified copies together,
  /// never move originals and never replace a previous batch.
  func copyDocuments(_ plan: DocumentCopies) throws -> Int {
    let stage = ".orange-copies-" + UUID().uuidString
    guard current(), plan.valid, mkdirat(parent,stage,0o700) == 0 else { throw Failure.unavailable }
    let dir = openat(parent,stage,O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard dir >= 0 else { throw Failure.unavailable }
    var published = false, info = stat()
    defer {
      if !published && fstatat(parent,stage,&info,AT_SYMLINK_NOFOLLOW) == 0 && same(info,dir) {
        for name in Set(plan.names) { unlinkat(dir,name,0) }
        unlinkat(parent,stage,AT_REMOVEDIR)
      }
      Darwin.close(dir)
    }
    var count = 0
    for i in plan.names.indices where i == plan.primary[i] {
      try write(plan.read(i), to:plan.names[i], in:dir)
      count += 1
    }
    // Recheck even the omitted duplicates before publishing.
    for i in plan.names.indices { _ = try plan.read(i) }
    guard current(), plan.valid, fstatat(parent,stage,&info,AT_SYMLINK_NOFOLLOW) == 0, same(info,dir),
      renameatx_np(parent,stage,parent,plan.directory,UInt32(RENAME_EXCL)) == 0
    else { throw Failure.unavailable }
    published = true
    guard fstatat(parent,plan.directory,&info,AT_SYMLINK_NOFOLLOW) == 0, same(info,dir)
    else { throw Failure.unavailable }
    return count
  }
}

#if canImport(FlutterMacOS)
  import Cocoa
  import FlutterMacOS
  import UniformTypeIdentifiers

  final class SalesPicker {
    private var session: SalesSelection?
    private var pending: (SalesFolder, SalesOffice)?
    private var generation = 0
    private func reset() {
      generation += 1
      session?.invalidate()
      session = nil
      pending = nil
    }
    private func problem(_ error: Error) -> FlutterError {
      let code: String
      switch error as? PersonalAttachment.Failure {
      case .oversize: code = "SALES_LIMIT"
      case .unavailable: code = "SALES_UNAVAILABLE"
      default: code = "SALES_INVALID"
      }
      return FlutterError(code: code, message: nil, details: nil)
    }

    func perform(_ call: FlutterMethodCall, on window: NSWindow, result: @escaping FlutterResult) {
      let denied = FlutterError(code: "SALES_STALE", message: nil, details: nil)
      if call.method == "selectSalesFiles" {
        reset()
        let n = generation
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["csv", "xlsx"].compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.resolvesAliases = false
        panel.message = "选择 CSV、XLSX 文件或一个目录。仅读取当前层的可见表格，最多 8 张表。不运行公式或上传。"
        panel.beginSheetModal(for: window) { response in
          guard response == .OK else {
            result(nil)
            return
          }
          let urls = panel.urls
          DispatchQueue.global(qos: .userInitiated).async {
            do {
              let (selected, data) = try SalesSelection.read(urls)
              DispatchQueue.main.async {
                guard self.generation == n else {
                  result(denied)
                  return
                }
                self.session = selected
                DispatchQueue.main.asyncAfter(deadline: .now() + 900) { [weak owner = self] in
                  if owner?.generation == n { owner?.reset() }
                }
                result(["token": selected.token, "tables": FlutterStandardTypedData(bytes: data)])
              }
            } catch { DispatchQueue.main.async { result(self.problem(error)) } }
          }
        }
        return
      }
      if call.method == "verifySalesBundle" {
        guard let args = call.arguments as? [String: String], let hash = args["report"],
          args["xlsx"] != nil, args["docx"] != nil,
          hash.utf8.count == 64, hash.allSatisfy(\.isHexDigit)
        else {
          result(denied)
          return
        }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        panel.prompt = "核对文件"
        panel.message = "请选择 Orange-Sales-" + hash.prefix(12) + "，仅核对已保存的报告，不会重新生成。"
        panel.beginSheetModal(for: window) { response in
          guard response == .OK, let url = panel.url else {
            result(nil)
            return
          }
          DispatchQueue.global(qos: .userInitiated).async {
            do {
              let proof = try SalesFolder(url).readProof(hash, matching: args)
              DispatchQueue.main.async { result(proof) }
            } catch { DispatchQueue.main.async { result(self.problem(error)) } }
          }
        }
        return
      }
      guard let args = call.arguments as? [String: Any], let selected = session,
        let key = args["source"] as? String, key == selected.token
      else {
        result(denied)
        return
      }
      if call.method == "discardSalesFiles" {
        reset()
        result(nil)
        return
      }
      guard selected.active, let digest = args["report"] as? String else {
        result(denied)
        return
      }
      if call.method == "chooseSalesDestination" {
        guard let bytes = (args["content"] as? FlutterStandardTypedData)?.data else {
          result(denied)
          return
        }
        pending = nil
        DispatchQueue.global(qos: .userInitiated).async {
          do {
            let bundle = try SalesOffice(bytes, digest: digest)
            try selected.verify(bundle)
            DispatchQueue.main.async {
              guard selected.active, self.session === selected, NSApp.isActive else {
                result(denied)
                return
              }
              let panel = NSOpenPanel()
              panel.canChooseDirectories = true
              panel.canChooseFiles = false
              panel.canCreateDirectories = true
              panel.resolvesAliases = false
              panel.allowsMultipleSelection = false
              let single = bundle.report.word_only == true
              panel.prompt = single ? "保存 Word 报告" : "保存两份报告"
              panel.message = "将创建 " + bundle.directory + (single ? "，仅保存一份 Word，图表内含核算工作簿。" : "，内含 Excel 工作簿和 Word 报告。") + "不会覆盖同名目录。"
              panel.beginSheetModal(for: window) { response in
                guard response == .OK, let url = panel.url else {
                  result(nil)
                  return
                }
                guard selected.active, self.session === selected else {
                  result(denied)
                  return
                }
                do {
                  let folder = try SalesFolder(url)
                  guard folder.canPublish(bundle) else {
                    result(
                      FlutterError(code: "SALES_DESTINATION_EXISTS", message: nil, details: nil))
                    return
                  }
                  self.pending = (folder, bundle)
                  let token = folder.token
                  DispatchQueue.main.asyncAfter(deadline: .now() + 120) { [weak owner = self] in
                    if owner?.pending?.0.token == token { owner?.pending = nil }
                  }
                  result([
                    "token": token, "report": digest, "directory": bundle.directory,
                    "xlsx": SalesOffice.hash(bundle.excel), "docx": SalesOffice.hash(bundle.word),
                  ])
                } catch { result(self.problem(error)) }
              }
            }
          } catch { DispatchQueue.main.async { result(self.problem(error)) } }
        }
        return
      }
      guard let (folder, bundle) = pending, let token = args["token"] as? String,
        token == folder.token, bundle.fingerprint == digest
      else {
        result(denied)
        return
      }
      pending = nil
      if call.method == "discardSalesDestination" {
        result(nil)
        return
      }
      guard call.method == "saveSalesBundle", NSApp.isActive else {
        result(denied)
        return
      }
      DispatchQueue.global(qos: .userInitiated).async {
        do {
          let proof = try folder.commit(bundle, sources: selected)
          DispatchQueue.main.async { result(proof) }
        } catch { DispatchQueue.main.async { result(self.problem(error)) } }
      }
    }
  }
#endif
