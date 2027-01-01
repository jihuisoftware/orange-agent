part of 'project_report_panel.dart';

/// Drives one host-authorized step at a time. No editor token, shell command,
/// remote model, or write operation can be supplied to this API.
extension _DiagnosisDriver on _DeskState {
  Future<void> diagnose({bool previewOnly = false, bool cancel = false}) async {
    final previous = diagnosis;
    final project = linkedProject;
    final desk = session;
    if (previous == null ||
        project == null ||
        desk == null ||
        plan != null ||
        confirming ||
        busy != null ||
        away) {
      return;
    }
    final ticket = advanceEpoch();
    final handle = widget.handle, workspace = scope;
    bool current() =>
        live(ticket) &&
        !away &&
        widget.handle == handle &&
        session == desk &&
        scope == workspace &&
        project == linkedProject &&
        plan == null;
    bool active() => current() && !pauseDiagnosis;
    timer?.cancel();
    updateDiagnosis(() {
      diagnosing = true;
      pauseDiagnosis = false;
      busy = cancel ? '正在结束剩余步骤' : '正在核对原会话和目录授权';
      note = null;
      reviewed.clear();
    });
    Future<ProjectDiagnosisView> step(
      String action, {
      String patch = '',
    }) async {
      if (!current()) throw StateError('inactive');
      final old = diagnosis!;
      final next = await projectDiagnosis(
        handle: handle,
        scope: workspace,
        session: desk.id,
        action: action,
        expected: old.revision,
        reviewed: action == 'check' || action == 'cancel'
            ? ''
            : result!.fingerprint,
        patch: patch,
      );
      if (!current() ||
          next.revision == old.revision ||
          (action != 'check' && next.id != old.id)) {
        throw StateError('changed');
      }
      updateDiagnosis(() {
        diagnosis = next;
        if (next.report case final report?) {
          result = report;
          agentTrace.add(
            action == 'check'
                ? '原始检查 · 通过 ${report.passed}，失败 ${report.failed}${next.stage == "compiler" ? "，编译未通过" : ""}'
                : '候选验证 · ${next.trials} 次试验 · ${report.phase == "proposed" ? "通过" : "未通过"}',
          );
        }
      });
      return next;
    }

    try {
      if (cancel) {
        await step('cancel');
        note = '已结束自动推进。原测试与文件未改动。';
        return;
      }
      var next = previous;
      if (next.stage == 'idle' ||
          next.stage == 'cancelled' ||
          next.stage == 'passed' ||
          next.stage == 'manual' ||
          next.stage == 'review') {
        updateDiagnosis(() {
          busy = '第 1 步 · 在本机隔离副本运行原测试';
          sourceRetry = null;
          result = null;
        });
        next = await step('check');
      }
      if (!active()) return;
      if (next.stage == 'passed') {
        note = '原测试已通过，无需生成或写入补丁。';
        return;
      }
      if (next.stage == 'compiler') {
        final report = result!;
        updateDiagnosis(() => busy = '正在核对编译器指向的源码');
        final edits = await prepareCompilerDrafts(
          handle: handle,
          project: project,
          scope: workspace,
          session: desk.id,
          report: report,
          current: active,
        );
        if (!active()) return;
        if (edits.isEmpty) {
          await step('cancel');
          note = '无法唯一定位可自动修改的源码。请查看编译诊断，手动修订。';
          return;
        }
        final patch = jsonEncode([
          for (final e in edits.entries)
            {'key': e.key, 'before': e.value.before, 'after': e.value.after},
        ]);
        sourceRetry = patch;
        if (previewOnly) {
          // An editable draft is handed to the existing manual approval path.
          await step('cancel');
          note = '已准备 ${edits.length} 份可编辑草稿。核对后可在隔离副本中验证。';
          return;
        }
        updateDiagnosis(() => busy = '第 2 步 · 隔离编译并验证 ${edits.length} 份草稿');
        next = await step('patch_sources', patch: patch);
      } else if (next.stage == 'search') {
        if (previewOnly) {
          note = '已定位原测试失败，尚未尝试修改。可继续隔离修复或手动修订。';
          return;
        }
        updateDiagnosis(() => busy = '第 2 步 · 按原测试定位表达式并在隔离副本复测');
        next = await step('repair');
      }
      if (!current()) return;
      note = next.stage == 'review'
          ? '隔离复测通过。请逐文件核对差异，原件尚未写入。'
          : '未找到全部通过的候选，已停止。请查看原诊断，原件未改动。';
    } catch (_) {
      if (!current()) return;
      if (pauseDiagnosis && result != null) return;
      try {
        final fresh = await projectDiagnosis(
          handle: handle,
          scope: workspace,
          session: desk.id,
          action: 'inspect',
          expected: '',
          reviewed: '',
          patch: '',
        );
        if (!current()) return;
        diagnosis = fresh;
        if (fresh.stage == 'unknown') result = null;
        note = '未确认本次诊断，未自动重试。请核对原任务与工程版本。';
      } catch (_) {
        if (!current()) return;
        release(handle);
        updateDiagnosis(() => note = '权限或会话已变化，请重新连接原工程。');
      }
    } finally {
      if (current()) {
        updateDiagnosis(() {
          busy = null;
          diagnosing = false;
          if (pauseDiagnosis &&
              diagnosis?.stage != 'unknown' &&
              const {'compiler', 'search'}.contains(diagnosis?.stage)) {
            note = '当前步骤已结束，后续步骤已暂停。';
          }
          pauseDiagnosis = false;
        });
        if (result case final report?) monitor(ticket, report.fingerprint);
      }
    }
  }

