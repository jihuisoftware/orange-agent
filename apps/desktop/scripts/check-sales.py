"""Temp-only native CSV/XLSX -> Flutter and Rust -> validated XLSX/DOCX."""
import argparse
from io import BytesIO
from decimal import Decimal
from xml.etree import ElementTree as ET
import csv
import hashlib
import json
import os
from datetime import datetime
from pathlib import Path
from subprocess import run
import tempfile
from zipfile import ZipFile

import docx
import openpyxl
import xlsxwriter

from environment import APP, ROOT, tool_environment


def digest(file):
    return hashlib.sha256(file.read_bytes()).hexdigest()


def sample(root):
    (root/'nested').mkdir()
    for relative in ('.hidden.csv','~$open.xlsx','nested/not-in-scope.csv'):
        (root/relative).write_text('not selected')
    with (root/'orders.csv').open('w', encoding='utf-8-sig', newline='') as stream:
        writer=csv.writer(stream)
        writer.writerow(['产品','日期','销售金额','币种','备注'])
        writer.writerow(['橘子','2025-12-01','$1,000.125001','USD','PRIVATE_UNUSED'])
        writer.writerow(['橘子','2025-12-31','(0.125001)','美元','return'])
    with xlsxwriter.Workbook(root/'prices.xlsx') as book:
        sheet=book.add_worksheet('订单')
        date=book.add_format({'num_format':'yyyy-mm-dd'})
        sheet.write_row(0,0,['产品','内部','日期','数量','单价','币种','公式备注'])
        sheet.set_column('B:B',None,None,{'hidden':True})
        lines=[('茶 & 果 <A>',3,400.10),('茶 & 果 <A>',-1,0.30),('=1+1',2,12.5),('微额',1,0.000001)]
        for n,(label,quantity,price) in enumerate(lines,1):
            sheet.write_string(n,0,label)
            sheet.write_string(n,1,'PRIVATE_HIDDEN')
            sheet.write_datetime(n,2,datetime(2026,1,n),date)
            sheet.write_row(n,3,[quantity,price,'USD'])
            sheet.write_formula(n,6,'=SUM(D2:E2)',None,1240)
        sheet.write_row(5,0,['PRIVATE_HIDDEN','none','2026-04-30',1,999999,'USD','hide'])
        sheet.set_row(5,None,None,{'hidden':True})
        secret=book.add_worksheet('PRIVATE_HIDDEN')
        secret.write_string(0,0,'PRIVATE_HIDDEN')
        secret.hide()


def verify_chart(files,receipt,word_only,expected):
    ns='{http://schemas.openxmlformats.org/drawingml/2006/chart}'
    with ZipFile(files['docx']) as z:
        document=ET.fromstring(z.read('word/document.xml'))
        assert document.find('.//'+ns+'chart') is not None
        rels=ET.fromstring(z.read('word/_rels/document.xml.rels'))
        assert [e.attrib['Target'] for e in rels]==['charts/chart1.xml']
        drawing=ET.fromstring(z.read('word/charts/chart1.xml'))
        series=drawing.find('.//'+ns+'barChart/'+ns+'ser')
        labels=series.findall(ns+'cat//'+ns+'pt/'+ns+'v')
        values=series.findall(ns+'val//'+ns+'pt/'+ns+'v')
        assert [v.text for v in labels]==['2025-12','2026-01']
        assert [Decimal(n.text) for n in values]==[Decimal('1000'),Decimal(expected)]
        if word_only:
            assert set(files)=={'docx'}
            book=z.read('word/embeddings/Sales.xlsx')
            assert hashlib.sha256(book).hexdigest()==receipt['xlsx']
            rel=ET.fromstring(z.read('word/charts/_rels/chart1.xml.rels'))
            assert [e.attrib['Target'] for e in rel]==['../embeddings/Sales.xlsx']
            assert drawing.find(ns+'externalData/'+ns+'autoUpdate').attrib['val']=='0'
            with ZipFile(BytesIO(book)) as nested:
                assert nested.testzip() is None
                assert all(b'PRIVATE_' not in nested.read(n) for n in nested.namelist())
            workbook=BytesIO(book)
        else:
            assert set(files)=={'xlsx','docx'} and 'word/embeddings/Sales.xlsx' not in z.namelist()
            assert digest(files['xlsx'])==receipt['xlsx']
            workbook=files['xlsx']
    assert digest(files['docx'])==receipt['docx']
    verified=openpyxl.load_workbook(workbook,data_only=False)
    assert Decimal(str(verified['月度趋势']['E3'].value))==Decimal(expected)
    return verified


