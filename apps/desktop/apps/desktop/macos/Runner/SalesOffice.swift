import CryptoKit
import Foundation

/// Both documents are rendered from the same reviewed, inert data. No OOXML,
/// formulas, file paths or relationships can be supplied by a client.
struct SalesOffice {
  typealias Invalid = PersonalAttachment.Failure
  typealias Office = ResearchOffice
  static let excelName = "销售明细汇总.xlsx"
  static let wordName = "销售分析报告.docx"

  struct Figures: Decodable {
    let label: String
    let count: Int
    let positive, refund, net: String
    let change, rate: String?
    var base: [String] { [label, String(count), positive, refund, net] }
  }
  struct Mapping: Decodable {
    let group: String
    let amount, quantity, unit, date, currency: String?
    var method: String {
      let money = amount ?? ((quantity ?? "") + " × " + (unit ?? ""))
      return [group, money, date, currency].compactMap { $0 }.joined(separator: " / ")
    }
  }
  struct Source: Decodable {
    let name, digest, sheet: String
    let hidden_rows, hidden_columns: Int
    let mapping: Mapping
    let totals: Figures
  }
  struct Report: Decodable {
    let version: Int
    let currency: String
    let totals: Figures
    let months, groups: [Figures]
    let sources: [Source]
    let findings: [String]
    let word_only: Bool?
  }

  let report: Report
  let fingerprint: String
  let excel, word: Data
  var directory: String { "Orange-Sales-" + fingerprint.prefix(12) }

