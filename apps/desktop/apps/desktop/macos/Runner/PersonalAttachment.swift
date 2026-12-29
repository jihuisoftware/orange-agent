import Foundation
import PDFKit
import CryptoKit
import Darwin
import ImageIO
import CoreGraphics

/// Native file handles are created only from system picker URLs. Neither a
/// service nor a Dart argument can supply a path to the save operation.
enum PersonalAttachment {
  enum Failure: Error { case invalid, oversize, unavailable }

  static func limit(_ ext: String) throws -> Int {
    switch ext {
    case "png", "wav": return 16 * 1024 * 1024
    case "txt": return 65536
    default: throw Failure.invalid
    }
  }

  static func read(_ url: URL, extensionInput: Bool = false, vision: Bool = false, document: Bool = false) throws -> Data {
    guard url.isFileURL else { throw Failure.invalid }
    let ext = url.pathExtension.lowercased()
    let bound: Int
    if document {
      guard (["txt", "md", "csv", "pdf", "html", "htm"]+OfficeReader.formats).contains(ext) else { throw Failure.invalid }
      bound = ext == "pdf" || OfficeReader.formats.contains(ext) ? 8 * 1024 * 1024 : 512 * 1024
    } else {
      bound = try vision && ["png","jpg","jpeg"].contains(ext) ? 16 * 1024 * 1024 : (extensionInput && ["csv", "ics", "md", "txt"].contains(ext) ? 32768 : limit(ext))
    }
    let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
    guard fd >= 0 else { throw Failure.unavailable }
    defer { Darwin.close(fd) }
    var start = stat()
    guard fstat(fd, &start) == 0, start.st_mode & S_IFMT == S_IFREG,
          start.st_nlink == 1, start.st_size > 0 else { throw Failure.invalid }
    guard start.st_size <= bound else { throw Failure.oversize }
    var bytes = Data(count: Int(start.st_size))
    try bytes.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
      guard let base = raw.baseAddress else { throw Failure.invalid }
      var offset = 0
      while offset < raw.count {
        let read = Darwin.read(fd, base.advanced(by: offset), raw.count - offset)
        if read < 0 && errno == EINTR { continue }
        guard read > 0 else { throw Failure.unavailable }
        offset += read
      }
    }
    var final = stat()
    guard lstat(url.path, &final) == 0, final.st_dev == start.st_dev, final.st_ino == start.st_ino,
          final.st_size == start.st_size, final.st_nlink == 1,
          final.st_mtimespec.tv_sec == start.st_mtimespec.tv_sec,
          final.st_mtimespec.tv_nsec == start.st_mtimespec.tv_nsec,
          final.st_ctimespec.tv_sec == start.st_ctimespec.tv_sec,
          final.st_ctimespec.tv_nsec == start.st_ctimespec.tv_nsec else { throw Failure.unavailable }
    return bytes
  }

  // Only a transient text snapshot crosses the channel. No bookmark, file
  // path, PDF links, embedded files or page annotations are returned.
  static func documentText(_ url: URL) throws -> (String, String) {
    let data = try read(url, document: true)
    let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    let ext=url.pathExtension.lowercased()
    if OfficeReader.formats.contains(ext) {
      return (try OfficeReader.extract(data, ext:ext), digest)
    }
    if ext == "pdf" {
      guard let pdf = PDFDocument(data: data), !pdf.isEncrypted, pdf.allowsCopying,
            (1...80).contains(pdf.pageCount) else { throw Failure.invalid }
      var parts: [String] = []
      var size = 0
      for i in 0..<pdf.pageCount {
        guard let page = pdf.page(at: i) else { throw Failure.invalid }
        let text = page.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if text.isEmpty { continue }
        size += text.utf8.count
        guard size <= 512 * 1024 else { throw Failure.oversize }
        parts.append("第 \(i + 1) 页\n" + text)
      }
      guard !parts.isEmpty else { throw Failure.invalid }
      return (parts.joined(separator: "\n\n"), digest)
    }
    guard let text = String(data: data, encoding: .utf8), !text.contains("\0") else { throw Failure.invalid }
    return (text, digest)
  }

  // Decode the selected frame in the native process. Re-encode only the
  // visible pixels on white, never forwarding location tags or hidden RGB.
  static func visionSnapshot(_ url: URL) throws -> Data {
    let ext = url.pathExtension.lowercased()
    guard ["png", "jpg", "jpeg"].contains(ext) else { throw Failure.invalid }
    let bytes = try read(url, vision: true)
    guard let source = CGImageSourceCreateWithData(bytes as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
          CGImageSourceGetCount(source) == 1,
          let type = CGImageSourceGetType(source) as String?,
          type == (ext == "png" ? "public.png" : "public.jpeg"),
          let fields = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let w = fields[kCGImagePropertyPixelWidth] as? Int,
          let h = fields[kCGImagePropertyPixelHeight] as? Int,
          (16...8192).contains(w), (16...8192).contains(h), w * h <= 24_000_000,
          let color = CGColorSpace(name: CGColorSpace.sRGB) else { throw Failure.invalid }
    var previous = 0
    for edge in [1536, 1024, 768, 512, 384] {
      let side = min(edge, max(w, h))
      if side == previous { continue }
      previous = side
      let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: side,
        kCGImageSourceShouldCacheImmediately: true,
      ]
      guard let frame = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
            min(frame.width,frame.height) >= 16, max(frame.width,frame.height) <= side,
            let canvas = CGContext(data: nil, width: frame.width, height: frame.height, bitsPerComponent: 8,
              bytesPerRow: 0, space: color, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
              else { throw Failure.invalid }
      let rect = CGRect(x: 0, y: 0, width: frame.width, height: frame.height)
      canvas.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
      canvas.fill(rect)
      canvas.draw(frame, in: rect)
      let encoded = NSMutableData()
      guard let image = canvas.makeImage(),
            let destination = CGImageDestinationCreateWithData(encoded, "public.png" as CFString, 1, nil)
            else { throw Failure.invalid }
      CGImageDestinationAddImage(destination, image, nil)
      guard CGImageDestinationFinalize(destination) else { throw Failure.invalid }
      let data = encoded as Data
      var snapshot = Data(data.prefix(8)), cursor = 8
      while cursor + 12 <= data.count {
        let size = data[cursor..<(cursor+4)].reduce(0) { ($0 << 8) | Int($1) }
        let end = cursor + size + 12
        guard end <= data.count else { throw Failure.invalid }
        let tag = String(decoding: data[(cursor+4)..<(cursor+8)], as: UTF8.self)
        if ["IHDR", "IDAT", "IEND"].contains(tag) { snapshot.append(data[cursor..<end]) }
        cursor = end
      }
      guard cursor == data.count else { throw Failure.invalid }
      if snapshot.count <= 640 * 1024 { return snapshot }
    }
    throw Failure.oversize
  }

  static func fileIndex(_ urls: [URL]) throws -> [[String: String]] {
    guard (1...8).contains(urls.count) else { throw Failure.oversize }
    var rows = [[String: String]]()
    var total = 0
    for url in urls {
      let ext = url.pathExtension.lowercased()
      guard (["pdf","md","txt","csv"]+OfficeReader.formats).contains(ext) else { throw Failure.invalid }
      let granted = url.startAccessingSecurityScopedResource()
      defer { if granted { url.stopAccessingSecurityScopedResource() } }
      let (text, digest) = try documentText(url)
      total += text.utf8.count
      guard total <= 1024 * 1024 else { throw Failure.oversize }
      rows.append(["name":url.lastPathComponent,"extension":ext,"sha256":digest,"text":text])
    }
    return rows
  }

  static func save(_ bytes: Data, to url: URL, ext: String, digest: String) throws {
    let bound: Int
    if ["md","csv"].contains(ext) {
      guard bytes.count <= 65536, let text = String(data: bytes, encoding: .utf8),
            !text.contains("\0") else { throw Failure.invalid }
      bound = 65536
    } else { bound = try limit(ext) }
    guard url.isFileURL, url.pathExtension.lowercased() == ext,
          !bytes.isEmpty, bytes.count <= bound,
          SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == digest
    else { throw Failure.invalid }
    try writeFresh(bytes, to: url, ext: ext)
  }

  static func writeFresh(_ bytes: Data, to url: URL, ext: String) throws {
    guard url.isFileURL, url.pathExtension.lowercased() == ext, !bytes.isEmpty else { throw Failure.invalid }
    let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw Failure.unavailable }
    var original = stat()
    var complete = false
    defer {
      var current = stat()
      if !complete && lstat(url.path, &current) == 0 && original.st_dev == current.st_dev &&
        original.st_ino == current.st_ino { Darwin.unlink(url.path) }
      Darwin.close(fd)
    }
    guard fstat(fd, &original) == 0, original.st_mode & S_IFMT == S_IFREG else { throw Failure.unavailable }
    try bytes.withUnsafeBytes { raw in
      guard let base = raw.baseAddress else { throw Failure.invalid }
      var offset = 0
      while offset < raw.count {
        let wrote = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
        if wrote < 0 && errno == EINTR { continue }
        guard wrote > 0 else { throw Failure.unavailable }
        offset += wrote
      }
    }
    var final = stat()
    guard fsync(fd) == 0, lstat(url.path, &final) == 0, final.st_nlink == 1,
          original.st_ino == final.st_ino, original.st_dev == final.st_dev,
          final.st_size == bytes.count else { throw Failure.unavailable }
    complete = true
  }
}

