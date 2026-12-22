import Foundation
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

  static func read(_ url: URL, extensionInput: Bool = false, vision: Bool = false) throws -> Data {
    guard url.isFileURL else { throw Failure.invalid }
    let ext = url.pathExtension.lowercased()
    let bound = try vision && ["png","jpg","jpeg"].contains(ext) ? 16 * 1024 * 1024 : (extensionInput && ["csv", "ics", "md", "txt"].contains(ext) ? 32768 : limit(ext))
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

  static func save(_ bytes: Data, to url: URL, ext: String, digest: String) throws {
    let bound = try limit(ext)
    guard url.isFileURL, url.pathExtension.lowercased() == ext,
          !bytes.isEmpty, bytes.count <= bound,
          SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == digest
    else { throw Failure.invalid }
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
  private var target: (token: String, url: URL, ext: String, digest: String, expiry: TimeInterval)?

  func perform(_ call: FlutterMethodCall, on window: NSWindow, result: @escaping FlutterResult) {
    let invalid = FlutterError(code: "MEDIA_DESTINATION", message: nil, details: nil)
    let vision = call.method == "selectVisionSnapshot"
    let extensionInput = call.method == "selectExtensionInput"
    if vision || call.method == "selectPersonalAttachment" || call.method == "selectLocalMedia" || extensionInput {
      let allowed = vision ? ["png","jpg","jpeg"] : extensionInput ? ["csv", "ics", "md", "txt"] : ["txt", "png", "wav"]
      guard let formats = call.arguments as? [String], !formats.isEmpty,
            formats.allSatisfy({ allowed.contains($0) }) else {
        result(FlutterError(code: "MEDIA_FORMAT", message: nil, details: nil))
        return
      }
      let panel = NSOpenPanel()
      panel.allowedContentTypes = formats.compactMap { UTType(filenameExtension: $0) }
      panel.canChooseFiles = true
      panel.canChooseDirectories = false
      panel.allowsMultipleSelection = false
      panel.resolvesAliases = false
      panel.message = call.method == "selectLocalMedia" ? "仅在本机检查所选文件。不会上传或调用模型。" : "仅在本机检查文件。确认上传之前不会发送内容。"
      if vision { panel.message = "仅读取一张本机图片并去除元数据。确认后才会在本机识别。" }
      if extensionInput { panel.message = "将选中文本复制到工具参数中。核对并批准前不会发送内容。" }
      panel.beginSheetModal(for: window) { response in
        guard response == .OK, let url = panel.url else { result(nil); return }
        let ext = url.pathExtension.lowercased()
        guard formats.contains(ext) else { result(FlutterError(code: "MEDIA_FORMAT", message: nil, details: nil)); return }
        let scoped = url.startAccessingSecurityScopedResource()
        DispatchQueue.global(qos: .userInitiated).async {
          defer { if scoped { url.stopAccessingSecurityScopedResource() } }
          do {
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
    if call.method == "choosePersonalAttachmentDestination" {
      guard let ext = args["extension"] as? String, ["png", "wav", "txt"].contains(ext),
            let type = UTType(filenameExtension: ext), let digest = args["sha256"] as? String,
            digest.utf8.count == 64, digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
      else { result(invalid); return }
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
        self.target = (token, url, ext, digest, ProcessInfo.processInfo.systemUptime + 120)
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
        try PersonalAttachment.save(bytes, to: selected.url, ext: selected.ext, digest: selected.digest)
        DispatchQueue.main.async { result(true) }
      } catch {
        DispatchQueue.main.async { result(invalid) }
      }
    }
  }
}
#endif
