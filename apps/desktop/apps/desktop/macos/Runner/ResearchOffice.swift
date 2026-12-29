import Foundation
import CoreText
import CoreGraphics
import CryptoKit
import zlib

/// Only structured plain text from the reviewed report is accepted. Never
/// interpret caller-provided bytes as Office parts, filenames, URLs or PDF.
enum ResearchOffice {
  static let formats = ["docx", "xlsx", "pptx", "pdf"]
  static let finalFormats = ["txt", "docx", "pdf"]
  static let labels = ["资料", "来源", "SHA-256", "问题", "分析结果（待核实）", "原文依据"]
  typealias Invalid = PersonalAttachment.Failure

  // The picker binds both the format and this plain-text payload. Even text
  // that looks like a report, Office XML or a link is only document content.
  static func saveFinal(_ payload: Data, to url: URL, ext: String, digest: String, outline: Bool = false) throws {
    guard finalFormats.contains(ext), (1...16384).contains(payload.count),
          SHA256.hash(data: payload).map({ String(format: "%02x", $0) }).joined() == digest,
          let text = String(data: payload, encoding: .utf8),
          !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          text.unicodeScalars.allSatisfy({ scalar in
            switch scalar.value {
            case 9, 10, 13: return true
            case 0...31, 127...159, 0x202a...0x202e, 0x2066...0x2069, 0xfffe, 0xffff: return false
            default: return true
            }
          }) else { throw Invalid.invalid }
    let plain = text.replacingOccurrences(of: "\r\n", with: "\n")
    let lines = outline ? plain.components(separatedBy: "\n").map { line -> (String, Bool) in
      if line.hasPrefix("# "), line.utf16.count <= 142 {
        let title = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
        if !title.isEmpty { return (title, true) }
      }
      return (line, false)
    } : [(plain, false)]
    guard lines.count <= 1200, lines.filter({ $0.1 }).count <= 40 else { throw Invalid.oversize }
    let data: Data
    switch ext {
    case "txt": data = payload
    case "docx": data = try word(lines)
    case "pdf": data = try pdf(lines)
    default: throw Invalid.invalid
    }
    guard (1...8*1024*1024).contains(data.count) else { throw Invalid.oversize }
    try PersonalAttachment.writeFresh(data, to: url, ext: ext)
  }

  static func save(_ payload: Data, to url: URL, ext: String, digest: String) throws {
    guard formats.contains(ext), payload.count <= 192 * 1024,
          SHA256.hash(data: payload).map({ String(format: "%02x", $0) }).joined() == digest
    else { throw Invalid.invalid }
    let rows = try JSONDecoder().decode([[String]].self, from: payload)
    guard (1...12).contains(rows.count), rows.allSatisfy({ row in
      row.count == labels.count && !row[0].isEmpty && !row[5].isEmpty &&
        row[2].range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil &&
        row.allSatisfy { field in
          field.utf16.count <= 32000 && field.unicodeScalars.allSatisfy { scalar in
            let n = scalar.value
            return n == 9 || n == 10 || n == 13 ||
              (n >= 32 && n != 0xfffe && n != 0xffff && !(0x202a...0x202e).contains(n)
                && !(0x2066...0x2069).contains(n))
          }
        }
    }), rows.joined().reduce(0, { $0 + $1.utf8.count }) <= 65536 else { throw Invalid.invalid }
    let data: Data
    switch ext {
    case "pdf": data = try pdf(paragraphs(rows))
    case "docx": data = try word(paragraphs(rows))
    case "xlsx": data = try workbook(rows)
    case "pptx": data = try presentation(rows)
    default: throw Invalid.invalid
    }
    guard (1...8*1024*1024).contains(data.count) else { throw Invalid.oversize }
    try PersonalAttachment.writeFresh(data, to: url, ext: ext)
  }

  private static func paragraphs(_ rows: [[String]]) -> [(String,Bool)] {
    var lines = [("资料研究报告", true)]
    for (i,row) in rows.enumerated() {
      lines.append(("资料 \(i+1) · \(row[0])", true))
      for j in 1..<row.count where !row[j].isEmpty {
        lines.append((labels[j] + "　" + row[j], false))
      }
    }
    return lines
  }