#if canImport(FlutterMacOS)
import Cocoa
import FlutterMacOS
import UniformTypeIdentifiers

final class PersonalAttachmentPicker {
  private var copies: DocumentCopies?
  private var destination: SalesFolder?

  private var target: (token: String, url: URL, ext: String, digest: String, expiry: TimeInterval, mission: Bool, outline: Bool)?

  func perform(_ call: FlutterMethodCall, on window: NSWindow, result: @escaping FlutterResult) {
    let invalid = FlutterError(code: "MEDIA_DESTINATION", message: nil, details: nil)
    if ["chooseDocumentCopies","commitDocumentCopies","discardDocumentCopies"].contains(call.method) {
      guard let args = call.arguments as? [String:String], let plan = copies,
        args["token"] == plan.token, plan.valid else { result(invalid); return }
      let selected = destination
      destination = nil
      switch call.method {
      case "chooseDocumentCopies":
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        panel.prompt = "创建整理副本"
        panel.message = "将在所选位置新建 \(plan.directory)，共 \(Set(plan.names).count) 个文件。不会移动、覆盖或删除原件。"
        panel.beginSheetModal(for:window) { response in
          guard response == .OK, let dir = panel.url else { result(nil); return }
          guard self.copies === plan, plan.valid, let folder = try? SalesFolder(dir)
          else { result(invalid); return }
          self.destination = folder
          DispatchQueue.main.asyncAfter(deadline:.now()+120) { [weak picker = self, weak old = folder] in
            if let old, picker?.destination === old { picker?.destination = nil }
          }
          result(folder.token)
        }
      case "commitDocumentCopies":
        guard let folder = selected, args["destination"] == folder.token else { result(invalid); return }
        copies = nil
        DispatchQueue.global(qos:.userInitiated).async {
          do {
            let count = try folder.copyDocuments(plan)
            DispatchQueue.main.async { result(count) }
          } catch {
            DispatchQueue.main.async { result(invalid) }
          }
        }
      default:
        copies = nil
        result(nil)
      }
      return
    }
    let batch = call.method == "selectResearchFiles"
    let document = batch || call.method == "selectResearchDocument"
    let vision = call.method == "selectVisionSnapshot"
    let extensionInput = call.method == "selectExtensionInput"
    if document || vision || call.method == "selectPersonalAttachment" || call.method == "selectLocalMedia" || extensionInput {
      let allowed = document ? ["pdf","txt","md","csv","html","htm"] + OfficeReader.formats : vision ? ["png","jpg","jpeg"] : extensionInput ? ["csv", "ics", "md", "txt"] : ["txt", "png", "wav"]
      guard let formats = call.arguments as? [String], !formats.isEmpty,
            formats.allSatisfy({ allowed.contains($0) }) else {
        result(FlutterError(code: "MEDIA_FORMAT", message: nil, details: nil))
        return
      }
      let panel = NSOpenPanel()
      panel.allowedContentTypes = formats.compactMap { UTType(filenameExtension: $0) }
      panel.canChooseFiles = true
      panel.canChooseDirectories = false
      panel.allowsMultipleSelection = batch
      panel.resolvesAliases = false
      panel.message = call.method == "selectLocalMedia" ? "仅在本机检查所选文件。不会上传或调用模型。" : "仅在本机检查文件。确认上传之前不会发送内容。"
      if document { panel.message = "只在本机提取文本快照。不会上传、运行脚本或改动原文件。" }
      if batch { panel.message = "选择最多 8 个文件生成本机索引。只读，不会移动、删除或上传文件。" }
      if vision { panel.message = "仅读取一张本机图片并去除元数据。确认后才会在本机识别。" }
      if extensionInput { panel.message = "将选中文本复制到工具参数中。核对并批准前不会发送内容。" }
      panel.beginSheetModal(for: window) { response in
        guard response == .OK, let url = panel.url else { result(nil); return }
        if batch {
          let files = panel.urls
          guard (1...8).contains(files.count),
                files.allSatisfy({formats.contains($0.pathExtension.lowercased())}) else { result(invalid); return }
          DispatchQueue.global(qos: .userInitiated).async {
            do {
              let rows = try PersonalAttachment.fileIndex(files)
              let plan = try DocumentCopies(files, rows)
              DispatchQueue.main.async {
                self.copies = plan
                self.destination = nil
                DispatchQueue.main.asyncAfter(deadline:.now()+600) { [weak picker = self, weak old = plan] in
                  if let old, picker?.copies === old { picker?.copies = nil; picker?.destination = nil }
                }
                result(plan.preview(rows))
              }
            } catch {
              let code = (error as? PersonalAttachment.Failure) == .oversize ? "MEDIA_TOO_LARGE" : "MEDIA_FILE_UNAVAILABLE"
              DispatchQueue.main.async { result(FlutterError(code: code, message: nil, details: nil)) }
            }
          }
          return
        }
        let ext = url.pathExtension.lowercased()
        guard formats.contains(ext) else { result(FlutterError(code: "MEDIA_FORMAT", message: nil, details: nil)); return }
        let scoped = url.startAccessingSecurityScopedResource()
        DispatchQueue.global(qos: .userInitiated).async {
          defer { if scoped { url.stopAccessingSecurityScopedResource() } }
          do {
            if document {
              let (text, digest) = try PersonalAttachment.documentText(url)
              DispatchQueue.main.async {
                result(["name": url.lastPathComponent, "extension": ext, "text": text, "sha256": digest])
              }
              return
            }
            let bytes = try vision ? PersonalAttachment.visionSnapshot(url) : PersonalAttachment.read(url, extensionInput: extensionInput)
            DispatchQueue.main.async {
              result(["extension": vision ? "png" : ext, "content": FlutterStandardTypedData(bytes: bytes)])
            }
          } catch {
            let code = (error as? PersonalAttachment.Failure) == .oversize ? "MEDIA_TOO_LARGE" : "MEDIA_FILE_UNAVAILABLE"
            DispatchQueue.main.async { result(FlutterError(code: code, message: nil, details: nil)) }
          }
        }
      }
      return
    }
    guard let args = call.arguments as? [String: Any] else { result(invalid); return }
    let research = call.method == "chooseResearchDestination"
    let mission = call.method == "chooseMissionDestination"
    if mission || research || call.method == "choosePersonalAttachmentDestination" {
      let permitted = mission ? ResearchOffice.finalFormats :
        (research ? ["md","csv"] + ResearchOffice.formats : ["png","wav","txt"])
      guard let ext = args["extension"] as? String, permitted.contains(ext),
            let type = UTType(filenameExtension: ext), let digest = args["sha256"] as? String,
            digest.utf8.count == 64, digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
      else { result(invalid); return }
      let outline = args["outline"] as? Bool == true
      guard !outline || (mission && ["docx","pdf"].contains(ext)) else { result(invalid); return }
      let panel = NSSavePanel()
      panel.allowedContentTypes = [type]
      panel.allowsOtherFileTypes = false
      panel.nameFieldStringValue = "orange-" + String(digest.prefix(12)) + "." + ext
      panel.message = "请选择新文件。不会覆盖或自动打开已有文件。"
      target = nil
      panel.beginSheetModal(for: window) { response in
        guard response == .OK, let url = panel.url else { result(nil); return }
        var st = stat()
        guard url.isFileURL, url.pathExtension.lowercased() == ext,
              lstat(url.path, &st) != 0, errno == ENOENT else { result(invalid); return }
        let token = UUID().uuidString
        self.target = (token, url, ext, digest, ProcessInfo.processInfo.systemUptime + 120, mission, outline)
        DispatchQueue.main.asyncAfter(deadline: .now() + 120) { [weak owner = self] in
          if owner?.target?.token == token { owner?.target = nil }
        }
        result(token)
      }
      return
    }
    guard let token = args["token"] as? String, let selected = target, token == selected.token else {
      result(invalid); return
    }
    target = nil
    if call.method == "discardPersonalAttachmentDestination" { result(nil); return }
    guard call.method == "savePersonalAttachment", selected.expiry > ProcessInfo.processInfo.systemUptime,
          let bytes = (args["content"] as? FlutterStandardTypedData)?.data else { result(invalid); return }
    let scoped = selected.url.startAccessingSecurityScopedResource()
    DispatchQueue.global(qos: .userInitiated).async {
      defer { if scoped { selected.url.stopAccessingSecurityScopedResource() } }
      do {
        if selected.mission {
          try ResearchOffice.saveFinal(bytes, to: selected.url, ext: selected.ext, digest: selected.digest, outline: selected.outline)
        } else if ResearchOffice.formats.contains(selected.ext) {
          try ResearchOffice.save(bytes, to: selected.url, ext: selected.ext, digest: selected.digest)
        } else {
          try PersonalAttachment.save(bytes, to: selected.url, ext: selected.ext, digest: selected.digest)
          if selected.ext == "md" {
            guard try PersonalAttachment.read(selected.url, document: true) == bytes else {
              throw PersonalAttachment.Failure.unavailable
            }
          }
        }
        DispatchQueue.main.async { result(true) }
      } catch {
        DispatchQueue.main.async { result(invalid) }
      }
    }
  }
}
#endif
