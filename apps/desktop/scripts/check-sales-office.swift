import Foundation

/// Only temporary synthetic files from check-sales.py are eligible.
@main
enum SalesTrial {
  static func main() throws {
    let args = CommandLine.arguments
    let fm = FileManager.default
    precondition(args.count == 3)
    let root = URL(fileURLWithPath: args[1], isDirectory: true).resolvingSymlinksInPath()
    precondition(
      root.deletingLastPathComponent().path
        == URL(fileURLWithPath: "/private/tmp", isDirectory: true).resolvingSymlinksInPath().path
        && root.lastPathComponent.hasPrefix("oa-sales-"))
    let csv = root.appendingPathComponent("orders.csv")
    let urls = [csv, root.appendingPathComponent("prices.xlsx")]
    if args[2] == "verify" {
      let digest = SalesOffice.hash(
        try Data(contentsOf: root.appendingPathComponent("review.json")))
      let folder = try SalesFolder(
        root.appendingPathComponent("Orange-Sales-" + digest.prefix(12), isDirectory: true))
      let expected = try JSONDecoder().decode(
        [String: String].self, from: Data(contentsOf: root.appendingPathComponent("receipt.json")))
      var wrong = expected
      wrong["docx"] = String(repeating: "0", count: 64)
      precondition((try? folder.readProof(digest, matching: wrong)) == nil)
      let proof = try folder.readProof(digest, matching: expected)
      precondition(proof["summary"]?.contains("PRIVATE_") == false)
      FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: proof))
      return
    }
    let (selection, wire) = try SalesSelection.read([root])
    if args[2] == "scan" {
      precondition((try? SalesSelection.read([csv, csv])) == nil)
      try wire.write(to: root.appendingPathComponent("snapshot.json"), options: .withoutOverwriting)
      return
    }
    precondition(["prepare", "export"].contains(args[2]))
    let payload = try Data(contentsOf: root.appendingPathComponent("review.json"))
    let digest = SalesOffice.hash(payload)
    precondition((try? SalesOffice(payload, digest: "wrong")) == nil)
    var changed = try JSONSerialization.jsonObject(with: payload) as! [String: Any]
    var totals = changed["totals"] as! [String: Any]
    totals["net"] = "0.01"
    changed["totals"] = totals
    let invalid = try JSONSerialization.data(withJSONObject: changed)
    precondition((try? SalesOffice(invalid, digest: SalesOffice.hash(invalid))) == nil)
    let bundle = try SalesOffice(payload, digest: digest)
    if args[2] == "prepare" {
      let expected = [
        "token": "destination", "report": digest, "directory": bundle.directory,
        "docx": SalesOffice.hash(bundle.word), "xlsx": SalesOffice.hash(bundle.excel),
      ]
      FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: expected))
      return
    }
    let folder = try SalesFolder(root)
    precondition(folder.canPublish(bundle))
    let original = try Data(contentsOf: csv)
    var other = original
    other[other.count - 3] ^= 1
    try other.write(to: csv)
    precondition((try? folder.commit(bundle, sources: selection)) == nil)
    let output = root.appendingPathComponent(bundle.directory, isDirectory: true)
    precondition(!fm.fileExists(atPath: output.path))
    try original.write(to: csv)
    let extra = root.appendingPathComponent("another.csv")
    try original.write(to: extra, options: .withoutOverwriting)
    precondition((try? folder.commit(bundle, sources: selection)) == nil)
    try fm.removeItem(at: extra)
    let stale = try SalesSelection.read(urls).0
    stale.invalidate()
    precondition((try? folder.commit(bundle, sources: stale)) == nil)
    let proof = try folder.commit(bundle, sources: selection)
    let readback = try SalesFolder(output).readProof(digest)
    precondition(readback == proof)
    let duplicate = try SalesFolder(root)
    precondition(!duplicate.canPublish(bundle))
    precondition((try? duplicate.commit(bundle, sources: selection)) == nil)
    let listing = try fm.contentsOfDirectory(atPath: root.path)
    precondition(listing.allSatisfy { !$0.hasPrefix(".orange-report-") })
    let names = try fm.contentsOfDirectory(atPath: output.path)
    if bundle.report.word_only == true {
      precondition(names == [SalesOffice.wordName])
      let nested = try OfficeReader.embeddedSales(bundle.word)
      precondition(nested == bundle.excel)
    } else {
      precondition(Set(names) == Set([SalesOffice.excelName, SalesOffice.wordName]))
    }
    try JSONSerialization.data(withJSONObject: proof).write(
      to: root.appendingPathComponent("receipt.json"), options: .withoutOverwriting)
  }
}
