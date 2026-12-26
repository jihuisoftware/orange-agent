import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';

import 'mission_driver.dart' show missionMessage;
import 'src/rust/api/collaboration.dart';

/// Deliberately keeps the unconfirmed picks only while this revision is open.
class MissionMergePicker extends StatefulWidget {
  const MissionMergePicker({
    super.key,
    required this.handle,
    required this.mission,
    required this.current,
    required this.locked,
    required this.accept,
    required this.keepOriginal,
  });
  final String handle;
  final Mission mission;
  final bool Function() current;
  final bool locked;
  final ValueChanged<MissionResolution> accept;
  final Widget keepOriginal;

  @override
  State<MissionMergePicker> createState() => _Picker();
}

class _Picker extends State<MissionMergePicker> with WidgetsBindingObserver {
  List<MissionField> fields = const [];
  final selected = <String, MissionPick>{};
  int position = 0, epoch = 0;
  String? notice;
  bool busy = false;
  MissionResolution? proposal;

  bool get live => mounted && widget.current();
  bool get locked => widget.locked || busy;
  Mission get mission => widget.mission;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (mounted && state != AppLifecycleState.resumed) setState(clear);
  }

  void clear() {
    ++epoch;
    fields = const [];
    position = 0;
    selected.clear();
    busy = false;
    proposal = null;
    notice = null;
  }

  Future<void> inspect({bool preview = false}) async {
    if (locked || !live) return;
    final n = ++epoch;
    setState(() {
      busy = true;
      notice = null;
    });
    try {
      if (!preview) {
        final fresh = await missionMergeFields(
          handle: widget.handle,
          id: mission.id,
          revision: mission.revision,
        );
        if (!live || epoch != n) return;
        if (fresh.isEmpty || fresh.any((g) => g.options.isEmpty)) {
          throw const FormatException();
        }
        setState(() => fields = fresh);
      } else {
        final picks = [for (final group in fields) selected[group.name]!];
        final fresh = await previewMissionMerge(
          handle: widget.handle,
          id: mission.id,
          revision: mission.revision,
          picks: picks,
        );
        if (!live || epoch != n) return;
        if (fresh.reviewRevision != mission.revision ||
            !listEquals(fresh.picks, picks) ||
            fresh.output.isEmpty ||
            fresh.digest.isEmpty) {
          throw const FormatException();
        }
        setState(() => proposal = fresh);
      }
    } catch (e) {
      if (live && n == epoch) setState(() => notice = missionMessage(e));
    } finally {
      if (mounted && n == epoch) setState(() => busy = false);
    }
  }

  void move(int index) {
    setState(() {
      position = index;
      proposal = null;
      notice = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final group = fields.isEmpty ? null : fields[position];
    final candidate = proposal;
    final last = position == fields.length - 1;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (busy) const LinearProgressIndicator(),
        if (notice != null) Text(notice!),
        if (group == null) ...[
          OutlinedButton.icon(
            key: const ValueKey('mission-merge-open'),
            onPressed: locked ? null : () => inspect(),
            icon: const Icon(Icons.merge),
            label: const Text('逐项选择分支结果'),
          ),
          widget.keepOriginal,
        ] else if (candidate == null) ...[
          Text(
            '分歧 ${position + 1} / ${fields.length} · ${group.name}',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          Text(
            group.current == null
                ? '定稿中没有单独一行，将在末尾追加。'
                : '原定稿值　${group.current}',
          ),
          const Text('选择一条原值。只在本机合并，不改动各角色的原始回答。'),
          RadioGroup<MissionPick>(
            groupValue: selected[group.name],
            onChanged: (pick) {
              if (!live || locked || pick == null) return;
              setState(() {
                selected[group.name] = pick;
                notice = null;
              });
            },
            child: Column(
              children: [
                for (final option in group.options)
                  RadioListTile<MissionPick>(
                    key: ValueKey(option.source),
                    value: option.source,
                    enabled: !locked,
                    contentPadding: EdgeInsets.zero,
                    title: Text(option.value),
                    subtitle: Text(
                      '${option.source.slot} · 第 ${option.source.line} 行',
                    ),
                  ),
              ],
            ),
          ),
          Wrap(
            spacing: 8,
            children: [
              if (position > 0)
                OutlinedButton(
                  onPressed: locked ? null : () => move(position - 1),
                  child: const Text('上一项'),
                ),
              FilledButton(
                key: const ValueKey('mission-merge-next'),
                onPressed: locked || !selected.containsKey(group.name)
                    ? null
                    : () {
                        if (last) {
                          inspect(preview: true);
                        } else {
                          move(position + 1);
                        }
                      },
                child: Text(last ? '预览合并结果' : '下一项'),
              ),
            ],
          ),
        ] else ...[
          Text('合并预览', style: Theme.of(context).textTheme.titleMedium),
          for (final pick in candidate.picks)
            TextButton(
              onPressed: locked
                  ? null
                  : () => move(fields.indexWhere((f) => f.name == pick.field)),
              child: Text('${pick.field} ← ${pick.slot} 第 ${pick.line} 行 · 修改'),
            ),
          ExpansionTile(
            title: const Text('对照原定稿'),
            children: [SelectableText(mission.progress.last.output!)],
          ),
          SelectableText(
            candidate.output,
            key: const ValueKey('mission-merge-text'),
          ),
          const Text('只处理同名字段。请核对正文中的金额、事实和结论是否一致。'),
          FilledButton(
            key: const ValueKey('mission-merge-accept'),
            onPressed: locked
                ? null
                : () {
                    if (live && candidate == proposal) widget.accept(candidate);
                  },
            child: const Text('保存合并结果并验收'),
          ),
        ],
        if (group != null)
          TextButton(
            onPressed: locked ? null : () => setState(clear),
            child: const Text('放弃本次选择'),
          ),
      ],
    );
  }
}
