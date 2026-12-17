import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'model_controller.dart' show describeModelError;
import 'local_image_text.dart';
import 'personal_media_panel.dart' show mediaPreview;
import 'src/rust/api/host.dart' as host;
import 'src/rust/api/personal_media.dart';
import 'src/rust/api/vision.dart';

String visionProblem(Object error) => switch (error) {
  host.BridgeError(code: 'MODEL_SERVICE_BUSY') => '请先到“模型”停止正在运行的文字模型，再打开图片问答。',
  host.BridgeError(
    code: 'MODEL_SERVICE_NOT_CONFIGURED' ||
        'MODEL_PLATFORM_UNAVAILABLE' ||
        'MODEL_SERVICE_NOT_PACKAGED',
  ) =>
    '本机视觉引擎尚未就绪。请使用带模型组件的 Apple Silicon 安装包，并在模型页检查状态。',
  host.BridgeError(
    code: 'VISION_INVALID' ||
        'MEDIA_INVALID' ||
        'MEDIA_FORMAT' ||
        'MEDIA_TOO_LARGE',
  ) =>
    '请核对图片，问题需在 512 UTF-8 字节内且不能包含模型控制标记。',
  host.BridgeError(code: 'VISION_ASSETS_REQUIRED') => '模型文件缺失或校验失败，请重新检查。',
  host.BridgeError(code: 'VISION_STALE') => '本次预览已失效。请重新核对图片和问题。',
  host.BridgeError(code: 'VISION_CANCELLED') => '已取消本次识别。',
  host.BridgeError(code: 'VISION_TIMEOUT') => '本机推理超时，已停止等待。',
  host.BridgeError(code: 'VISION_RESPONSE_INVALID') =>
    '回答不完整或格式异常，已收起结果。可以尝试更简短的问题。',
  host.BridgeError(code: 'VISION_UNAVAILABLE') => '本机视觉引擎无法完成识别，请检查模型和可用内存。',
  host.BridgeError(code: 'VISION_CLEANUP') => '无法确认计算已结束。请先退出应用并检查进程。',
  PlatformException(
    code: 'MEDIA_INVALID' ||
        'MEDIA_FORMAT' ||
        'MEDIA_FILE_UNAVAILABLE' ||
        'MEDIA_READ' ||
        'MEDIA_TOO_LARGE',
  ) =>
    '无法读取此图片。请选择单帧 PNG 或 JPEG，最多 16 MiB、2400 万像素。',
  FormatException() => error.message,
  _ => describeModelError(error),
};

class VisionDialog extends StatefulWidget {
  const VisionDialog({super.key, required this.handle});
  final String handle;
  @override
  State<VisionDialog> createState() => _VisionDialogState();
}