  static func hash(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }
  static func safe(_ s: String, _ max: Int) -> Bool {
    !s.isEmpty && s.utf8.count <= max
      && s.unicodeScalars.allSatisfy {
        switch $0.value {
        case 0...31, 127...159, 0x202a...0x202e, 0x2066...0x2069, 0xfffe, 0xffff: return false
        default: return true
        }
      }
  }
  static func amount(_ value: String) throws -> Decimal {
    guard value.utf8.count <= 40,
      value.range(of: #"^-?[0-9]{1,23}\.[0-9]{2,6}$"#, options: .regularExpression) != nil,
      safe(value, 40),
      let n = Decimal(string: value, locale: Locale(identifier: "en_US_POSIX"))
    else { throw Invalid.invalid }
    return n
  }
  static func reconcile(_ lines: [Figures], _ totals: Figures) throws {
    var count = 0
    var positive = Decimal(0)
    var refund = Decimal(0)
    for item in lines {
      let plus = try amount(item.positive)
      let minus = try amount(item.refund)
      guard safe(item.label, 512), (1...16000).contains(item.count),
        plus >= 0, minus >= 0, try amount(item.net) == plus - minus
      else { throw Invalid.invalid }
      count += item.count
      positive += plus
      refund += minus
    }
    guard totals.label == "总计", totals.count == count,
      try amount(totals.positive) == positive, try amount(totals.refund) == refund,
      try amount(totals.net) == positive - refund
    else { throw Invalid.invalid }
  }
  static func validate(_ r: Report) throws {
    guard r.version == 1, r.currency == "USD", (1...16000).contains(r.totals.count),
      (1...8).contains(r.sources.count), (1...2000).contains(r.groups.count),
      r.months.count <= 2000, (1...8).contains(r.findings.count),
      r.findings.allSatisfy({ safe($0, 1200) })
    else { throw Invalid.invalid }
    try reconcile(r.sources.map(\.totals), r.totals)
    try reconcile(r.groups, r.totals)
    if !r.months.isEmpty { try reconcile(r.months, r.totals) }
    var sources = Set<String>()
    for s in r.sources {
      guard safe(s.name, 512), !s.name.contains("/"), !s.name.contains("\\"),
        safe(s.sheet, 128), safe(s.mapping.method, 2600),
        (0...1_048_576).contains(s.hidden_rows), (0...16384).contains(s.hidden_columns),
        (s.mapping.date == nil) == r.months.isEmpty,
        s.digest.utf8.count == 64, s.digest.allSatisfy(\.isHexDigit),
        sources.insert(s.digest + s.sheet).inserted
      else { throw Invalid.invalid }
    }
    var previous: (id: Int, net: Decimal)?
    for m in r.months {
      guard m.label.range(of: #"^[0-9]{4}-(0[1-9]|1[0-2])$"#, options: .regularExpression) != nil,
        let y = Int(m.label.prefix(4)), let index = Int(m.label.suffix(2))
      else { throw Invalid.invalid }
      let current = y * 12 + index
      let net = try amount(m.net)
      if let p = previous, current == p.id + 1 {
        guard let delta = m.change, try amount(delta) == net - p.net else { throw Invalid.invalid }
        if p.net > 0 {
          guard let rate = m.rate, rate.hasSuffix("%"), safe(rate, 48),
            let parsed = Decimal(
              string: String(rate.dropLast()), locale: Locale(identifier: "en_US_POSIX")),
            rate.range(of: #"^-?[0-9]+\.[0-9]{2}%$"#, options: .regularExpression) != nil
          else { throw Invalid.invalid }
          var exact = (net - p.net) * 100 / p.net
          var rounded = Decimal()
          NSDecimalRound(&rounded, &exact, 2, .plain)
          guard parsed == rounded else { throw Invalid.invalid }
        } else if m.rate != nil {
          throw Invalid.invalid
        }
      } else if m.change != nil || m.rate != nil || (previous?.id ?? -1) >= current {
        throw Invalid.invalid
      }
      previous = (current, net)
    }
  }
  init(_ payload: Data, digest: String) throws {
    guard (1...2 * 1024 * 1024).contains(payload.count), SalesOffice.hash(payload) == digest else {
      throw Invalid.invalid
    }
    let r = try JSONDecoder().decode(Report.self, from: payload)
    try SalesOffice.validate(r)
    report = r
    fingerprint = digest
    let pages = SalesOffice.spreadsheets(r, digest)
    let x = try SalesOffice.workbook(pages)
    let book = r.word_only == true ? x : nil
    let w = try SalesOffice.document(r, digest, book)
    guard try OfficeReader.embeddedSales(w) == book else { throw Invalid.invalid }
    // Re-open the actual archives before making them eligible for a write.
    let opened = try OfficeReader.tables(x)
    guard opened.count == pages.count else { throw Invalid.invalid }
    for (page, view) in zip(pages, opened) {
      guard view["sheet"] as? String == page.name, let rows = view["rows"] as? [[String: Any]],
        rows.count == page.rows.count
      else { throw Invalid.invalid }
      for (line, data) in zip(page.rows, rows) {
        guard let cells = data["cells"] as? [String: Any] else { throw Invalid.invalid }
        for (i, item) in line.enumerated() {
          let found = cells[String(i + 1)] as? String
          guard found == item.wire else { throw Invalid.invalid }
        }
      }
    }
    let body = try OfficeReader.extract(w, ext: "docx")
    guard body.contains("销售分析报告"), body.contains(r.totals.net),
      body.contains(digest), r.sources.allSatisfy({ body.contains($0.digest) })
    else { throw Invalid.invalid }
    excel = x
    word = w
  }

  // Return a transient view of the generated report, never raw input rows.
  static func readSummary(_ workbook: Data, report: String) throws -> String {
    let pages = try OfficeReader.tables(workbook)
    func rows(_ sheet: String, columns: Int) throws -> [[String]] {
      guard let page = pages.first(where: { $0["sheet"] as? String == sheet }),
        let records = page["rows"] as? [[String: Any]]
      else { throw Invalid.invalid }
      return try records.map { record in
        guard let cells = record["cells"] as? [String: Any] else { throw Invalid.invalid }
        return try (1...columns).map { col in
          guard let value = cells[String(col)] as? String else { throw Invalid.invalid }
          return value
        }
      }
    }
    let overview = try rows("概览", columns: 2)
    let sources = try rows("数据来源", columns: 8)
    guard overview.count >= 6, overview[1][0] == "销售净额",
      overview.last == ["报告摘要", report], (2...9).contains(sources.count)
    else { throw Invalid.invalid }
    let summary: [String: Any] = [
      "net": overview[1][1], "count": overview[4][1],
      "sources": Array(sources.dropFirst()),
    ]
    return String(decoding: try JSONSerialization.data(withJSONObject: summary), as: UTF8.self)
  }

  // Excel rounds numbers after 15 significant decimal digits. Preserve
  // higher precision amounts as literal text rather than silently rounding.
  private struct Cell {
    let wire: String
    let style: Int
    let numeric: Bool
    init(_ raw: String, _ kind: Int = 0) {
      let digits = raw.filter(\.isNumber).drop(while: { $0 == "0" })
      numeric = [2, 3, 4].contains(kind) && digits.count <= 15
      style = numeric || ![2, 3, 4].contains(kind) ? kind : 0
      if numeric && kind == 4 {
        let n = Decimal(string: String(raw.dropLast()), locale: Locale(identifier: "en_US_POSIX"))!
        wire = NSDecimalNumber(decimal: n / 100).stringValue
      } else {
        wire =
          numeric
          ? raw
          : raw.replacingOccurrences(
            of: "_([xX][0-9a-fA-F]{4}_)", with: "_x005F_$1", options: .regularExpression)
      }
    }
  }
  private struct Page {
    let name: String
    let rows: [[Cell]]
    let widths: [Int]
    let filter: Bool
  }
  private static func spreadsheets(_ r: Report, _ digest: String) -> [Page] {
    func header(_ labels: [String]) -> [Cell] { labels.map { Cell($0, 1) } }
    func figures(_ v: Figures) -> [Cell] {
      [
        Cell(v.label), Cell(String(v.count), 2), Cell(v.positive, 3), Cell(v.refund, 3),
        Cell(v.net, 3),
      ]
    }
    let top = r.totals
    var summary = [
      [Cell("销售分析报告", 1), Cell("USD  /  Orange Agent", 1)],
      [Cell("销售净额", 5), Cell(top.net, 3)], [Cell("正向销售"), Cell(top.positive, 3)],
      [Cell("退货及冲减"), Cell(top.refund, 3)], [Cell("有效记录"), Cell(String(top.count), 2)],
    ]
    for (index, fact) in r.findings.enumerated() {
      summary.append([Cell("观察 \(index+1)", 5), Cell(fact)])
    }
    summary.append([Cell("计算口径"), Cell("负金额计入冲减。只比较相邻月份，上月净额非正时不计算百分比。")])
    summary.append([Cell("精度"), Cell("金额按微美元计算，超过 Excel 可靠数字精度时保留为文本。")])
    summary.append([Cell("报告摘要"), Cell(digest)])
    var pages = [Page(name: "概览", rows: summary, widths: [19, 67], filter: false)]
    if !r.months.isEmpty {
      var monthly = [header(["月份", "记录数", "正向销售", "退货及冲减", "净额", "净额变动", "环比"])]
      for v in r.months {
        monthly.append(
          figures(v) + [
            v.change.map { Cell($0, 3) } ?? Cell("—"), v.rate.map { Cell($0, 4) } ?? Cell("—"),
          ])
      }
      pages.append(
        Page(name: "月度趋势", rows: monthly, widths: [18, 12, 24, 24, 24, 24, 17], filter: true))
    }
    let groups = [header(["分组", "记录数", "正向销售", "退货及冲减", "净额"])] + r.groups.map(figures)
    pages.append(Page(name: "分组排名", rows: groups, widths: [36, 12, 24, 24, 24], filter: true))
    var sources = [header(["文件", "工作表", "记录数", "净额", "所选字段", "隐藏行", "隐藏列", "源文件 SHA-256"])]
    for item in r.sources {
      sources.append([
        Cell(item.name), Cell(item.sheet), Cell(String(item.totals.count), 2),
        Cell(item.totals.net, 3), Cell(item.mapping.method), Cell(String(item.hidden_rows), 2),
        Cell(String(item.hidden_columns), 2), Cell(item.digest),
      ])
    }
    pages.append(
      Page(name: "数据来源", rows: sources, widths: [32, 24, 12, 24, 58, 12, 12, 70], filter: true))
    return pages
  }
  private static func workbook(_ pages: [Page]) throws -> Data {
    let ns = Office.ns + "/spreadsheetml/2006/main"
    let main = "xl/workbook.xml"
    let styles = "xl/styles.xml"
    var types = [main: "spreadsheetml.sheet.main", styles: "spreadsheetml.styles"]
    var files = [String: String]()
    var sheets = ""
    var relations = [(String, String)]()
    let fonts = [("142E42", false), ("FFFFFF", true), ("98421C", true), ("006D5D", true)].map {
      color, bold in
      #"<font>\#(bold ? "<b/>" : "")<sz val="11"/><color rgb="FF\#(color)"/><name val="Arial"/></font>"#
    }.joined()
    let fills = ["19364B", "FFF2DF"].map {
      #"<fill><patternFill patternType="solid"><fgColor rgb="FF\#($0)"/><bgColor indexed="64"/></patternFill></fill>"#
    }.joined()
    let formats = [
      (0, 0, 0), (1, 2, 0), (0, 0, 1), (0, 0, 164), (0, 0, 10), (2, 3, 0), (3, 0, 164), (0, 0, 164),
      (0, 0, 1),
    ].enumerated().map {
      id, parts in
      let (font, fill, num) = parts
      let alignment = id >= 6 ? #"horizontal="left" "# : ""
      return
        #"<xf numFmtId="\#(num)" fontId="\#(font)" fillId="\#(fill)" borderId="0" xfId="0" applyAlignment="1" applyFont="1" applyFill="1" applyNumberFormat="1"><alignment \#(alignment)vertical="center" wrapText="1"/></xf>"#
    }.joined()
    files[styles] =
      ##"<styleSheet xmlns="\##(ns)"><numFmts count="1"><numFmt numFmtId="164" formatCode="#,##0.00####;[Red](#,##0.00####);0.00"/></numFmts><fonts count="4">\##(fonts)</fonts><fills count="4"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill>\##(fills)</fills><borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders><cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs><cellXfs count="9">\##(formats)</cellXfs><cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles></styleSheet>"##
    for (index, page) in pages.enumerated() {
      let n = index + 1
      let part = "worksheets/sheet\(index+1).xml"
      types["xl/" + part] = "spreadsheetml.worksheet"
      relations.append(("worksheet", part))
      sheets += #"<sheet name="\#(page.name)" sheetId="\#(n)" r:id="rId\#(n)"/>"#
      var lines = ""
      var columns = ""
      for (k, width) in page.widths.enumerated() {
        columns += #"<col min="\#(k+1)" max="\#(k+1)" width="\#(width)" customWidth="1"/>"#
      }
      let letters = Array("ABCDEFGH")
      for (i, row) in page.rows.enumerated() {
        var line = ""
        var height = i == 0 ? 30 : index == 0 ? 34 : page.name == "数据来源" ? 42 : 24
        for (k, cell) in row.enumerated() {
          let ref = "\(letters[k])\(i+1)"
          if cell.numeric {
            let style = index == 0 ? (i == 1 ? 6 : cell.style == 2 ? 8 : 7) : cell.style
            line += #"<c r="\#(ref)" s="\#(style)" t="n"><v>\#(cell.wire)</v></c>"#
          } else {
            let cols = cell.wire.unicodeScalars.reduce(0) { $0 + ($1.isASCII ? 1 : 2) }
            let lines = 1 + cols / max(1, page.widths[k] - 2)
            height = max(height, min(400, lines * 17 + 6))
            line +=
              #"<c r="\#(ref)" s="\#(cell.style)" t="inlineStr"><is><t xml:space="preserve">\#(Office.escape(cell.wire))</t></is></c>"#
          }
        }
        lines += #"<row r="\#(i+1)" ht="\#(height)" customHeight="1">\#(line)</row>"#
      }
      let range = "A1:\(letters[page.widths.count-1])\(page.rows.count)"
      let filter = page.filter ? #"<autoFilter ref="\#(range)"/>"# : ""
      let bars =
        page.name == "月度趋势" || page.name == "分组排名"
        ? #"<conditionalFormatting sqref="E2:E\#(page.rows.count)"><cfRule type="dataBar" priority="1"><dataBar showValue="1"><cfvo type="min"/><cfvo type="max"/><color rgb="FF8BCAC3"/></dataBar></cfRule></conditionalFormatting>"#
        : ""
      files["xl/" + part] =
        #"<worksheet xmlns="\#(ns)"><dimension ref="\#(range)"/><sheetViews><sheetView workbookViewId="0" showGridLines="0"><pane ySplit="1" topLeftCell="A2" activePane="bottomLeft" state="frozen"/></sheetView></sheetViews><cols>\#(columns)</cols><sheetData>\#(lines)</sheetData>\#(filter)\#(bars)<pageSetup orientation="landscape" fitToWidth="1" fitToHeight="0"/></worksheet>"#
    }
    relations.append(("styles", "styles.xml"))
    files[main] =
      #"<workbook xmlns="\#(ns)" xmlns:r="\#(Office.rel)"><bookViews><workbookView/></bookViews><sheets>\#(sheets)</sheets></workbook>"#
    files["xl/_rels/workbook.xml.rels"] = Office.links(relations)
    return try Office.package(main, types, files)
  }


  /// Literal caches are calculated from the same USD values as the table.
  /// Formula references, when used, are generated exclusively from fixed
  /// worksheet names and bounded integer row numbers.
  private static func chart(_ r: Report) -> (inline: String, xml: String) {
    let monthly = !r.months.isEmpty
    let rows = monthly ? Array(r.months.suffix(12)) : Array(r.groups.prefix(10))
    let name = monthly ? "月度趋势" : "分组排名"
    let start = monthly ? r.months.count - rows.count + 2 : 2
    let embedded = r.word_only == true
    let drawing = Office.ns + "/drawingml/2006"
    let word = Office.ns + "/drawingml/2006/wordprocessingDrawing"
    let chartNS = drawing + "/chart"
    let box = #"""
      <w:p><w:pPr><w:jc w:val="center"/></w:pPr><w:r><w:drawing>
      <wp:inline xmlns:wp="\#(word)" distT="0" distB="0" distL="0" distR="0">
      <wp:extent cx="5760000" cy="2800000"/><wp:docPr id="1" name="销售净额" descr="\#(name) · 净额（美元），数据见下表"/>
      <a:graphic xmlns:a="\#(drawing)/main"><a:graphicData uri="\#(chartNS)">
      <c:chart xmlns:c="\#(chartNS)" xmlns:r="\#(Office.rel)" r:id="rId1"/>
      </a:graphicData></a:graphic></wp:inline></w:drawing></w:r></w:p>
      """#
    func series(_ column: String, _ kind: String, _ values: [String]) -> String {
      let format = kind == "num" ? "<c:formatCode>#,##0.00####</c:formatCode>" : ""
      let points = values.enumerated().map { i, v in
        #"<c:pt idx="\#(i)"><c:v>\#(Office.escape(v))</c:v></c:pt>"#
      }.joined()
      let data = format + #"<c:ptCount val="\#(values.count)"/>"# + points
      if !embedded { return "<c:\(kind)Lit>\(data)</c:\(kind)Lit>" }
      let range = "'\(name)'!$\(column)$\(start):$\(column)$\(start + rows.count - 1)"
      return "<c:\(kind)Ref><c:f>\(range)</c:f><c:\(kind)Cache>\(data)</c:\(kind)Cache></c:\(kind)Ref>"
    }
    let categories = series("A", "str", rows.map(\.label))
    let values = series("E", "num", rows.map(\.net))
    let book = embedded ? #"<c:externalData r:id="rId1"><c:autoUpdate val="0"/></c:externalData>"# : ""
    let xml = #"""
      <c:chartSpace xmlns:c="\#(chartNS)" xmlns:r="\#(Office.rel)" xmlns:a="\#(drawing)/main">
      <c:chart><c:autoTitleDeleted val="1"/><c:plotArea><c:layout/>
      <c:barChart><c:barDir val="col"/><c:grouping val="clustered"/><c:varyColors val="0"/>
      <c:ser><c:idx val="0"/><c:order val="0"/><c:tx><c:v>净额（美元）</c:v></c:tx>
      <c:spPr><a:solidFill><a:srgbClr val="087463"/></a:solidFill></c:spPr><c:invertIfNegative val="0"/>
      <c:cat>\#(categories)</c:cat><c:val>\#(values)</c:val></c:ser><c:gapWidth val="60"/>
      <c:axId val="100"/><c:axId val="200"/></c:barChart>
      <c:catAx><c:axId val="100"/><c:scaling><c:orientation val="minMax"/></c:scaling>
      <c:delete val="0"/><c:axPos val="b"/><c:tickLblPos val="low"/><c:crossAx val="200"/>
      <c:crosses val="autoZero"/><c:auto val="1"/><c:lblAlgn val="ctr"/></c:catAx>
      <c:valAx><c:axId val="200"/><c:scaling><c:orientation val="minMax"/></c:scaling>
      <c:delete val="0"/><c:axPos val="l"/><c:majorGridlines/><c:numFmt formatCode="#,##0.00####" sourceLinked="0"/>
      <c:crossAx val="100"/><c:crosses val="autoZero"/><c:crossBetween val="between"/></c:valAx>
      </c:plotArea><c:plotVisOnly val="1"/></c:chart>\#(book)</c:chartSpace>
      """#
    return (box, xml)
  }

  private static func document(_ r: Report, _ digest: String, _ workbook: Data?) throws -> Data {
    let ns = Office.ns + "/wordprocessingml/2006/main"
    let main = "word/document.xml"
    func paragraph(
      _ text: String, _ size: Int = 21, _ color: String = "19364B", bold: Bool = false,
      right: Bool = false, keep: Bool = false, space: Int = 100
    ) -> String {
      let weight = bold ? "<w:b/>" : ""
      let together = keep ? "<w:keepNext/>" : ""
      let align = right ? "right" : "left"
      return
        #"<w:p><w:pPr>\#(together)<w:spacing w:after="\#(space)" w:line="290" w:lineRule="auto"/><w:jc w:val="\#(align)"/></w:pPr><w:r><w:rPr><w:rFonts w:ascii="Arial" w:hAnsi="Arial" w:eastAsia="PingFang SC"/>\#(weight)<w:color w:val="\#(color)"/><w:sz w:val="\#(size)"/></w:rPr><w:t xml:space="preserve">\#(Office.escape(text))</w:t></w:r></w:p>"#
    }
    func title(_ text: String) -> String {
      paragraph(text, 27, "A74515", bold: true, keep: true, space: 120)
    }
    func table(_ headers: [String], _ rows: [[String]], _ widths: [Int]) -> String {
      var grid = ""
      var body = ""
      for width in widths { grid += #"<w:gridCol w:w="\#(width)"/>"# }
      for (i, row) in ([headers] + rows).enumerated() {
        let header = i == 0
        let bgcolor = header ? "19364B" : (i % 2 == 0 ? "EEF4F6" : "F8FAFB")
        var cells = ""
        for (k, field) in row.enumerated() {
          // Some compact readers lay out only the text and ignore the
          // OOXML grid. Keep a minimum space around the header labels.
          let space = String(
            repeating: "\u{2002}", count: max(1, (widths[k] / 120 - field.count * 2 - 2) / 2))
          let style = paragraph(
            header ? space + field + space : field, header ? 19 : 20, header ? "FFFFFF" : "19364B",
            bold: header || k == row.count - 1, right: k > 0, space: 52)
          cells +=
            #"<w:tc><w:tcPr><w:tcW w:w="\#(widths[k]*5000/9900)" w:type="pct"/><w:shd w:val="clear" w:fill="\#(bgcolor)"/></w:tcPr>\#(style)</w:tc>"#
        }
        body +=
          "<w:tr><w:trPr><w:cantSplit/>" + (header ? "<w:tblHeader/>" : "") + "</w:trPr>" + cells
          + "</w:tr>"
      }
      return
        #"<w:tbl><w:tblPr><w:tblW w:w="5000" w:type="pct"/><w:tblBorders><w:insideV w:val="single" w:sz="12" w:color="FFFFFF"/></w:tblBorders><w:tblLayout w:type="fixed"/><w:tblCellMar><w:top w:w="65" w:type="dxa"/><w:left w:w="90" w:type="dxa"/><w:bottom w:w="65" w:type="dxa"/><w:right w:w="90" w:type="dxa"/></w:tblCellMar></w:tblPr><w:tblGrid>\#(grid)</w:tblGrid>\#(body)</w:tbl>"#
    }
    var text = paragraph(
      "ORANGE AGENT     /     SALES     /     USD", 18, "A74515", bold: true, keep: true)
    text += paragraph("销售分析报告", 44, "19364B", bold: true, keep: true)
    let period = r.months.isEmpty ? "未指定日期列" : "\(r.months.first!.label) 至 \(r.months.last!.label)"
    text += paragraph(
      "\(period)    ·    \(r.sources.count) 份数据    ·    \(r.totals.count) 条记录", 20, "546979")
    text += paragraph("销售净额    $" + r.totals.net, 36, "087463", bold: true)
    text += paragraph(
      "正向销售  $" + r.totals.positive + "     退货及冲减  $" + r.totals.refund, 22, space: 190)
    text += title("主要发现")
    for fact in r.findings { text += paragraph(fact) }
    let graphic = chart(r)
    text += title(r.months.isEmpty ? "分组净额 · 美元" : "月度净额 · 美元")
    text += graphic.inline
    if !r.months.isEmpty {
      text += title(r.months.count > 12 ? "最近 12 个有记录的月份" : "月度趋势")
      let rows = r.months.suffix(12).map {
        [$0.label, String($0.count), $0.net, $0.change ?? "—", $0.rate ?? "—"]
      }
      text += table(["月份", "记录数", "净额", "净额变动", "环比"], rows, [1500, 1170, 2650, 2640, 1940])
      text += paragraph("只比较相邻月份。上月净额小于或等于零时，环比不适用。", 18, "546979")
    }
    text += title(r.groups.count > 10 ? "净额排名前 10 的分组" : "分组表现")
    text += table(
      ["分组", "记录数", "正向销售", "退货及冲减", "净额"], r.groups.prefix(10).map(\.base),
      [2670, 1030, 2060, 2040, 2100])
    text += paragraph((workbook == nil ? "全部分组和月份见配套 Excel 工作簿。" : "核算数据已嵌入图表。") + "负金额按冲减计，金额保留至微美元。", 18, "546979", space: 160)
    text += title("数据来源")
    for source in r.sources {
      text += paragraph(
        "\(source.name)  /  \(source.sheet)    ·    \(source.totals.count) 条    ·    $\(source.totals.net)",
        20, bold: true, keep: true)
      text += paragraph("计算列    " + source.mapping.method, 18, "546979", keep: true)
      if source.hidden_rows + source.hidden_columns > 0 {
        text += paragraph(
          "未纳入隐藏行 \(source.hidden_rows) 和隐藏列 \(source.hidden_columns)。", 18, "A74515")
      }
      text += paragraph("SHA-256    " + source.digest, 15, "546979")
    }
    text += paragraph("报告摘要    " + digest, 15, "546979")
    let footer =
      #"<w:sectPr><w:pgSz w:w="11906" w:h="16838"/><w:pgMar w:top="1000" w:right="1000" w:bottom="1000" w:left="1000"/></w:sectPr>"#
    let chartPath = "word/charts/chart1.xml"
    var parts = [
      main: #"<w:document xmlns:w="\#(ns)"><w:body>\#(text)\#(footer)</w:body></w:document>"#,
      "word/_rels/document.xml.rels": Office.links([("chart", "charts/chart1.xml")]),
      chartPath: graphic.xml,
    ]
    if workbook != nil {
      parts["word/charts/_rels/chart1.xml.rels"] = Office.links([("package","../embeddings/Sales.xlsx")])
    }
    return try Office.package(main, [main: "wordprocessingml.document.main", chartPath: "drawingml.chart"],
                              parts, workbook: workbook)
  }
}
