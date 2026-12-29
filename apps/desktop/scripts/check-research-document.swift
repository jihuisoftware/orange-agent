import Foundation
import CryptoKit
import CoreGraphics
import CoreText

@main
enum DocumentChecks {
  static func main() throws {
    let fm = FileManager.default
    let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: folder) }
    let pdf = folder.appendingPathComponent("sample.pdf")
    var rect = CGRect(x: 0, y: 0, width: 300, height: 140)
    guard let context = CGContext(pdf as CFURL, mediaBox: &rect, nil) else { fatalError("fixture PDF") }
    for page in 1...2 {
      context.beginPDFPage(nil)
      let value = NSAttributedString(string: "Orange report page \(page)")
      context.textPosition = CGPoint(x: 10, y: 30)
      CTLineDraw(CTLineCreateWithAttributedString(value), context)
      context.endPDFPage()
    }
    context.closePDF()
    let (text, hash) = try PersonalAttachment.documentText(pdf)
    precondition(text.contains("Orange report page 1") && text.contains("Orange report page 2"))
    precondition(text.contains("第 2 页") && hash.count == 64)
    let file = folder.appendingPathComponent("sample.md")
    try Data("# 个人任务".utf8).write(to: file)
    let (content, _) = try PersonalAttachment.documentText(file)
    precondition(content == "# 个人任务")
    let index = try PersonalAttachment.fileIndex([file,pdf])
    precondition(index.count == 2 && index[1]["sha256"] == hash && index[0]["name"] == "sample.md")
    precondition((try? PersonalAttachment.fileIndex(Array(repeating: file, count: 9))) == nil)
    for ext in ["md","csv"] {
      let output = folder.appendingPathComponent("report." + ext)
      let data = Data((ext == "csv" ? "department,total\nOrange,3" : "# 研究摘要\n").utf8)
      let digest = SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined()
      precondition((try? PersonalAttachment.save(data,to:output,ext:ext,digest:"wrong")) == nil)
      try PersonalAttachment.save(data,to:output,ext:ext,digest:digest)
      let actual = try Data(contentsOf:output)
      precondition(actual == data)
      if ext == "md" {
        let verified = try PersonalAttachment.read(output, document: true)
        let (text, savedHash) = try PersonalAttachment.documentText(output)
        precondition(verified == data && Data(text.utf8) == data && savedHash == digest)
      }
      precondition((try? PersonalAttachment.save(data,to:output,ext:ext,digest:digest)) == nil)
    }
    let finalText = "最终结果 & <w:instrText>\r\nlabel = GARDEN54"
    let finalBytes = Data(finalText.utf8)
    func pinText(_ bytes: Data) -> String {
      SHA256.hash(data: bytes).map { String(format:"%02x",$0) }.joined()
    }
    let finalPin = pinText(finalBytes)
    for ext in ["txt", "docx", "pdf"] {
      let out = folder.appendingPathComponent("accepted." + ext)
      for unsafeText in ["", "hidden\u{202e}text", "unknown\0answer", String(repeating:"x",count:16385)] {
        let data = Data(unsafeText.utf8)
        precondition((try? ResearchOffice.saveFinal(data,to:out,ext:ext,digest:pinText(data))) == nil)
      }
      precondition((try? ResearchOffice.saveFinal(finalBytes,to:out,ext:ext,digest:"wrong")) == nil)
      try ResearchOffice.saveFinal(finalBytes,to:out,ext:ext,digest:finalPin)
      let (text, pin) = try PersonalAttachment.documentText(out)
      precondition(text.contains("GARDEN54") && !text.contains("资料研究报告"))
      if ext == "txt" { precondition(text == finalText && pin == finalPin) }
      if ext == "docx" { precondition(text.contains("& <w:instrText>")) }
      precondition((try? ResearchOffice.saveFinal(finalBytes,to:out,ext:ext,digest:finalPin)) == nil)
    }
    let draft = Data("# 方法\n修订内容 & <literal>\n# 结论\n核对完毕".utf8)
    let edited = folder.appendingPathComponent("edited.docx")
    try ResearchOffice.saveFinal(draft, to:edited, ext:"docx", digest:pinText(draft), outline:true)
    let (editedText,_) = try PersonalAttachment.documentText(edited)
    precondition(editedText.contains("目录") && editedText.contains("修订内容 & <literal>"))
    precondition(editedText.components(separatedBy:"结论").count == 3)
    print("WORD_COPY static_toc=2 text=escaped")
    print("FINAL_EXPORT formats=3 digest=required overwrite=denied controls=denied")
    let note = ["Orange & <demo>", "https://example.invalid/notes", hash, "=1+1",
                "Local analysis", String(repeating: "收入 12.50 & report evidence <foo> ", count: 110)]
    let payload = try JSONEncoder().encode([note,note])
    let pin = SHA256.hash(data:payload).map { String(format:"%02x",$0) }.joined()
    for ext in ResearchOffice.formats {
      let out = folder.appendingPathComponent("research."+ext)
      precondition((try? ResearchOffice.save(payload,to:out,ext:ext,digest:"wrong")) == nil)
      try ResearchOffice.save(payload,to:out,ext:ext,digest:pin)
      precondition((try? ResearchOffice.save(payload,to:out,ext:ext,digest:pin)) == nil)
      if ext == "pdf" {
        let (plain,_) = try PersonalAttachment.documentText(out)
        precondition(plain.contains("Orange") && plain.contains("report evidence") && plain.contains("第 2 页"))
      }
    }
    let groups: [[String]] = [["城市","行数","金额合计"],["=1+1","2","154.300001"],["橙 & 茶","1","-1.1"]]
    func workbook(_ data:[[String]]) throws -> Data {
      try JSONSerialization.data(withJSONObject:["kind":"group-summary-v1","source":hash,"rows":data])
    }
    let workbookURL = folder.appendingPathComponent("analysis.xlsx")
    for bad in ["=1+1","0.0000001","1000000000","0</v>","NaN"] {
      let bytes = try workbook([groups[0],["a","2",bad]])
      precondition((try? ResearchOffice.save(bytes,to:workbookURL,ext:"xlsx",digest:pinText(bytes))) == nil)
    }
    let chart = try workbook(groups)
    try ResearchOffice.save(chart,to:workbookURL,ext:"xlsx",digest:pinText(chart))
    let inspect = Process()
    inspect.executableURL = URL(fileURLWithPath:"/usr/bin/python3")
    inspect.arguments = ["-IB","-c",#"""
import pathlib,zipfile,posixpath as pp,xml.etree.ElementTree as ET
with zipfile.ZipFile("analysis.xlsx") as z:
    xml={name:ET.fromstring(z.read(name)) for name in z.namelist()}
    assert len(xml["xl/workbook.xml"].findall(".//{*}sheet"))==2
    assert not xml["xl/worksheets/sheet1.xml"].findall(".//{*}f")
    assert "=1+1" in "".join(xml["xl/worksheets/sheet1.xml"].itertext())
    assert [f.text for f in xml["xl/worksheets/sheet2.xml"].findall(".//{*}f")]==["SUM('分组'!B2:B3)","SUMPRODUCT(ROUND('分组'!C2:C3*1000000,0))/1000000"]
    assert [v.text for v in xml["xl/worksheets/sheet2.xml"].findall(".//{*}v")]==["3","153.200001"]
    assert [f.text for f in xml["xl/charts/chart1.xml"].findall(".//{*}f")]==["'分组'!$A$2:$A$3","'分组'!$C$2:$C$3"]
    print("EXCEL sheets=2 cached_total=153.200001 chart=column formula_injection=denied")
for ext,expected in [('docx','word/document.xml'),('xlsx','xl/worksheets/sheet1.xml'),('pptx','ppt/slides/slide1.xml')]:
    with zipfile.ZipFile('research.'+ext) as z:
        names=z.namelist()
        assert not z.testzip() and expected in names and len(names)==len(set(names))
        parts={name:ET.fromstring(z.read(name)) for name in names}
        types={e.attrib['PartName'][1:]:e.attrib['ContentType'] for e in parts['[Content_Types].xml'] if 'PartName' in e.attrib}
        assert set(types)=={n for n in names if n.endswith('.xml') and n!='[Content_Types].xml'}
        root,kind={'docx':('word/document.xml','wordprocessingml.document'),
                   'xlsx':('xl/workbook.xml','spreadsheetml.sheet'),
                   'pptx':('ppt/presentation.xml','presentationml.presentation')}[ext]
        assert types[root]=='application/vnd.openxmlformats-officedocument.'+kind+'.main+xml'
        assert all(value.endswith('+xml') for value in types.values())
        assert 'Orange & <demo>' in ''.join(parts[expected].itertext())
        for path,root in parts.items():
            assert not any(e.tag.split('}')[-1] in ['f','hyperlink','instrText','fldSimple','oleObj'] for e in root.iter())
            if path.endswith('.rels'):
                for item in root:
                    assert 'TargetMode' not in item.attrib
                    dest=pp.normpath(pp.join(pp.dirname(pp.dirname(path)),item.attrib['Target']))
                    assert dest in names,dest
        if ext=='docx':
            document=parts[expected]
            assert len(document.findall('.//{*}outlineLvl'))==3
            assert '目录' in ''.join(document.itertext())
        if ext=='xlsx':
            cells=parts[expected].findall('.//{*}c')
            assert len(cells)==18 and all(c.get('t')=='inlineStr' for c in cells)
            assert '=1+1' in ''.join(parts[expected].itertext())
        if ext=='pptx': assert 'ppt/slides/slide3.xml' in names
        with zipfile.ZipFile('compressed.'+ext,'w',zipfile.ZIP_DEFLATED) as compact:
            for n in z.namelist():
                compact.writestr(n,z.read(n))
with zipfile.ZipFile('example.xlsx','w',zipfile.ZIP_DEFLATED) as f:
    f.writestr('xl/workbook.xml','<workbook xmlns:r="urn:rel"><sheets><sheet r:id="a" name="works"/><sheet r:id="b" name="Private" state="hidden"/></sheets></workbook>')
    f.writestr('xl/_rels/workbook.xml.rels','<Relationships><Relationship Id="a" Type="urn:x/worksheet" Target="/xl/worksheets/sheet1.xml"/></Relationships>')
    f.writestr('xl/sharedStrings.xml','<sst><si><t>Confidential</t></si><si><r><t>Orange</t></r><r><t>中文</t></r></si></sst>')
    f.writestr('xl/worksheets/sheet1.xml','''<worksheet><cols><col min="26" max="28" hidden="true"/></cols>
      <sheetData><row><c r="B2" t="s"><v>1</v></c><c r="C2"><f>private_formula()</f><v>777</v></c>
      <c r="Z2" t="s"><v>0</v></c><c r="AA2" t="inlineStr"><is><t>Private</t></is></c>
      <c r="AB2"><v>999</v></c><c r="AC2"><v>888</v></c></row>
      <row hidden="1"><c r="A3" t="s"><v>0</v></c></row></sheetData></worksheet>''')
with zipfile.ZipFile('research.pptx') as deck, zipfile.ZipFile('hidden.pptx','w') as out:
    for n in deck.namelist():
        part=deck.read(n)
        if n.startswith('ppt/slides/slide'):
            part=part.replace(b'<p:cNvPr id="3"',b'<p:cNvPr hidden="1" id="3"')
        out.writestr(n,part)
for name,text in [('doctype','<!DOCTYPE w:document><w:document/>'),('empty','<invalid/>'),('limit','a'*4200000)]:
    with zipfile.ZipFile(name+'.docx','w',zipfile.ZIP_DEFLATED) as f:
        f.writestr('word/document.xml',text)
print('PASS Word, Excel and PowerPoint ZIP integrity, XML, internal relationships, multipage slides and inert text')
"""#]
    inspect.currentDirectoryURL = folder
    try inspect.run()
    inspect.waitUntilExit()
    precondition(inspect.terminationStatus == 0)
    let formats = OfficeReader.formats
    for ext in formats {
      let original = folder.appendingPathComponent("research."+ext)
      let packed = folder.appendingPathComponent("compressed."+ext)
      let (a,sha) = try PersonalAttachment.documentText(original)
      let (b,shaB) = try PersonalAttachment.documentText(packed)
      precondition(a == b && sha != shaB && a.contains("Orange & <demo>") && a.contains("report evidence"))
      let truncated = try Data(contentsOf:packed).dropLast()
      precondition((try? OfficeReader.extract(truncated,ext:ext)) == nil)
    }
    let inputs = formats.map { folder.appendingPathComponent("compressed."+$0) }
    let batch = try PersonalAttachment.fileIndex(inputs)
    precondition(batch.count == 3)
    let (cells,_) = try PersonalAttachment.documentText(folder.appendingPathComponent("example.xlsx"))
    precondition(cells.contains("B2 Orange中文") && cells.contains("[公式已省略]"))
    precondition(!cells.contains("Confidential") && !cells.contains("private_formula") && !cells.contains("777"))
    precondition(cells.contains("AC2 888") && !cells.contains("Private") && !cells.contains("999"))
    let (slides,_) = try PersonalAttachment.documentText(folder.appendingPathComponent("hidden.pptx"))
    precondition(slides.contains("Orange & <demo>") && !slides.contains("report evidence"))
    for label in ["doctype","empty","limit"] {
      precondition((try? PersonalAttachment.documentText(folder.appendingPathComponent(label+".docx"))) == nil)
    }
    print("PASS stored + deflated Office round trips, batch, shared strings, hidden rows/columns/shapes, formula exclusion and malformed input")
    print("PASS paginated report PDF, digest and no overwrite")
    let link = folder.appendingPathComponent("link.txt")
    try fm.createSymbolicLink(at: link, withDestinationURL: file)
    precondition((try? PersonalAttachment.documentText(link)) == nil)
    try Data(repeating: 65, count: 524289).write(to: file)
    precondition((try? PersonalAttachment.documentText(file)) == nil)
    print("PASS two-page PDF, batch index, Markdown and CSV saves, denied overwrite, drift, symlink and oversized input")
  }
}