class _VisionDialogState extends State<VisionDialog>
    with WidgetsBindingObserver {
  static const platform = MethodChannel('orange_agent/platform');
  late final String handle = widget.handle;
  final prompt = TextEditingController();
  List<VisionAsset>? assets;
  Uint8List? image;
  AttachmentPreview? info;
  VisionPreview? review;
  VisionReply? answer;
  bool textMode = false;
  ImageTextRequest? reading;
  ImageText? extracted;
  String? notice, operation, busy;
  bool importing = false;
  Timer? expiry;
  int epoch = 0;
  bool live(int id) => mounted && epoch == id;
  bool get ready =>
      assets?.length == 2 && assets!.every((a) => a.state == 'verified');

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(reload());
  }

  Future<void> revoke(String id) async {
    try {
      await cancelVision(handle: handle, ticket: id);
    } on host.BridgeError catch (e) {
      if (mounted && e.code != 'STALE_HOST_HANDLE') {
        setState(() => notice = '已收起图片。无法确认后台计算是否已停止。');
      }
    }
  }

  Future<void> endTransfer(String id, bool file) async {
    if (file) {
      await host.closeModelImport(handle: handle, operationId: id);
    } else {
      await host.closeModelDownload(handle: handle, operationId: id);
    }
  }

  void clear() {
    epoch++;
    expiry?.cancel();
    if (reading case final request?) unawaited(request.cancel());
    reading = null;
    extracted = null;
    if (review case final r?) unawaited(revoke(r.ticket));
    if (operation case final op?) {
      unawaited(
        endTransfer(op, importing).catchError((Object e) {
          if (mounted) setState(() => notice = '无法确认模型传输已取消。请重新检查缓存。');
        }),
      );
    }
    operation = null;
    busy = null;
    answer = null;
    review = null;
    info = null;
    image = null;
    prompt.clear();
    notice = null;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    clear();
    prompt.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      setState(() {
        clear();
        notice = '已清空临时图片和结果。';
      });
    } else if (!textMode && !ready) {
      unawaited(reload());
    }
  }

  Future<void> perform(String stage, Future<void> Function(int) work) async {
    if (busy != null) return;
    final n = ++epoch;
    setState(() {
      busy = stage;
      notice = null;
    });
    try {
      await work(n);
    } catch (e) {
      if (live(n)) setState(() => notice = visionProblem(e));
    } finally {
      if (live(n)) setState(() => busy = null);
    }
  }

  Future<void> reload() => perform('正在检查本机模型…', (n) async {
    final list = await visionAssets(handle: handle);
    if (live(n)) setState(() => assets = list);
  });

  Future<void> transfer(VisionAsset asset, String source) async {
    final file = source == 'local';
    if (!file) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('下载视觉组件？'),
          content: Text(
            '从 ${source == "huggingface" ? "Hugging Face" : "ModelScope"} 获取 ${asset.filename}（${(asset.bytes / 1048576).toStringAsFixed(1)} MiB）。仅下载固定版本，校验通过后保存到本机。不上传图片。',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('确认下载'),
            ),
          ],
        ),
      );
      if (!mounted || ok != true) return;
    }
    await perform(file ? '正在导入并校验…' : '正在下载并校验…', (n) async {
      String? selected;
      String? id;
      try {
        if (file) {
          final choice = await platform.invokeMapMethod<String, dynamic>(
            'chooseModelFile',
          );
          if (choice == null) return;
          selected = choice['selectionId'] as String;
          if (!live(n)) return;
          importing = true;
          operation = id = selected;
          await importVisionAsset(
            handle: handle,
            operationId: selected,
            kind: asset.kind,
            selectedFile: choice['path'] as String,
          );
        } else {
          importing = false;
          final random = Random.secure();
          operation = id =
              'vision-${List.generate(16, (_) => random.nextInt(256).toRadixString(16).padLeft(2, "0")).join()}';
          await downloadVisionAsset(
            handle: handle,
            operationId: id,
            kind: asset.kind,
            source: source,
          );
        }
      } finally {
        try {
          if (id != null) await endTransfer(id, file);
        } finally {
          if (live(n)) operation = null;
          if (selected != null) {
            await platform.invokeMethod<void>('releaseModelSelection', {
              'selectionId': selected,
            });
          }
        }
      }
      if (!live(n)) return;
      final list = await visionAssets(handle: handle);
      if (live(n)) setState(() => assets = list);
    });
  }

  Future<void> choose() async {
    setState(clear);
    await perform('正在检查图片…', (n) async {
      final picked = await platform.invokeMapMethod<String, dynamic>(
        'selectVisionSnapshot',
        ['png', 'jpg', 'jpeg'],
      );
      if (!live(n) || picked == null) return;
      final bytes = picked['content'];
      if (picked['extension'] != 'png' ||
          bytes is! Uint8List ||
          bytes.isEmpty ||
          bytes.length > 640 * 1024) {
        throw const FormatException('请选择不超过 640 KiB 的 PNG。');
      }
      final preview = await inspectLocalMedia(fileType: 'png', content: bytes);
      if (preview.mediaType != 'image/png' ||
          preview.bytes != bytes.length ||
          preview.width < 16 ||
          preview.height < 16 ||
          preview.width > 2048 ||
          preview.height > 2048) {
        throw const FormatException('图片宽高需在 16 到 2048 像素之间。');
      }
      if (live(n)) {
        setState(() {
          image = bytes;
          info = preview;
        });
      }
    });
  }

  Future<void> extract() => perform('正在本机提取图片文字…', (n) async {
    final request = ImageTextRequest();
    final snapshot = image!;
    final digest = info!.sha256;
    reading = request;
    final slow = Timer(const Duration(seconds: 8), () {
      if (live(n) && reading == request) {
        setState(() => busy = '仍在本机提取文字，首次识别可能需要几十秒。可随时取消。');
      }
    });
    try {
      final result = await request.read(snapshot, digest);
      if (!live(n) ||
          !identical(image, snapshot) ||
          digest != info?.sha256 ||
          !textMode) {
        return;
      }
      setState(() => extracted = result);
      expiry = Timer(const Duration(minutes: 5), () {
        if (live(n)) {
          setState(() {
            clear();
            notice = '已清空临时图片和文字。';
          });
        }
      });
    } finally {
      slow.cancel();
      if (reading == request) reading = null;
    }
  });

  Future<void> prepare() => perform('正在核对本次输入…', (n) async {
    final current = await reviewVision(
      handle: handle,
      bytes: image!,
      question: prompt.text,
    );
    if (!live(n) ||
        current.image.sha256 != info?.sha256 ||
        current.question != prompt.text) {
      await revoke(current.ticket);
      if (live(n)) throw const FormatException('图片或问题已变更。');
      return;
    }
    setState(() => review = current);
    expiry = Timer(const Duration(minutes: 2), () {
      if (live(n)) {
        setState(() {
          clear();
          notice = '预览已过期，未发起推理。';
        });
      }
    });
  });

  Future<void> submit() => perform('SmolVLM 正在本机识别…', (n) async {
    expiry?.cancel();
    final p = review!;
    try {
      final result = await answerVision(
        handle: handle,
        ticket: p.ticket,
        digest: p.digest,
        bytes: image!,
        question: p.question,
      );
      if (!live(n)) return;
      if (result.imageSha256 != p.image.sha256) {
        throw const FormatException('无法核验回答对应的图片。');
      }
      setState(() {
        answer = result;
        review = null;
      });
      expiry = Timer(const Duration(minutes: 5), () {
        if (live(n)) {
          setState(() {
            clear();
            notice = '已清空临时问答。';
          });
        }
      });
    } catch (_) {
      if (live(n)) setState(() => review = null);
      rethrow;
    }
  });

  Widget assetCard(VisionAsset a) {
    final verified = a.state == 'verified';
    return Card.outlined(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  verified ? Icons.verified_outlined : Icons.download_outlined,
                  size: 20,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '${a.kind == "model" ? "语言模型" : "视觉投影"} · ${(a.bytes / 1048576).toStringAsFixed(1)} MiB',
                  ),
                ),
                if (verified) const Text('已校验'),
              ],
            ),
            const SizedBox(height: 6),
            SelectableText(
              a.filename,
              style: Theme.of(context).textTheme.bodySmall,
            ),
            if (a.state == 'invalid') const Text('缓存校验未通过，请检查模型存储。'),
            if (!verified)
              Wrap(
                spacing: 8,
                children: [
                  TextButton(
                    key: ValueKey('vision-import-${a.kind}'),
                    onPressed: busy == null ? () => transfer(a, 'local') : null,
                    child: const Text('导入文件'),
                  ),
                  TextButton(
                    onPressed: busy == null
                        ? () => transfer(a, 'modelscope')
                        : null,
                    child: const Text('从 ModelScope 下载'),
                  ),
                  TextButton(
                    onPressed: busy == null
                        ? () => transfer(a, 'huggingface')
                        : null,
                    child: const Text('从 Hugging Face 下载'),
                  ),
                ],
              ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final length = utf8.encode(prompt.text).length;
    final reply = answer;
    final text = extracted;
    final mac = Theme.of(context).platform == TargetPlatform.macOS;
    return AlertDialog(
      scrollable: true,
      title: Row(
        children: [
          const Icon(Icons.image_outlined),
          const SizedBox(width: 10),
          Expanded(child: Text(textMode ? '本机文字提取' : '本机图片问答')),
        ],
      ),
      content: SizedBox(
        width: 525,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (mac &&
                review == null &&
                reply == null &&
                text == null &&
                (ready || image == null)) ...[
              SegmentedButton<bool>(
                showSelectedIcon: false,
                segments: const [
                  ButtonSegment(value: false, label: Text('图片问答')),
                  ButtonSegment(
                    value: true,
                    label: Text('提取文字', key: ValueKey('vision-text-mode')),
                  ),
                ],
                selected: {textMode},
                onSelectionChanged: busy != null
                    ? null
                    : (selection) {
                        setState(() {
                          textMode = selection.single;
                          notice = null;
                        });
                        if (!textMode && assets == null) unawaited(reload());
                      },
              ),
              const SizedBox(height: 12),
            ],
            if (textMode)
              const Text('使用 macOS 本机文字识别，无需下载视觉模型。仅处理本次快照，不发送问题、不写入会话。')
            else
              Text(
                'SmolVLM 0.5B · 仅本次 · 不写入会话',
                style: Theme.of(context).textTheme.titleSmall,
              ),
            const SizedBox(height: 8),
            if (!textMode && !ready) ...[
              const Text('首次使用需准备两个文件，合计约 520 MiB。可分别下载或从本机导入。'),
              for (final a in assets ?? <VisionAsset>[]) assetCard(a),
              if (busy == null)
                TextButton(onPressed: reload, child: const Text('重新检查')),
            ] else ...[
              if (image == null) ...[
                if (!textMode)
                  const Text(
                    '请先停止正在运行的文字模型。图片只交给本机视觉模型，不引用历史或工具。建议用英文提问，小字和细节可能识别有误。',
                  ),
                const SizedBox(height: 14),
                OutlinedButton.icon(
                  key: const ValueKey('vision-pick'),
                  onPressed: busy == null ? choose : null,
                  icon: const Icon(Icons.add_photo_alternate_outlined),
                  label: const Text('选择本机图片'),
                ),
                const Text(
                  'PNG / JPEG · 最大 16 MiB、2400 万像素 · 自动去除元数据并缩放',
                  textAlign: TextAlign.center,
                ),
              ] else ...[
                mediaPreview(context, info!, image!),
                if (busy == null)
                  Align(
                    alignment: Alignment.centerRight,
                    child: TextButton.icon(
                      key: const ValueKey('vision-clear'),
                      onPressed: () => setState(clear),
                      icon: const Icon(Icons.delete_outline),
                      label: Text(textMode ? '移除图片和文字' : '移除图片和问答'),
                    ),
                  ),
                if (textMode) ...[
                  if (text == null) ...[
                    const Text('请核对上方快照。适合清晰的中英文印刷文字，手写字或多栏排版可能识别有误。'),
                    const SizedBox(height: 8),
                    FilledButton.icon(
                      key: const ValueKey('vision-extract'),
                      onPressed: busy == null ? extract : null,
                      icon: const Icon(Icons.text_snippet_outlined),
                      label: const Text('仅批准本次提取'),
                    ),
                  ] else ...[
                    Text(
                      text.count == 0
                          ? '未识别到文字，请尝试更清晰的图片。'
                          : '识别到 ${text.count} 行，请对照原图核对。',
                    ),
                    if (text.uncertain > 0)
                      Text('其中 ${text.uncertain} 行置信度较低。'),
                    const Text('五分钟后清空。手动复制的内容会留在剪贴板。'),
                    const SizedBox(height: 10),
                    if (text.text.isNotEmpty)
                      SelectableText(
                        text.text,
                        key: const ValueKey('vision-extracted'),
                      ),
                  ],
                ] else if (review == null && reply == null) ...[
                  TextField(
                    key: const ValueKey('vision-question'),
                    controller: prompt,
                    readOnly: busy != null,
                    minLines: 1,
                    maxLines: 4,
                    autocorrect: false,
                    enableSuggestions: false,
                    decoration: InputDecoration(
                      labelText: '图片问题',
                      hintText: 'What do you see?',
                      counterText: '$length / 512 UTF-8 字节',
                      border: const OutlineInputBorder(),
                    ),
                    onChanged: (_) => setState(() {}),
                  ),
                  FilledButton(
                    key: const ValueKey('vision-preview'),
                    onPressed:
                        busy == null &&
                            prompt.text.trim().isNotEmpty &&
                            length <= 512
                        ? prepare
                        : null,
                    child: const Text('核对本次问答'),
                  ),
                ] else ...[
                  SelectableText(
                    prompt.text,
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  const SizedBox(height: 12),
                  if (reply != null) ...[
                    SelectableText(
                      reply.text,
                      key: const ValueKey('vision-answer'),
                    ),
                    const SizedBox(height: 10),
                    Text(
                      '输入 ${reply.inputTokens} · 输出 ${reply.outputTokens} tokens · 五分钟后清空',
                    ),
                    TextButton(
                      onPressed: () {
                        expiry?.cancel();
                        setState(() {
                          answer = null;
                          prompt.clear();
                        });
                      },
                      child: const Text('用此图重新提问'),
                    ),
                  ] else if (busy == null) ...[
                    const Text('只使用上方图片快照和问题，批准在两分钟内有效。'),
                    Wrap(
                      spacing: 8,
                      children: [
                        TextButton(
                          onPressed: () {
                            expiry?.cancel();
                            unawaited(revoke(review!.ticket));
                            setState(() => review = null);
                          },
                          child: const Text('修改问题'),
                        ),
                        FilledButton(
                          key: const ValueKey('vision-send'),
                          onPressed: submit,
                          child: const Text('仅批准本次识别'),
                        ),
                      ],
                    ),
                  ],
                ],
              ],
            ],
            if (busy != null) ...[
              const SizedBox(height: 12),
              const LinearProgressIndicator(),
              Text(busy!),
            ],
            if (notice != null)
              Text(notice!, key: const ValueKey('vision-note')),
          ],
        ),
      ),
      actions: [
        if (busy != null)
          TextButton(
            key: const ValueKey('vision-cancel'),
            onPressed: () => setState(() {
              clear();
              notice = '已取消等待，已清空本次视图。';
            }),
            child: const Text('取消'),
          ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('关闭'),
        ),
      ],
    );
  }
}
