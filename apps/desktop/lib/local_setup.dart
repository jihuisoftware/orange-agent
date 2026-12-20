import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'model_controller.dart';
import 'src/rust/api/host.dart';

/// Snapshots only. No new model selection, file grant or process launch.
class LocalSetup extends StatefulWidget {
  const LocalSetup({
    super.key,
    required this.handle,
    required this.enabled,
    required this.selected,
  });
  final String handle;
  final String? selected;
  final bool enabled;
  @override
  State<LocalSetup> createState() => _LocalSetupState();
}

class _LocalSetupState extends State<LocalSetup> {
  static const files = [ModelController.generalFile, ModelController.coderFile];
  final states = <String, String>{};
  int epoch = 0;
  bool reading = false, choosing = false;
  String? tools;
  bool get busy => reading || choosing;

  @override
  void didUpdateWidget(LocalSetup old) {
    super.didUpdateWidget(old);
    if (widget.handle != old.handle ||
        old.selected != widget.selected ||
        (!widget.enabled && old.enabled)) {
      epoch++;
      states.clear();
      tools = null;
      reading = choosing = false;
    }
  }

  Future<void> checkModels() async {
    if (!widget.enabled || busy) return;
    final n = ++epoch;
    setState(() {
      reading = true;
      states.clear();
    });
    for (final file in files) {
      String result;
      try {
        final snapshot = await inspectLocalModelFile(
          handle: widget.handle,
          file: file,
        );
        result = snapshot.state;
      } catch (_) {
        result = 'unavailable';
      }
      if (!mounted || epoch != n) return;
      setState(() => states[file] = result);
    }
    setState(() => reading = false);
  }

  Future<void> checkTools() async {
    if (busy) return;
    final n = ++epoch;
    setState(() {
      choosing = true;
      tools = null;
    });
    String message;
    try {
      final report = await ModelController.platform
          .invokeMapMethod<String, String>('inspectProjectTools');
      message = toolMessage(report);
    } on PlatformException catch (e) {
      message = e.code == 'PICKER_BUSY' ? '请先完成其他文件选择。' : '未能核对工具，请重新选择。';
    } catch (_) {
      message = '当前环境无法核对本机编程工具。';
    }
    if (!mounted || epoch != n) return;
    setState(() {
      choosing = false;
      tools = message;
    });
  }

  String toolMessage(Map<String, String>? report) {
    if (report == null) return '已取消选择，未核对工具。';
    final file = report['component'] ?? 'Orange-Project';
    if (report['state'] != 'verified') {
      return switch (report['state']) {
        'unsafeDirectory' => '请选择本人可控的本机工具目录，避免云端、共享可写目录和替身。',
        'missing' => '缺少 $file。请选中包含 Orange-Project.command 的完整工具目录。',
        'notExecutable' => '$file 缺少执行权限，请从映像重新复制整个文件夹。',
        'unsafe' => '$file 不是安全的普通文件，请使用原始工具包。',
        'changed' => '核对期间 $file 已变化，请重新核对。',
        'mismatch' => '$file 与本版不匹配，请使用同一映像里的工具。',
        _ => '无法读取 $file，请核对目录权限后重试。',
      };
    }
    final volume = report['volume'] == 'readOnly' ? '当前在只读卷上，请先复制到可写目录。\n' : '';
    final model = switch (report['coder']) {
      'verified' => '默认代码模型已校验，输入 d 可直接配对。',
      'missing' => '未发现默认代码模型。输入 d 后选 y 可手动选择原始 GGUF，选 t 可只运行测试。',
      _ => '默认代码模型无法通过校验。请先检查上述路径的文件，或选 t 只运行测试。',
    };
    return '$volume启动器、工具和离线依赖校验通过。$model';
  }

  Widget row(String file) {
    final state = states[file];
    final heading = file == ModelController.generalFile ? '通用模型' : '代码模型';
    final hint = switch (state) {
      'verified' => '桌面缓存已校验',
      'absent' =>
        file == ModelController.coderFile
            ? widget.selected == file
                  ? '缺少文件，请导入原始 GGUF'
                  : '缺少文件，请切换到代码模型后导入'
            : '缺少文件，可导入或确认下载',
      'staged' => '仅有未完成的暂存，请核对缓存后继续',
      'invalid' => '校验失败，请核对缓存和原文件',
      null => reading ? '核对中…' : '尚未核对',
      _ => '暂时无法读取缓存，请稍后重试',
    };
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '$heading · 0.5B${widget.selected == file ? " · 当前选择" : ""}',
            style: Theme.of(context).textTheme.titleSmall,
          ),
          Text(hint, key: ValueKey('setup-status-$file')),
          SelectableText(file, style: Theme.of(context).textTheme.bodySmall),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => ExpansionTile(
    key: const ValueKey('setup-options'),
    tilePadding: EdgeInsets.zero,
    title: const Text('本机准备检查'),
    subtitle: const Text('核对两个模型和独立编程工具，不切换模型、不联网、不启动服务。'),
    expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      for (final file in files) row(file),
      if (!widget.enabled) const Text('请先检查模型组件，或等待当前操作完成。'),
      OutlinedButton.icon(
        key: const ValueKey('setup-models'),
        onPressed: widget.enabled && !busy ? checkModels : null,
        icon: const Icon(Icons.fact_check_outlined),
        label: Text(reading ? '正在校验文件…' : '核对两个模型'),
      ),
      const Divider(height: 28),
      Text('独立编程工具', style: Theme.of(context).textTheme.titleSmall),
      const Text('将映像中的 Orange-Project 整个文件夹复制到可写目录。工具不会自动使用桌面模型缓存。默认代码模型位置为'),
      const SelectableText(
        'Orange-Project/models/${ModelController.coderFile}',
      ),
      const SizedBox(height: 8),
      OutlinedButton.icon(
        key: const ValueKey('setup-tools'),
        onPressed: busy ? null : checkTools,
        icon: const Icon(Icons.folder_open_outlined),
        label: Text(choosing ? '正在核对工具…' : '选择 Orange-Project 文件夹'),
      ),
      if (tools != null)
        Semantics(
          liveRegion: true,
          child: Text(tools!, key: const ValueKey('setup-tools-status')),
        ),
      const Text('仅反映本次文件检查。未验证 Rust 或 Dart 工具链及实际执行权限。'),
      const SizedBox(height: 12),
    ],
  );
}
