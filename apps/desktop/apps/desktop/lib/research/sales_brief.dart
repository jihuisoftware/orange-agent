/// A local suggestion only. Neither the question nor its edits enter the
/// workbook, the model context, or the delivery journal.
enum SalesGroup {
  product('产品', [
    '产品',
    '产品名称',
    '商品',
    '商品名称',
    '品名',
    'product',
    'productname',
    'item',
  ]),
  category('品类', ['品类', '分类', 'category']),
  region('地区', ['地区', '区域', '大区', 'region']),
  channel('渠道', ['渠道', '销售渠道', 'channel']),
  sku('SKU', ['sku']);

  const SalesGroup(this.title, this.headers);
  final String title;
  final List<String> headers;

  int? match(List<String> names) {
    final matches = names.indexed.where(
      (e) =>
          headers.contains(e.$2.toLowerCase().replaceAll(RegExp(r'[ _-]'), '')),
    );
    return matches.length == 1 ? matches.single.$1 : null;
  }
}

class SalesBrief {
  const SalesBrief({
    this.group,
    this.monthly = false,
    this.previewOnly = false,
    this.wordOnly = false,
    this.requiredNotes = 0,
  });
  final SalesGroup? group;
  final bool monthly, previewOnly, wordOnly;
  final int requiredNotes;
  SalesBrief withPreview(bool preview) => SalesBrief(
    group: group,
    monthly: monthly,
    previewOnly: preview,
    wordOnly: wordOnly,
    requiredNotes: requiredNotes,
  );

  factory SalesBrief.fromText(String text) {
    final normalized = text.toLowerCase().replaceAll(RegExp(r'\s+'), '');
    final groups = SalesGroup.values.where(
      (group) => group.headers.any(
        (word) =>
            normalized.contains('按$word') ||
            normalized.contains('$word分组') ||
            normalized.contains('$word排名'),
      ),
    );
    final excel = RegExp(r'excel|xlsx').hasMatch(normalized);
    final word = RegExp(r'word|docx').hasMatch(normalized);
    final singleWord =
        word &&
        !excel &&
        RegExp(r'生成|导出|做一|给我|写一|出一|制作|保存|提供|create|write|generate|export')
            .hasMatch(normalized);
    final market =
        RegExp(r'市场|来源|参考资料|调研').hasMatch(normalized) &&
        RegExp(r'对比|引用|参考|结合|核对|基于').hasMatch(normalized);
    return SalesBrief(
      wordOnly: singleWord,
      requiredNotes:
          market &&
              RegExp(r'(?:两|二|2)(?:个|份|篇|条|家)?(?:不同|独立|外部|市场|参考|来源|资料|报告)')
                  .hasMatch(normalized)
          ? 2
          : 0,
      group: groups.length == 1 ? groups.single : null,
      monthly:
          RegExp(r'按月|月度|每月|逐月|环比|monthly').hasMatch(normalized) &&
          !RegExp(r'不按月|无需月度|不要月度').hasMatch(normalized),
      previewOnly:
          excel != word && !singleWord ||
          RegExp(r'只看|只预览|仅预览|不(?:要|用|需|需要)?(?:导出|保存|写入)|pdf|previewonly')
              .hasMatch(normalized),
    );
  }
}
