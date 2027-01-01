import Foundation
import zlib

/// Bounded snapshot of a selected Office document. No extraction to disk,
/// formula evaluation, network requests, macros, linked parts or annotations.
enum OfficeReader {
  typealias Failure = PersonalAttachment.Failure
  static let formats = ["docx", "xlsx", "pptx"]

  private struct Part {
    let offset: Int, packed: Int, count: Int, method: Int, crc: UInt32
  }

  // ZIP32 only. Trust neither local lengths nor a guessed expansion ratio.
  // Validate all directory ranges, then inflate only the required XML parts.
  private struct Package {
    let data: Data
    var entries = [String:Part]()

    init(_ bytes: Data) throws {
      guard bytes.startIndex == 0, bytes.count >= 22, bytes.count <= 8*1024*1024 else { throw Failure.invalid }
      data = bytes
      func u16(_ i: Int) -> Int { Int(bytes[i]) | Int(bytes[i+1]) << 8 }
      func u32(_ i: Int) -> Int { u16(i) | u16(i+2) << 16 }
      let tail = bytes.count - 22
      guard u32(tail) == 0x06054b50, u32(tail+4) == 0, u16(tail+20) == 0,
            u16(tail+8) == u16(tail+10), (1...1024).contains(u16(tail+10)) else { throw Failure.invalid }
      let directory = u32(tail+16)
      guard directory + u32(tail+12) == tail else { throw Failure.invalid }
      var at = directory, expanded = 0
      var names = Set<String>()
      var ranges = [Range<Int>]()
      for _ in 0..<u16(tail+10) {
        guard at+46 <= tail, u32(at) == 0x02014b50, u16(at+34) == 0 else { throw Failure.invalid }
        let flags = u16(at+8), method = u16(at+10), size = u16(at+28)
        let start = u32(at+42), n = at+46
        let next = n+size+u16(at+30)+u16(at+32)
        guard flags & ~0x080e == 0, [0,8].contains(method), (1...512).contains(size),
              next <= tail, start+30 <= directory, u32(start) == 0x04034b50,
              u16(start+6) == flags, u16(start+8) == method, u16(start+26) == size,
              let path = String(data: bytes[n..<(n+size)], encoding: .utf8),
              !path.hasPrefix("/"), !path.contains("\\"), !path.contains("\0"),
              !path.split(separator:"/").contains(".."), names.insert(path.lowercased()).inserted,
              !path.lowercased().hasSuffix("vbaproject.bin") else { throw Failure.invalid }
        let offset = start+30+size+u16(start+28)
        let part = Part(offset: offset, packed: u32(at+20), count: u32(at+24), method: method, crc: UInt32(u32(at+16)))
        guard offset+part.packed <= directory,
              bytes[(start+30)..<(start+30+size)] == bytes[n..<(n+size)],
              method != 0 || part.packed == part.count else { throw Failure.invalid }
        if flags & 8 == 0 {
          guard u32(start+14) == Int(part.crc), u32(start+18) == part.packed,
                u32(start+22) == part.count else { throw Failure.invalid }
        }
        expanded += part.count
        guard expanded <= 32*1024*1024 else { throw Failure.oversize }
        ranges.append(start..<(offset+part.packed))
        entries[path] = part
        at = next
      }
      guard at == tail else { throw Failure.invalid }
      var end = 0
      for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
        guard range.lowerBound >= end else { throw Failure.invalid }
        end = range.upperBound
      }
    }