def validate(root,word_only):
    receipt=json.loads((root/'receipt.json').read_bytes())
    assert digest(root/'review.json')==receipt['report']
    assert receipt['directory']=='Orange-Sales-'+receipt['report'][:12]
    folder=root/receipt['directory']
    files={p.suffix[1:]:p for p in folder.iterdir()}
    for ext,path in files.items():
        assert digest(path)==receipt[ext] and path.stat().st_mode & 0o077==0
        with ZipFile(path) as z:
            assert z.testzip() is None
            data=b' '.join(z.read(f) for f in z.namelist())
            assert all(v not in data for v in [b'PRIVATE_',b'<f>',b'TargetMode="External"',b'vbaProject'])
    workbook=verify_chart(files,receipt,word_only,'1225.000001')
    assert workbook.sheetnames==['概览','月度趋势','分组排名','数据来源']
    assert workbook['概览']['B2'].data_type=='n'
    assert workbook['概览']['B2'].value==2225.000001
    assert workbook['概览']['B2'].alignment.horizontal=='left'
    for tab in ('月度趋势','分组排名'):
        sheet=workbook[tab]
        assert sheet.freeze_panes=='A2' and sheet.auto_filter.ref
        assert sheet.conditional_formatting[f'E2:E{sheet.max_row}'][0].type=='dataBar'
    assert workbook['月度趋势']['F3'].value==225.000001
    assert workbook['月度趋势']['G3'].value==0.225
    assert workbook['分组排名']['A2'].value=='茶 & 果 <A>'
    assert workbook['分组排名']['A4'].value=='=1+1' and workbook['分组排名']['A4'].data_type=='s'
    assert not any(c.data_type=='f' for sheet in workbook for row in sheet for c in row)
    assert workbook['数据来源']['H2'].value==digest(root/'orders.csv')
    assert workbook['数据来源']['H3'].value==digest(root/'prices.xlsx')
    report=docx.Document(files['docx'])
    text='\n'.join(p.text for p in report.paragraphs)
    assert '销售分析报告' in text and '2225.000001' in text and '22.50%' in text
    overview='\\n'.join(str(cell.value) for row in workbook["概览"] for cell in row)
    for evidence in ("下降最多的是「橘子」","增长最多的是「茶 & 果 <A>」","表1第2行","表2第2行"):
        assert evidence in overview and evidence in text, evidence
    assert receipt['report'] in text and digest(root/'orders.csv') in text
    assert len(report.tables)==2 and report.tables[1].rows[1].cells[0].text=='茶 & 果 <A>'
    assert report.tables[0].rows[2].cells[2].text=='1225.000001'
    print(f'SALES_OFFICE real_files={len(files)} sheets=4 word_tables=2 net=2225.000001 rate=22.50% hidden=excluded formulas=excluded drift=blocked duplicate=blocked')
    print(json.dumps(receipt,sort_keys=True))


