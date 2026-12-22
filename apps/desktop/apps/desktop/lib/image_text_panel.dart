import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Uint8List;

import 'local_image_text.dart';

/// The owner issues a new result for each approved snapshot. Changing it
/// disposes the old pixels, text selection and position together.
class ImageTextPanel extends StatefulWidget {
  ImageTextPanel({required this.snapshot, required this.result, this.answer})
    : super(key: ObjectKey(result));

  final Uint8List snapshot;
  final ImageText result;
  final String? answer;

  @override
  State<ImageTextPanel> createState() => _ImageTextPanelState();
}

class _ImageTextPanelState extends State<ImageTextPanel> {
  ui.Image? pixels;
  bool failed = false;
  bool overview = false;
  late final LineMatch? match;
  late int current;

  @override
  void initState() {
    super.initState();
    match = widget.answer == null ? null : widget.result.match(widget.answer!);
    current = match?.first ?? 0;
    if (widget.result.count > 0) unawaited(decode());
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        Scrollable.ensureVisible(context, alignment: .08);
      }
    });
  }

  // Avoid putting private images in the shared Flutter image cache.
  Future<void> decode() async {
    ui.Codec? codec;
    try {
      codec = await ui.instantiateImageCodec(widget.snapshot);
      final frame = await codec.getNextFrame();
      if (!mounted) {
        frame.image.dispose();
        return;
      }
      setState(() => pixels = frame.image);
    } catch (_) {
      if (mounted) setState(() => failed = true);
    } finally {
      codec?.dispose();
    }
  }

  @override
  void dispose() {
    pixels?.dispose();
    super.dispose();
  }

  Widget comparison(ThemeData theme) {
    final range = match;
    final color = range == null
        ? theme.colorScheme.error
        : theme.colorScheme.primary;
    final position = range == null
        ? ''
        : range.first == range.last
        ? '第 ${range.first + 1} 行'
        : '第 ${range.first + 1} 至 ${range.last + 1} 行';
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(
          range == null ? Icons.warning_amber_rounded : Icons.compare,
          color: color,
          size: 20,
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            range == null
                ? '没有找到与模型回答逐字一致的完整行。可能是转述、标点差异或误读，请对照图片。'
                : '合并空白后，模型回答与$position文字一致。两者都可能误读，请核对图片。',
            key: ValueKey(
              range == null ? 'vision-difference' : 'vision-overlap',
            ),
            style: theme.textTheme.bodyMedium?.copyWith(color: color),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final result = widget.result;
    final theme = Theme.of(context);
    if (result.count == 0) {
      return Text(
        widget.answer == null
            ? '未识别到文字，请尝试更清晰的图片。'
            : '未识别到文字，无法核对模型回答。请查看图片或尝试更清晰的截图。',
      );
    }
    final line = result.lines[current];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Divider(height: 24),
        Text(
          'macOS 文字识别 · ${result.count} 行',
          style: theme.textTheme.titleSmall,
        ),
        const SizedBox(height: 8),
        if (widget.answer != null) comparison(theme),
        if (result.uncertain > 0) Text('其中 ${result.uncertain} 行置信度较低。'),
        const SizedBox(height: 8),
        if (failed)
          const Text('局部预览不可用，请核对上方快照。')
        else if (pixels case final image?) ...[
          Semantics(
            image: true,
            label: '第 ${current + 1} 行的${overview ? "全图位置" : "局部快照"}',
            child: SizedBox(
              height: overview ? 224 : 100,
              child: CustomPaint(
                key: const ValueKey('vision-line-image'),
                painter: _LinePainter(image, line.bounds, overview),
              ),
            ),
          ),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              key: const ValueKey('vision-line-zoom'),
              onPressed: () => setState(() => overview = !overview),
              icon: Icon(overview ? Icons.zoom_in : Icons.fit_screen),
              label: Text(overview ? '放大此行' : '查看全图位置'),
            ),
          ),
        ],
        Row(
          children: [
            IconButton(
              key: const ValueKey('vision-line-prev'),
              tooltip: '上一行',
              onPressed: current == 0 ? null : () => setState(() => current--),
              icon: const Icon(Icons.chevron_left),
            ),
            Expanded(
              child: Text(
                '第 ${current + 1} / ${result.count} 行${line.uncertain ? " · 置信度较低" : ""}',
                key: const ValueKey('vision-line-position'),
                textAlign: TextAlign.center,
              ),
            ),
            IconButton(
              key: const ValueKey('vision-line-next'),
              tooltip: '下一行',
              onPressed: current + 1 >= result.count
                  ? null
                  : () => setState(() => current++),
              icon: const Icon(Icons.chevron_right),
            ),
          ],
        ),
        SelectableText(
          line.text,
          key: ValueKey('vision-line-$current'),
          style: theme.textTheme.titleMedium,
        ),
        const SizedBox(height: 12),
        const Text('全部识别文字 · 请对照图片核对。手动复制的内容会留在剪贴板。'),
        const SizedBox(height: 6),
        SelectableText(result.text, key: const ValueKey('vision-extracted')),
      ],
    );
  }
}

class _LinePainter extends CustomPainter {
  const _LinePainter(this.image, this.bounds, this.overview);
  final ui.Image image;
  final Rect bounds;
  final bool overview;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final width = image.width.toDouble();
    final height = image.height.toDouble();
    final whole = Rect.fromLTWH(0, 0, width, height);
    final line = Rect.fromLTRB(
      bounds.left * width,
      bounds.top * height,
      bounds.right * width,
      bounds.bottom * height,
    );
    final source = overview
        ? whole
        : line.inflate(line.height * .35).intersect(whole);
    if (source.isEmpty) return;
    final fit = applyBoxFit(BoxFit.contain, source.size, size);
    final dest = Alignment.center.inscribe(fit.destination, Offset.zero & size);
    canvas.drawImageRect(
      image,
      source,
      dest,
      Paint()..filterQuality = FilterQuality.medium,
    );
    final highlight = Rect.fromLTWH(
      dest.left + (line.left - source.left) * dest.width / source.width,
      dest.top + (line.top - source.top) * dest.height / source.height,
      line.width * dest.width / source.width,
      line.height * dest.height / source.height,
    );
    final outline = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3
      ..color = Colors.black54;
    canvas.drawRect(highlight.inflate(1), outline);
    canvas.drawRect(
      highlight.inflate(1),
      outline
        ..strokeWidth = 1.5
        ..color = Colors.amber,
    );
  }

  @override
  bool shouldRepaint(_LinePainter oldDelegate) =>
      oldDelegate.image != image ||
      oldDelegate.bounds != bounds ||
      oldDelegate.overview != overview;
}