  private static func pdf(_ lines: [(String,Bool)]) throws -> Data {
    var bounds = CGRect(x: 0, y: 0, width: 595, height: 842)
    let data = NSMutableData()
    guard let consumer = CGDataConsumer(data: data as CFMutableData),
          let canvas = CGContext(consumer: consumer, mediaBox: &bounds, nil) else { throw Invalid.invalid }
    let body = NSMutableAttributedString(string: "")
    for (line, heading) in lines {
      let font = CTFontCreateWithName((heading ? "PingFangSC-Semibold" : "PingFangSC-Regular") as CFString, heading ? 17 : 11, nil)
      let color = heading ? CGColor(red: 0.64, green: 0.24, blue: 0.04, alpha: 1) : CGColor(gray: 0.12, alpha: 1)
      body.append(NSAttributedString(string:line + "\n\n", attributes: [
        NSAttributedString.Key(kCTFontAttributeName as String):font,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String):color
      ]))
    }
    let layout = CTFramesetterCreateWithAttributedString(body)
    let path = CGPath(rect: bounds.insetBy(dx: 42,dy: 52), transform: nil)
    var offset = 0
    for number in 1...80 where offset < body.length {
      let frame = CTFramesetterCreateFrame(layout, CFRange(location: offset,length: 0), path, nil)
      let range = CTFrameGetVisibleStringRange(frame)
      guard range.location == offset, range.length > 0 else { throw Invalid.invalid }
      canvas.beginPDFPage(nil)
      canvas.saveGState()
      CTFrameDraw(frame, canvas)
      canvas.restoreGState()
      canvas.textPosition = CGPoint(x: 42,y: 23)
      CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string:"Orange Agent     /     \(number)")),canvas)
      canvas.endPDFPage()
      offset += range.length
    }
    canvas.closePDF()
    guard offset == body.length else { throw Invalid.oversize }
    return data as Data
  }

  static func escape(_ s: String) -> String {
    s.replacingOccurrences(of:"&",with:"&amp;").replacingOccurrences(of:"<",with:"&lt;").replacingOccurrences(of:">",with:"&gt;")
  }
  static let ns = "http://schemas.openxmlformats.org"
  static let rel = ns + "/officeDocument/2006/relationships"
  private static let mime = "application/vnd.openxmlformats-officedocument."
  static func links(_ targets: [(String,String)]) -> String {
    let content = targets.enumerated().map { i, item in
      #"<Relationship Id="rId\#(i+1)" Type="\#(rel)/\#(item.0)" Target="\#(item.1)"/>"#
    }.joined()
    return #"<Relationships xmlns="\#(ns)/package/2006/relationships">\#(content)</Relationships>"#
  }
  static func package(_ root: String, _ types: [String:String], _ parts: [String:String]) throws -> Data {
    var files = parts
    files["_rels/.rels"] = links([("officeDocument", root)])
    let overrides = types.keys.sorted().map {
      #"<Override PartName="/\#($0)" ContentType="\#(mime)\#(types[$0]!)+xml"/>"#
    }.joined()
    files["[Content_Types].xml"] = #"<Types xmlns="\#(ns)/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/>\#(overrides)</Types>"#
    return try archive(files)
  }

  // Fixed-name, stored ZIP32 records, no directory entries or extra fields.
  private static func archive(_ files: [String:String]) throws -> Data {
    var bytes = Data(), directory = Data()
    func little<T:FixedWidthInteger>(_ n:T) -> Data { withUnsafeBytes(of:n.littleEndian) { Data($0) } }
    func short(_ n:Int) -> Data { little(UInt16(n)) }
    func word(_ n:Int) -> Data { little(UInt32(n)) }
    for name in files.keys.sorted() {
      let key = Data(name.utf8)
      let content = Data(files[name]!.utf8)
      guard bytes.count + content.count < 8*1024*1024, key.count < 128 else { throw Invalid.oversize }
      let checksum = content.withUnsafeBytes { buf in
        crc32(0,buf.bindMemory(to:UInt8.self).baseAddress,UInt32(buf.count))
      }
      var common = Data()
      for value in [20,0,0,0,33] { common.append(short(value)) }
      common.append(little(UInt32(checksum)))
      common.append(word(content.count))
      common.append(word(content.count))
      common.append(short(key.count))
      common.append(short(0))
      directory.append(word(0x02014b50))
      directory.append(short(20))
      directory.append(common)
      directory.append(Data(repeating:0,count:10))
      directory.append(word(bytes.count))
      directory.append(key)
      bytes.append(word(0x04034b50))
      bytes.append(common)
      bytes.append(key)
      bytes.append(content)
    }
    let start = bytes.count
    bytes.append(directory)
    bytes.append(word(0x06054b50))
    bytes.append(word(0))
    bytes.append(short(files.count))
    bytes.append(short(files.count))
    bytes.append(word(directory.count))
    bytes.append(word(start))
    bytes.append(short(0))
    return bytes
  }

  private static func word(_ lines: [(String,Bool)]) throws -> Data {
    let main = "word/document.xml"
    // Static contents, no executable fields, external relationships or macros.
    let headings = lines.filter { $0.1 }.map { $0.0 }
    var entries = lines
    if headings.count >= 2 {
      let contents = [("目录", false)] + headings.enumerated().map { i, title in
        ("\(i+1)　\(title)", false)
      }
      entries.insert(contentsOf: contents, at: 0)
    }
    let text = entries.map { line, heading in
      let outline = heading ? #"<w:outlineLvl w:val="0"/>"# : ""
      let prop = heading ? #"<w:rPr><w:b/><w:color w:val="A34415"/><w:sz w:val="32"/></w:rPr>"# : ""
      let value = line.components(separatedBy:.newlines).map { #"<w:t xml:space="preserve">\#(escape($0))</w:t>"# }.joined(separator:"<w:br/>")
      return #"<w:p><w:pPr><w:spacing w:after="140"/>\#(outline)</w:pPr><w:r>\#(prop)\#(value)</w:r></w:p>"#
    }.joined()
    return try package(main,[main:"wordprocessingml.document.main"],[main:
      #"<w:document xmlns:w="\#(ns)/wordprocessingml/2006/main"><w:body>\#(text)<w:sectPr><w:pgSz w:w="11906" w:h="16838"/></w:sectPr></w:body></w:document>"#])
  }

  private static func workbook(_ rows: [[String]]) throws -> Data {
    let main = "xl/workbook.xml", sheet = "xl/worksheets/sheet1.xml"
    let xmlns = ns + "/spreadsheetml/2006/main"
    let lines = ([labels]+rows).enumerated().map { i, row in
      let cells = zip(["A","B","C","D","E","F"],row).map { column, raw in
        let value = raw.replacingOccurrences(of:"_([xX][0-9a-fA-F]{4}_)",with:"_x005F_$1",options:.regularExpression)
        return #"<c r="\#(column)\#(i+1)" t="inlineStr"><is><t xml:space="preserve">\#(escape(value))</t></is></c>"#
      }.joined()
      return #"<row r="\#(i+1)">\#(cells)</row>"#
    }.joined()
    return try package(main,[main:"spreadsheetml.sheet.main",sheet:"spreadsheetml.worksheet"],[
      main: #"<workbook xmlns="\#(xmlns)" xmlns:r="\#(rel)"><sheets><sheet name="研究摘录" sheetId="1" r:id="rId1"/></sheets></workbook>"#,
      "xl/_rels/workbook.xml.rels":links([("worksheet","worksheets/sheet1.xml")]),
      sheet: #"<worksheet xmlns="\#(xmlns)"><cols><col min="1" max="4" width="30" customWidth="1"/><col min="5" max="6" width="70" customWidth="1"/></cols><sheetData>\#(lines)</sheetData></worksheet>"#])
  }

  private static func presentation(_ rows: [[String]]) throws -> Data {
    let p = ns + "/presentationml/2006/main", a = ns + "/drawingml/2006/main"
    let attrs = #"xmlns:p="\#(p)" xmlns:a="\#(a)" xmlns:r="\#(rel)""#
    let main = "ppt/presentation.xml", master = "ppt/slideMasters/slideMaster1.xml"
    let layout = "ppt/slideLayouts/slideLayout1.xml", theme = "ppt/theme/theme1.xml"
    var types = [main:"presentationml.presentation.main",master:"presentationml.slideMaster",
                 layout:"presentationml.slideLayout",theme:"theme"]
    let base = #"<p:nvGrpSpPr><p:cNvPr id="1" name=""/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr><p:grpSpPr/>"#
    let empty = "<p:cSld><p:spTree>\(base)</p:spTree></p:cSld>"
    var files = [String:String]()
    files[layout] = #"<p:sldLayout \#(attrs) type="blank" preserve="1">\#(empty)</p:sldLayout>"#
    files[master] = #"<p:sldMaster \#(attrs)>\#(empty)<p:clrMap bg1="lt1" tx1="dk1" bg2="lt2" tx2="dk2" accent1="accent1" accent2="accent2" accent3="accent3" accent4="accent4" accent5="accent5" accent6="accent6" hlink="hlink" folHlink="folHlink"/><p:sldLayoutIdLst><p:sldLayoutId id="2147483649" r:id="rId1"/></p:sldLayoutIdLst></p:sldMaster>"#
    files["ppt/slideMasters/_rels/slideMaster1.xml.rels"] = links([("slideLayout","../slideLayouts/slideLayout1.xml"),("theme","../theme/theme1.xml")])
    files["ppt/slideLayouts/_rels/slideLayout1.xml.rels"] = links([("slideMaster","../slideMasters/slideMaster1.xml")])
    let palette = zip(["dk1","lt1","dk2","lt2","accent1","accent2","accent3","accent4","accent5","accent6","hlink","folHlink"],
                      ["222222","FFFFFF","314058","FFF8F0","CB5400","087673","4C6D94","C09033","858585","85439D","1455A3","664485"]).map { tag,hex in
      #"<a:\#(tag)><a:srgbClr val="\#(hex)"/></a:\#(tag)>"#
    }.joined()
    let fonts = ["majorFont","minorFont"].map { #"<a:\#($0)><a:latin typeface="Arial"/><a:ea typeface="PingFang SC"/><a:cs typeface="Arial"/></a:\#($0)>"# }.joined()
    let fill = #"<a:solidFill><a:schemeClr val="phClr"/></a:solidFill>"#
    let fills = String(repeating:fill,count:3), strokes = String(repeating:"<a:ln>\(fill)</a:ln>",count:3)
    let effects = String(repeating:"<a:effectStyle><a:effectLst/></a:effectStyle>",count:3)
    files[theme] = #"<a:theme xmlns:a="\#(a)" name="Orange"><a:themeElements><a:clrScheme name="Orange">\#(palette)</a:clrScheme><a:fontScheme name="Orange">\#(fonts)</a:fontScheme><a:fmtScheme name="Orange"><a:fillStyleLst>\#(fills)</a:fillStyleLst><a:lnStyleLst>\#(strokes)</a:lnStyleLst><a:effectStyleLst>\#(effects)</a:effectStyleLst><a:bgFillStyleLst>\#(fills)</a:bgFillStyleLst></a:fmtScheme></a:themeElements></a:theme>"#
    var refs = [("slideMaster","slideMasters/slideMaster1.xml")]
    var list = ""
    func shape(_ id:Int,_ text:String,_ y:Int,_ height:Int,_ size:Int,_ color:String) -> String {
      let paras = text.components(separatedBy:.newlines).map {
        #"<a:p><a:r><a:rPr lang="zh-CN" sz="\#(size)"><a:solidFill><a:srgbClr val="\#(color)"/></a:solidFill></a:rPr><a:t>\#(escape($0))</a:t></a:r></a:p>"#
      }.joined()
      return #"<p:sp><p:nvSpPr><p:cNvPr id="\#(id)" name="Text \#(id)"/><p:cNvSpPr txBox="1"/><p:nvPr/></p:nvSpPr><p:spPr><a:xfrm><a:off x="610000" y="\#(y)"/><a:ext cx="10970000" cy="\#(height)"/></a:xfrm><a:prstGeom prst="rect"><a:avLst/></a:prstGeom><a:noFill/></p:spPr><p:txBody><a:bodyPr><a:normAutofit/></a:bodyPr><a:lstStyle/>\#(paras)</p:txBody></p:sp>"#
    }
    for (index,row) in rows.enumerated() {
      let body = labels.indices.filter { !row[$0].isEmpty }.map { labels[$0]+"　"+row[$0] }.joined(separator:"\n")
      var chunk = "", lines = 0, column = 0
      func emit() throws {
        let number = refs.count
        guard number <= 160 else { throw Invalid.oversize }
        let path = "slides/slide\(number).xml"
        refs.append(("slide",path))
        list += #"<p:sldId id="\#(255+number)" r:id="rId\#(number+1)"/>"#
        let title = shape(2,"资料 \(index+1)   /   \(row[0].prefix(21))   ·   \(number)",390000,820000,2300,"A34415")
        let content = shape(3,chunk,1350000,5100000,1600,"263448")
        types["ppt/"+path] = "presentationml.slide"
        files["ppt/"+path] = #"<p:sld \#(attrs)><p:cSld><p:spTree>\#(base)\#(title)\#(content)</p:spTree></p:cSld></p:sld>"#
        files["ppt/slides/_rels/slide\(number).xml.rels"] = links([("slideLayout","../slideLayouts/slideLayout1.xml")])
        chunk = ""
        lines = 0
        column = 0
      }
      for c in body {
        if column >= 46 || c.isNewline { lines += 1; column = 0 }
        if lines >= 13 { try emit() }
        chunk.append(c)
        if !c.isNewline { column += 1 }
      }
      if !chunk.isEmpty { try emit() }
    }
    files[main] = #"<p:presentation \#(attrs)><p:sldMasterIdLst><p:sldMasterId id="2147483648" r:id="rId1"/></p:sldMasterIdLst><p:sldIdLst>\#(list)</p:sldIdLst><p:sldSz cx="12192000" cy="6858000"/><p:notesSz cx="6858000" cy="9144000"/></p:presentation>"#
    files["ppt/_rels/presentation.xml.rels"] = links(refs)
    return try package(main,types,files)
  }
}