    func xml(_ name: String) throws -> Data {
      guard let part = entries[name], part.count > 0, part.packed > 0 else { throw Failure.invalid }
      guard part.count <= 4*1024*1024 else { throw Failure.oversize }
      let input = data.subdata(in:part.offset..<(part.offset+part.packed))
      var output: Data
      if part.method == 0 {
        output = input
      } else {
        output = Data(count:part.count)
        var stream = z_stream()
        guard inflateInit2_(&stream,-MAX_WBITS,ZLIB_VERSION,Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
          throw Failure.invalid
        }
        defer { inflateEnd(&stream) }
        let status = input.withUnsafeBytes { src in
          output.withUnsafeMutableBytes { dst -> Int32 in
            stream.next_in = UnsafeMutablePointer(mutating:src.bindMemory(to:UInt8.self).baseAddress)
            stream.avail_in = UInt32(part.packed)
            stream.next_out = dst.bindMemory(to:UInt8.self).baseAddress
            stream.avail_out = UInt32(part.count)
            return inflate(&stream,Z_FINISH)
          }
        }
        guard status == Z_STREAM_END, stream.total_in == part.packed, stream.total_out == part.count else {
          throw Failure.invalid
        }
      }
      let check = output.withUnsafeBytes { buf in
        crc32(0,buf.bindMemory(to:UInt8.self).baseAddress,UInt32(buf.count))
      }
      guard check == part.crc else { throw Failure.invalid }
      return output
    }
  }

  private final class PartReader: NSObject, XMLParserDelegate {
    enum Mode { case word, slides, slide, sheets, strings, cells, links }
    let mode: Mode
    let shared: [String]
    let tabular: Bool
    var date1904 = false, hiddenRows = 0, rowNumber = 0
    var records = [[String:Any]](), cells = [String:Any]()
    var targets = [String:String]()
    var references = [(String,String)]()
    var strings = [String]()
    var result = ""
    var stack = [String]()
    var row = [String](), cell = "", cellType = "", address = ""
    var hiddenColumns = IndexSet()
    var startedRows = false
    var suppressed: Int?, formula = false
    var nodes = 0, textBytes = 0
    var blocked = false

    private func columnIndex(_ reference: String) -> Int? {
      // Excel A1 references run from A1 through XFD1048576.
      let bytes = reference.uppercased().utf8
      let letters = bytes.prefix { (65...90).contains($0) }
      guard (1...3).contains(letters.count) else { return nil }
      let digits = bytes.dropFirst(letters.count)
      guard (1...7).contains(digits.count), digits.allSatisfy({ (48...57).contains($0) }),
            let row = Int(String(decoding: digits, as: UTF8.self)), (1...1048576).contains(row) else { return nil }
      let column = letters.reduce(0) { $0 * 26 + Int($1) - 64 }
      return column <= 16384 ? column : nil
    }

    init(_ data: Data, mode: Mode, shared:[String] = [], tabular:Bool = false) throws {
      self.mode = mode
      self.shared = shared
      self.tabular = tabular
      super.init()
      guard let xml = String(data:data,encoding:.utf8), !xml.contains("\0"),
            !xml.contains("<!DOCTYPE"), !xml.contains("<!ENTITY") else { throw Failure.invalid }
      let parser = XMLParser(data:data)
      parser.shouldResolveExternalEntities = false
      parser.externalEntityResolvingPolicy = .never
      parser.delegate = self
      guard parser.parse(), !blocked, stack.isEmpty, nodes > 0 else { throw Failure.invalid }
    }

    func parser(_ parser: XMLParser, didStartElement name: String,
                namespaceURI: String?, qualifiedName: String?, attributes attr:[String:String]) {
      nodes += 1
      guard nodes<=150000, stack.count<96 else { blocked=true; parser.abortParsing(); return }
      stack.append(name)
      if suppressed != nil { return }
      if mode == .sheets && name == "workbookPr" {
        date1904 = ["1","true"].contains(attr["date1904"] ?? "")
      }
      if tabular && mode == .cells {
        if name=="sheetFormatPr" && ["1","true"].contains(attr["zeroHeight"] ?? "") {
          blocked=true;parser.abortParsing();return
        }
        if name=="row" {
          guard let number=Int(attr["r"] ?? ""), number>rowNumber, number<=1048576 else {
            blocked=true;parser.abortParsing();return
          }
          rowNumber=number
          cells.removeAll(keepingCapacity:false)
          if ["1","true"].contains(attr["hidden"] ?? "") || attr["ht"].flatMap(Double.init)==0 {
            hiddenRows+=1
            suppressed=stack.count
            return
          }
        }
        if name=="rPh" { suppressed=stack.count;return }
      }
      if mode == .slide && name == "p:cNvPr" && ["1","true"].contains(attr["hidden"] ?? "") {
        guard let index = stack.lastIndex(where: { ["p:sp","p:grpSp","p:cxnSp","p:pic","p:graphicFrame","p:spTree"].contains($0) })
        else { blocked=true; parser.abortParsing(); return }
        suppressed = index + 1
        return
      }
      if mode == .word && ["w:del","w:moveFrom","w:instrText","w:delText"].contains(name)
          || mode == .slide && name=="p:sld" && ["0","false"].contains(attr["show"] ?? "")
          || mode == .cells && name=="row" && ["1","true"].contains(attr["hidden"] ?? "")
          || mode == .strings && name=="rPh" {
        suppressed=stack.count
        return
      }
      switch mode {
      case .links:
        if name=="Relationship",attr["TargetMode"] != "External",
           let id=attr["Id"], let path=attr["Target"],
           let kind=attr["Type"],kind.hasSuffix("/slide") || kind.hasSuffix("/worksheet") {
          if targets[id] != nil { blocked=true; parser.abortParsing(); return }
          targets[id]=path
        }
      case .slides, .sheets:
        if (mode == .sheets && name=="sheet" && (attr["state"] ?? "visible")=="visible") ||
            (mode == .slides && name=="p:sldId") {
          guard let id=attr["r:id"], references.count < 128 else {
            blocked=true; parser.abortParsing(); return
          }
          references.append((id,attr["name"] ?? ""))
        }
      case .strings:
        if name=="si" { cell="" }
      case .cells:
        if name=="col" && (["1","true"].contains(attr["hidden"] ?? "") ||
           (tabular && attr["width"].flatMap(Double.init)==0)) {
          // Reject ambiguous/late ranges instead of indexing potentially private text.
          guard !startedRows, let first=Int(attr["min"] ?? ""), let last=Int(attr["max"] ?? ""),
                first>=1, first<=last, last<=16384 else { blocked=true; parser.abortParsing(); return }
          hiddenColumns.insert(integersIn: first...last)
        }
        if name=="row" { row=[] }
        if name=="c" {
          startedRows=true
          cell=""
          cellType=attr["t"] ?? "n"
          address=attr["r"] ?? ""
          if tabular || !hiddenColumns.isEmpty {
            guard let column=columnIndex(address) else { blocked=true; parser.abortParsing(); return }
            if hiddenColumns.contains(column) { suppressed=stack.count; return }
            if tabular && (stack.dropLast().last != "row" ||
              Int(address.drop(while: { $0.isLetter })) != rowNumber) {
              blocked=true;parser.abortParsing();return
            }
          }
          formula=false
        }
        if name=="f" { formula=true }
      case .word:
        if name=="w:r" { cell=""; formula=false }
        if name=="w:vanish" || name=="w:webHidden" { formula=true }
        if name=="w:tab" { cell+="\t" }
        if name=="w:br" { cell+="\n" }
      case .slide:
        if name=="a:br" { result+="\n" }
      }
    }
    func parser(_ parser: XMLParser, foundCharacters value:String) {
      guard suppressed==nil else {return}
      textBytes+=value.utf8.count
      guard textBytes<=4*1024*1024 else {blocked=true;parser.abortParsing();return}
      switch mode {
      case .word:
        if stack.last=="w:t" && stack.contains("w:r") { cell+=value }
      case .slide:
        if stack.last=="a:t" { result+=value }
      case .strings:
        if stack.last=="t" && stack.contains("si") { cell+=value }
      case .cells:
        if stack.last=="v" || stack.last=="t" && cellType=="inlineStr" { cell+=value }
      default: break
      }
    }
    func parser(_ parser:XMLParser, foundCDATA data:Data) {
      guard let text=String(data:data,encoding:.utf8) else {blocked=true;parser.abortParsing();return}
      self.parser(parser,foundCharacters:text)
    }
    func parser(_ parser:XMLParser,didEndElement name:String,namespaceURI:String?,qualifiedName:String?) {
      guard stack.last==name else {blocked=true;parser.abortParsing();return}
      defer {stack.removeLast()}
      if let level=suppressed {
        if level==stack.count {suppressed=nil}
        return
      }
      switch mode {
      case .word:
        if name=="w:r" && !formula {result+=cell; cell=""}
        if name=="w:p" {result+="\n"}
      case .slide:
        if name=="a:p" {result+="\n"}
      case .strings:
        if name=="si" {strings.append(cell);cell=""}
      case .cells:
        if name=="c" {
          if formula {
            cell="[公式已省略]"
          } else if cellType=="s" {
            guard let i=Int(cell), shared.indices.contains(i) else {blocked=true;parser.abortParsing();return}
            cell=shared[i]
          }
          if !cell.isEmpty {
            textBytes+=cell.utf8.count+address.utf8.count
            guard textBytes<=4*1024*1024 else {blocked=true;parser.abortParsing();return}
            if tabular {
              guard let column=columnIndex(address), cells.count<48, cells[String(column)]==nil,
                    cell.utf16.count<=4096 else {blocked=true;parser.abortParsing();return}
              // Missing cells keep their original position. A formula/error is
              // distinguishable from a blank and can never use a cached value.
              if formula || !["n","s","inlineStr","d"].contains(cellType) {
                cells[String(column)]=NSNull()
              } else {
                cells[String(column)]=cell
              }
            } else {
              row.append(address.isEmpty ? cell : address+" "+cell)
            }
          }
        }
        if tabular && name=="row" && !cells.isEmpty {
          guard records.count<2001 else {blocked=true;parser.abortParsing();return}
          records.append(["n":rowNumber,"cells":cells])
        }
        if name=="row", !row.isEmpty { result+=row.joined(separator:" | ")+"\n";row=[] }
      default: break
      }
      if result.utf8.count>512*1024 {blocked=true;parser.abortParsing()}
    }
  }

  /// Preserve cell coordinates. Plain-text snapshots are deliberately never
  /// reparsed as tabular data, even for labels containing separators.
  // Only for an Orange-generated Word report whose hash is checked first.
  static func embeddedSales(_ data:Data) throws -> Data? {
    let package = try Package(data)
    let key = "word/embeddings/Sales.xlsx"
    guard package.entries[key] != nil else { return nil }
    return try package.xml(key)
  }

  static func tables(_ data:Data) throws -> [[String:Any]] {
    let package=try Package(data)
    let workbook=try PartReader(package.xml("xl/workbook.xml"),mode:.sheets)
    let targets=try PartReader(package.xml("xl/_rels/workbook.xml.rels"),mode:.links).targets
    let shared=package.entries["xl/sharedStrings.xml"] != nil
      ? try PartReader(package.xml("xl/sharedStrings.xml"),mode:.strings).strings : []
    var seen=Set<String>(), titles=Set<String>(), output=[[String:Any]]()
    var total=0
    for ref in workbook.references {
      guard let relative=targets[ref.0], !ref.1.isEmpty, titles.insert(ref.1).inserted else {throw Failure.invalid}
      let path=relative.hasPrefix("/") ? String(relative.dropFirst()) : "xl/"+relative
      guard path.hasPrefix("xl/worksheets/"),path.hasSuffix(".xml"),
            !path.dropFirst("xl/worksheets/".count).contains("/"), seen.insert(path).inserted else {throw Failure.invalid}
      let sheet=try PartReader(package.xml(path),mode:.cells,shared:shared,tabular:true)
      if sheet.records.isEmpty {continue}
      total+=sheet.textBytes
      guard output.count<8, total<=4*1024*1024 else {throw Failure.oversize}
      output.append(["sheet":ref.1,"rows":sheet.records,"calendar":workbook.date1904 ? "1904" : "1900",
                     "hidden_rows":sheet.hiddenRows,"hidden_columns":sheet.hiddenColumns.count])
    }
    guard !output.isEmpty else {throw Failure.invalid}
    return output
  }

  static func extract(_ data:Data, ext:String) throws -> String {
    guard formats.contains(ext) else {throw Failure.invalid}
    let package=try Package(data)
    var text=""
    if ext=="docx" {
      text=try PartReader(package.xml("word/document.xml"), mode:.word).result
    } else {
      let sheet=ext=="xlsx"
      let prefix=sheet ? "xl" : "ppt"
      let manifest=sheet ? "workbook.xml" : "presentation.xml"
      let refs=try PartReader(package.xml(prefix+"/"+manifest),mode:sheet ? .sheets : .slides).references
      let targets=try PartReader(package.xml(prefix+"/_rels/"+manifest+".rels"),mode:.links).targets
      let shared=sheet && package.entries["xl/sharedStrings.xml"] != nil
        ? try PartReader(package.xml("xl/sharedStrings.xml"),mode:.strings).strings : []
      var seen=Set<String>()
      for (i,ref) in refs.enumerated() {
        guard let relative=targets[ref.0] else {throw Failure.invalid}
        let path=relative.hasPrefix("/") ? String(relative.dropFirst()) : prefix+"/"+relative
        let root=sheet ? "xl/worksheets/" : "ppt/slides/"
        guard path.hasPrefix(root),path.hasSuffix(".xml"), !path.dropFirst(root.count).contains("/"),
              seen.insert(path).inserted else {throw Failure.invalid}
        let value=try PartReader(package.xml(path),mode:sheet ? .cells : .slide,shared:shared).result
        if value.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {continue}
        let heading=sheet ? "工作表 "+ref.1 : "第 \(i+1) 张幻灯片"
        text+=heading+"\n"+value+"\n"
        guard text.utf8.count <= 512*1024 else {throw Failure.oversize}
      }
    }
    let result=text.trimmingCharacters(in:.whitespacesAndNewlines)
    guard !result.isEmpty else {throw Failure.invalid}
    return result
  }
}