  Widget diagnosisPanel(ProjectDiagnosisView progress) {
    final active = const {'compiler', 'search'}.contains(progress.stage);
    final resume = active && result?.phase == 'checked';
    final held = progress.stage == 'detached' || active && !resume;
    final pending = progress.stage == 'unknown';
    final wantsCodex = requestsCodexRepair(diagnosisObjective ?? '');
    final frozen = const {'proposed', 'applied'}.contains(result?.phase);
    return Card(
      key: const ValueKey('desk-diagnosis'),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '本机诊断 · Orange',
              style: Theme.of(context).textTheme.titleSmall,
            ),
            if (diagnosisObjective case final objective?)
              Text(objective, maxLines: 3, overflow: TextOverflow.ellipsis),
            if (wantsCodex)
              const Text('先在本机定位失败项。支持设备修复时，展开 Codex 预览，批准后才发送编号片段。'),
            if (progress.id.isNotEmpty)
              Text(
                '${taskLabel(progress.id)} · 已登记 ${progress.steps}/2 步 · ${progress.trials}/${PersonalTool.diagnose.limit} 次候选试验',
              ),
            if (pending)
              const Text('上一步结果待核对，不会重新派发。请核对原助手和任务进度。')
            else if (held)
              const Text('原检查与当前连接不一致。结束旧步骤后可手动核对。')
            else if (!frozen)
              Text(
                '只在本机读取该工程的源码、清单与原测试。最多 ${PersonalTool.diagnose.limit} 次隔离试验，只有通过项增加且无回退才追加一轮修订。不调用模型，不写原件。',
              ),
            if (!pending && !frozen)
              Wrap(
                spacing: 8,
                children: [
                  if (!held)
                    FilledButton.icon(
                      key: const ValueKey('diagnose-project'),
                      icon: const Icon(Icons.troubleshoot),
                      onPressed: () => diagnose(),
                      label: Text(
                        wantsCodex
                            ? '使用 Orange 本机隔离复测'
                            : resume
                            ? '继续隔离修复'
                            : '诊断并隔离复测',
                      ),
                    ),
                  if (held || resume)
                    TextButton(
                      key: const ValueKey('diagnose-end'),
                      onPressed: () => diagnose(cancel: true),
                      child: const Text('结束后续步骤'),
                    )
                  else
                    OutlinedButton(
                      key: const ValueKey('diagnose-only'),
                      onPressed: () => diagnose(previewOnly: true),
                      child: const Text('仅诊断'),
                    ),
                ],
              ),
          ],
        ),
      ),
    );
  }
}
