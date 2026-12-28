import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/research/sales_brief.dart';

void main() {
  test('use a unique requested grouping, never substitute another column', () {
    final brief = SalesBrief.fromText('按地区比较每月销售，生成 Excel 和 Word');
    expect(brief.group, SalesGroup.region);
    expect(brief.group!.match(['产品', '区域', '渠道']), 1);
    expect(brief.group!.match(['产品', '渠道']), isNull);
    expect(brief.group!.match(['区域', '地区']), isNull);
    expect(brief.monthly, isTrue);
    expect(brief.previewOnly, isFalse);
    expect(SalesBrief.fromText('按渠道分组，按产品排名').group, isNull);
  });

  test('a single requested format never opts into exporting two files', () {
    for (final question in [
      '导出为Excel',
      '只要 Word',
      '仅预览',
      '不需要保存',
      '不要导出',
      '只看合计',
      '转成 PDF',
    ]) {
      expect(
        SalesBrief.fromText(question).previewOnly,
        isTrue,
        reason: question,
      );
    }
    expect(SalesBrief.fromText('按产品统计，不按月').monthly, isFalse);
  });
}
