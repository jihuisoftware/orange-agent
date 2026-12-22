import CoreText
import Foundation
import ImageIO
import CryptoKit

@main struct CheckImageText {
  static func digest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }

  static func denied(_ expected: LocalImageText.Failure, _ action: () throws -> LocalImageText.Output) throws {
    do {
      _ = try action()
      throw ProbeFailure.allowed
    } catch let failure as LocalImageText.Failure where failure == expected { }
  }

  enum ProbeFailure: Error { case allowed, mismatch }

  static func chineseFixture(_ url: URL, bilingual: Bool = false) throws {
    let context = CGContext(data: nil, width: 960, height: bilingual ? 440 : 220, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    context.setFillColor(gray: 1, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: 960, height: context.height))
    context.setFillColor(gray: 0, alpha: 1)
    let font = CTFontCreateWithName("PingFangSC-Regular" as CFString, 86, nil)
    let text = NSAttributedString(string: "个人工作台  62459", attributes: [
      NSAttributedString.Key(kCTFontAttributeName as String): font,
    ])
    context.textPosition = CGPoint(x: 72, y: bilingual ? 298 : 78)
    CTLineDraw(CTLineCreateWithAttributedString(text), context)
    if bilingual {
      context.textPosition = CGPoint(x: 72, y: 78)
      let second = NSAttributedString(string: "Orange 48217", attributes: [
        NSAttributedString.Key(kCTFontAttributeName as String): font,
      ])
      CTLineDraw(CTLineCreateWithAttributedString(second), context)
    }
    let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    guard CGImageDestinationFinalize(destination) else { throw ProbeFailure.mismatch }
  }

  static func run() throws {
    if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--bilingual" {
      let target = URL(fileURLWithPath: CommandLine.arguments[2])
      let input = target.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".png")
      defer { try? FileManager.default.removeItem(at: input) }
      try chineseFixture(input, bilingual: true)
      let sample = try PersonalAttachment.visionSnapshot(input)
      let output = try LocalImageText(id: UUID().uuidString).recognize(sample, expected: digest(sample))
      guard output.lines.joined().filter({ !$0.isWhitespace }) == "个人工作台62459Orange48217",
            output.regions.count == output.lines.count, output.regions.allSatisfy(validRegion),
            let first = output.regions.first, let last = output.regions.last,
            first[3] < 0.5, last[1] > 0.5 else { throw ProbeFailure.mismatch }
      try sample.write(to: target, options: .withoutOverwriting)
      print("OCR_BILINGUAL top=true bottom=true exact=true")
      return
    }
    let fixture = URL(fileURLWithPath: CommandLine.arguments[1])
    let original = try Data(contentsOf: fixture)
    let bytes = try PersonalAttachment.visionSnapshot(fixture)
    let hash = digest(bytes)
    let job = LocalImageText(id: UUID().uuidString)
    let start = DispatchTime.now().uptimeNanoseconds
    let result = try job.recognize(bytes, expected: hash)
    let lines = result.lines
    let elapsed = (DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
    guard result.regions.count == lines.count, result.regions.allSatisfy(validRegion),
          lines.joined(separator: " ").lowercased().contains("a powdery surface is closely explored"),
          try Data(contentsOf: fixture) == original else { throw ProbeFailure.mismatch }
    print("OCR_CROP exact=true sourceUnchanged=true")
    try denied(.cancelled) { try job.recognize(bytes, expected: hash) }
    let cancelled = LocalImageText(id: UUID().uuidString)
    cancelled.cancel()
    try denied(.cancelled) { try cancelled.recognize(bytes, expected: hash) }
    try denied(.image) { try LocalImageText(id: "mismatch").recognize(bytes, expected: digest(Data())) }
    var metadata = bytes
    metadata.insert(contentsOf: [0,0,0,0,116,69,88,116,0,0,0,0], at: 33)
    var tail = bytes
    tail.append(0)
    for input in [Data(), Data(repeating: 0, count: 655361), metadata, tail, bytes.dropLast(1)] {
      try denied(.image) { try LocalImageText(id: "invalid").recognize(input, expected: digest(input)) }
    }
    print("OCR_GUARD replayDenied=true cancelled=true hashMismatch=true malformed=5")
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("fixture.png")
    try chineseFixture(url)
    let sample = try PersonalAttachment.visionSnapshot(url)
    let chinese = try LocalImageText(id: "cn").recognize(sample, expected: digest(sample))
    guard chinese.lines.joined().filter({ !$0.isWhitespace }) == "个人工作台62459",
          chinese.regions.count == chinese.lines.count, chinese.regions.allSatisfy(validRegion) else {
      throw ProbeFailure.mismatch
    }
    print("OCR_CN printed=true digits=true")
    if CommandLine.arguments.dropFirst(2).first == "--time" {
      let then = DispatchTime.now().uptimeNanoseconds
      let repeated = try LocalImageText(id: "repeat").recognize(bytes, expected: hash)
      let warm = (DispatchTime.now().uptimeNanoseconds - then) / 1_000_000
      guard repeated.lines == lines, elapsed < 90000, warm < 90000 else { throw ProbeFailure.mismatch }
      print("OCR_TIME first_ms=\(elapsed) repeat_ms=\(warm) unchanged=true")
    }
  }

  static func validRegion(_ box: [Double]) -> Bool {
    box.count == 5 && box.allSatisfy { (0...1).contains($0) }
      && box[0] < box[2] && box[1] < box[3]
  }

  static func main() {
    do { try run() }
    catch { print("OCR_PROBE_FAILED", type(of: error)); exit(1) }
  }
}
