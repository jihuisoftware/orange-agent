import CryptoKit
import Foundation
import ImageIO
import Vision

/// One invocation on the exact RGB snapshot already shown to the user.
/// This code has no file, clipboard, prompt or conversation interface.
final class LocalImageText {
  enum Failure: String, Error {
    case image = "OCR_IMAGE"
    case cancelled = "OCR_CANCELLED"
    case excessive = "OCR_LIMIT"
    case unavailable = "OCR_UNAVAILABLE"
  }

  struct Output {
    let lines: [String]
    // One top-left normalized rectangle and recognition confidence per line.
    // Flutter can show the pixels from its existing snapshot without another read.
    let regions: [[Double]]
  }

  let id: String
  private let request = VNRecognizeTextRequest()
  private let lock = NSLock()
  private var stopped = false
  private var used = false
  private var recognizing = false

  init(id: String) { self.id = id }

  func cancel() {
    lock.lock()
    stopped = true
    let running = recognizing
    lock.unlock()
    if running { request.cancel() }
  }

  private func check(start: Bool = false, recognizing: Bool = false) throws {
    lock.lock()
    defer { lock.unlock() }
    guard !stopped, !(start && used) else { throw Failure.cancelled }
    if start { used = true }
    self.recognizing = recognizing
  }

  private static func decode(_ data: Data, expected: String) throws -> CGImage {
    guard (33...655360).contains(data.count),
          data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]),
          SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == expected
    else { throw Failure.image }
    // Reject animation, embedded profiles and metadata before image decoding.
    var rest = data[...]
    rest = rest.dropFirst(8)
    var header = false, pixels = false, end = false
    while !rest.isEmpty {
      guard !end, rest.count >= 12 else { throw Failure.image }
      let size = rest.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
      guard size <= rest.count - 12 else { throw Failure.image }
      switch String(decoding: rest.dropFirst(4).prefix(4), as: UTF8.self) {
      case "IHDR" where !header && size == 13:
        let fields = Array(rest.dropFirst(8).prefix(13))
        guard fields[8] == 8, [2, 6].contains(fields[9]), fields[12] == 0 else { throw Failure.image }
        header = true
      case "IDAT" where header: pixels = true
      case "IEND" where pixels && size == 0: end = true
      default: throw Failure.image
      }
      rest = rest.dropFirst(12 + size)
    }
    guard end, let source = CGImageSourceCreateWithData(data as CFData, nil),
          CGImageSourceGetCount(source) == 1,
          let meta = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let width = meta[kCGImagePropertyPixelWidth] as? Int,
          let height = meta[kCGImagePropertyPixelHeight] as? Int,
          (16...2048).contains(width), (16...2048).contains(height),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
          image.width == width, image.height == height,
          CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete
    else { throw Failure.image }
    return image
  }

  func recognize(_ data: Data, expected: String) throws -> Output {
    try check(start: true)
    let image = try Self.decode(data, expected: expected)
    request.recognitionLevel = .accurate
    let languages = try request.supportedRecognitionLanguages()
    // English-first recognition can turn Han characters into Latin glyphs.
    let selected = ["zh-Hans", "en-US", "zh-Hant"].filter(languages.contains)
    guard !selected.isEmpty else { throw Failure.unavailable }
    request.recognitionLanguages = selected
    // Detecting the language again adds a costly second pass on a cold Mac.
    // Keep accurate recognition with the explicit Chinese and English list.
    if #available(macOS 13.0, *) { request.automaticallyDetectsLanguage = false }
    request.usesLanguageCorrection = true
    try check(recognizing: true)
    try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
    try check()
    guard let found = request.results else { throw Failure.unavailable }
    var lines = [String]()
    var regions = [[Double]]()
    var bytes = 0
    for observation in found {
      guard let top = observation.topCandidates(1).first else { continue }
      let line = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
      if line.isEmpty { continue }
      bytes += line.utf8.count + (lines.isEmpty ? 0 : 1)
      guard bytes <= 32768, lines.count < 256 else { throw Failure.excessive }
      let box = observation.boundingBox.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
      guard !box.isNull, !box.isEmpty, top.confidence.isFinite else { throw Failure.unavailable }
      regions.append([Double(box.minX), Double(1 - box.maxY), Double(box.maxX),
                      Double(1 - box.minY), Double(top.confidence)])
      lines.append(line)
    }
    try check()
    return Output(lines: lines, regions: regions)
  }
}