def main():
    parser=argparse.ArgumentParser()
    parser.add_argument('--bridge',type=Path,default=ROOT/'target/debug/liborange_desktop_bridge.dylib')
    parser.add_argument('--auto',action='store_true',help='Use the automatic task entry with a local planner fixture')
    parser.add_argument('--word',action='store_true',help='Use direct chat and a single Word file with a verified embedded workbook')
    parser.add_argument('--assistant',action='store_true',help='Use a bounded planner fixture and the project assistant')
    parser.add_argument('--revise', action='store_true', help='Reopen the confirmed task and publish a second version with one return')
    parser.add_argument('--lose-reply',action='store_true',help='Simulate losing the native save acknowledgement')
    parser.add_argument('--sample-dir',type=Path,help='Copy only the two independently verified synthetic reports into a new directory')
    args=parser.parse_args()
    if args.auto and args.word:
        parser.error('--auto and --word exercise separate chat entry points')
    if args.word or args.auto:
        args.assistant=True
    count=1 if args.word else 2
    if args.revise and not args.assistant:
        parser.error('--revise requires --assistant')
    if not __debug__: raise RuntimeError('Assertions required')
    os.umask(0o077)
    env,tools=tool_environment()
    runner=APP/'macos/Runner'
    with tempfile.TemporaryDirectory(dir='/private/tmp',prefix='oa-sales-') as temporary:
        root=Path(temporary)
        sample(root)
        for index,rate in enumerate([10,12],1):
            (root/f'market-{index}.md').write_text(f'市场需求增长：{rate}%\nPRIVATE_UNSELECTED',encoding='utf-8')
        files=[runner/name for name in ('PersonalAttachment.swift','OfficeReader.swift','ResearchOffice.swift','SalesOffice.swift','SalesFiles.swift')]
        binary=root/'check-sales'
        run(['swiftc','-module-cache-path',root/'swift',*files,ROOT/'scripts/check-sales-office.swift','-o',binary],timeout=150,check=True)
        run([binary,root,'scan'],timeout=20,check=True)
        env.update(SALES_PLAN='yes' if args.auto else 'no',SALES_WORD='yes' if args.word else 'no',SALES_AGENT='yes' if args.assistant else 'no',ORANGE_SALES_FIXTURE=temporary,ORANGE_GOAL_BRIDGE=str(args.bridge.resolve(strict=True)))
        before=None
        for phase in ['publish','reopen']:
            env.update(SALES_PHASE=phase,SALES_LOST='yes' if args.lose_reply else 'no')
            run([tools['flutter'],'--no-version-check','--suppress-analytics','test','--no-pub',
                 '--reporter','expanded','acceptance/sales_report_test.dart'],env=env,cwd=APP,timeout=270,check=True)
            observed={p.name:(digest(p),p.stat().st_ino,p.stat().st_mtime_ns) for p in root.glob('Orange-Sales-*/*')}
            assert len(observed)==count
            if before is not None:assert observed==before
            before=observed
        validate(root,args.word)
        if args.revise:
            original=json.loads((root/'receipt.json').read_bytes())
            for name in ['snapshot.json','review.json','receipt.json']:
                (root/name).rename(root/('original-'+name))
            (root/'returns.csv').write_text(
                '产品,日期,销售金额,币种\n橘子,2026-01-14,-25.000001,USD\n',encoding='utf-8-sig')
            run([binary,root,'scan'],timeout=20,check=True)
            for phase in ['interrupt-select','interrupt-preview','revise']:
                env.update(SALES_PHASE=phase)
                run([tools['flutter'],'--no-version-check','--suppress-analytics','test','--no-pub',
                     '--reporter','expanded','acceptance/sales_report_test.dart'],env=env,cwd=APP,timeout=270,check=True)
                if phase!='revise':
                    assert not (root/'receipt.json').exists() and len(list(root.glob('Orange-Sales-*/*')))==count
            latest=json.loads((root/'receipt.json').read_bytes())
            assert latest['report']!=original['report'] and digest(root/'review.json')==latest['report']
            assert len(list(root.glob('Orange-Sales-*/*')))==2*count
            assert before=={p.name:(digest(p),p.stat().st_ino,p.stat().st_mtime_ns)
                            for p in (root/original['directory']).iterdir()}
            outputs={p.suffix[1:]:p for p in (root/latest['directory']).iterdir()}
            sheet=verify_chart(outputs,latest,args.word,'1200.00')
            assert sheet['概览']['B2'].value==2200 and sheet['月度趋势']['F3'].value==200
            assert sheet['数据来源']['H4'].value==digest(root/'returns.csv')
            letter=docx.Document(outputs['docx'])
            text=' '.join(p.text for p in letter.paragraphs)
            cells=' '.join(str(c.value) for row in sheet['概览'] for c in row)
            for value in [original['report'], '净额变化 -25.000001 美元', '新增表3']:
                assert value in text and value in cells, value
            assert '2200.00' in text and '20.00%' in text
            for content in [text,cells]:
                assert '同名指标数值有分歧' in content and '不能据此判断销售变化的原因' in content
                assert 'PRIVATE_' not in content
                for index,rate in enumerate([10,12],1):
                    assert digest(root/f'market-{index}.md') in content
                    assert f'第 1 段「市场需求增长：{rate}%」' in content
            print('SALES_MARKET sources=2 mismatch=visible evidence=exact unselected=absent')
            print(f'SALES_REVISION_OFFICE original=unchanged files={2*count} versions=2 delta=-25.000001')
            print(f'SALES_CHART native=true workbook_embedded={args.word} versions=2 values=matched')
        if args.sample_dir is not None:
            args.sample_dir.mkdir(mode=0o700)
            for source in root.glob('Orange-Sales-*/*'):
                destination=args.sample_dir/source.parent.name
                destination.mkdir(mode=0o700,exist_ok=True)
                with (destination/source.name).open('xb') as output:
                    output.write(source.read_bytes())
                assert digest(source)==digest(destination/source.name)


if __name__=='__main__':
    main()
