import 'package:flutter/material.dart';

import 'personal_identity.dart';
import 'ledger_amount.dart';
import 'src/rust/api/host.dart' show BridgeError;
import 'src/rust/api/personal_supply.dart';

const _states = {
  'ready_auto': '自动模式 · 交流电与空闲条件满足',
  'ready_manual': '手动模式 · 仅允许下一次接单',
  'ready_continuous': '持续模式 · 已允许接单',
  'user_active': '未达到空闲时长',
  'on_battery': '未接交流电',
  'idle_unavailable': '空闲检测不可用，自动接单已阻止',
  'power_unavailable': '供电检测不可用，自动接单已阻止',
  'manual_wait': '手动模式 · 等待本机单次授权',
  'busy': '正在处理任务',
  'checking': '正在重新核对本机条件',
  'stale': '本机报告过期或连接已变化',
  'legacy': '旧版 Worker 未报告本机接单条件',
};
const _week = ['一', '二', '三', '四', '五', '六', '日'];

String _clock(int minute) =>
    '${(minute ~/ 60).toString().padLeft(2, "0")}:${(minute % 60).toString().padLeft(2, "0")}';

int? _time(String text, {bool end = false}) {
  if (end && text == '24:00') return 1440;
  if (!RegExp(r'^(?:[01][0-9]|2[0-3]):[0-5][0-9]$').hasMatch(text)) return null;
  return int.parse(text.substring(0, 2)) * 60 + int.parse(text.substring(3));
}

String _describe(int days, String zone, int start, int end) {
  if (days == 0) return '不限接单时段';
  final selected = [
    for (var d = 0; d < 7; d++)
      if ((days & (1 << d)) != 0) _week[d],
  ];
  return '${days == 127 ? "每天" : "周${selected.join("、")}"} · ${_clock(start)} 至 ${end < start ? "次日 " : ""}${_clock(end)} · $zone';
}

/// The parent owns expiry, account isolation, authorization and all writes.
/// This editor is replaced when the node or schedule revision changes.
class ContributionSettings extends StatefulWidget {
  const ContributionSettings({
    super.key,
    required this.device,
    required this.person,
    required this.handle,
    required this.pairing,
    required this.busy,
    required this.onInvalid,
    required this.onWindow,
    required this.onFloor,
  });
  final SupplyDevice device;
  final PersonalIdentity person;
  final String handle;
  final String pairing;
  final bool busy;
  final ValueChanged<String> onInvalid;
  final ValueChanged<SupplyWindowUpdate> onWindow;
  final ValueChanged<SupplyFloorUpdate> onFloor;
  @override
  State<ContributionSettings> createState() => _Editor();
}

class _Editor extends State<ContributionSettings> {
  final _zone = TextEditingController();
  final _start = TextEditingController();
  final _end = TextEditingController();
  final _first = TextEditingController();
  final _output = TextEditingController();
  int _days = 0;
  int _ticket = 0;
  bool _editingWindow = false;
  bool _fetching = false;
  SupplyWindowUpdate? _window;
  SupplyFloorUpdate? _floor;
  SupplyRates? _rates;
  SupplyRate? _rate;
  String? _error;
  bool get busy => widget.busy || _fetching;
  String get id => widget.device.nodeId;

  @override
  void dispose() {
    for (final c in [_zone, _start, _end, _first, _output]) {
      c.dispose();
    }
    super.dispose();
  }

  void _clear() {
    _ticket++;
    _fetching = false;
    _editingWindow = false;
    _window = null;
    _floor = null;
    _error = null;
    _rate = null;
    _rates = null;
    for (final c in [_zone, _start, _end, _first, _output]) {
      c.clear();
    }
  }

  void _edit() {
    final view = widget.device.settings!;
    setState(() {
      _clear();
      _editingWindow = true;
      _days = view.days == 0 ? 127 : view.days;
      _start.text = view.days == 0 ? '22:00' : _clock(view.startMinute);
      _end.text = view.days == 0 ? '07:00' : _clock(view.endMinute);
      _zone.text = view.zone;
    });
  }

  void _preview({bool disable = false}) {
    final zone = disable ? 'UTC' : _zone.text.trim();
    final start = disable ? 0 : _time(_start.text);
    final end = disable ? 0 : _time(_end.text, end: true);
    if (!disable && _days == 0) {
      setState(() => _error = '请至少选择一个开始日。');
      return;
    }
    if (zone.length > 80 ||
        (zone != 'UTC' &&
            !RegExp(r'^[A-Za-z][A-Za-z_0-9+-]*(/[A-Za-z_0-9+-]+)+$')
                .hasMatch(zone))) {
      setState(() => _error = '请输入 UTC 或地区时区，例如 Asia/Shanghai。');
      return;
    }
    if (start == null || end == null || (!disable && start == end)) {
      setState(() => _error = '请使用 24 小时制，例如 22:00。起止时间需要不同。');
      return;
    }
    setState(() {
      _error = null;
      _window = SupplyWindowUpdate(
        nodeId: id,
        nodeVersion: widget.device.nodeVersion,
        expectedRevision: widget.device.settings!.revision,
        zone: zone,
        days: disable ? 0 : _days,
        startMinute: start,
        endMinute: end,
      );
    });
  }

  Future<void> _load(String kind, [String? after]) async {
    if (busy) return;
    setState(() {
      _clear();
      _fetching = true;
    });
    final ticket = _ticket;
    try {
      final result = await readSupplyRates(
        handle: widget.handle,
        pairingHandle: widget.pairing,
        nodeId: id,
        modality: kind,
        after: after,
      ).timeout(const Duration(seconds: 6));
      if (!mounted || ticket != _ticket) return;
      if (result.userId != widget.person.userId ||
          result.ownerId != widget.person.ownerId) {
        widget.onInvalid(accountConflict);
        return;
      }
      if (result.nodeId != id ||
          result.nodeVersion != widget.device.nodeVersion ||
          result.modality != kind) {
        setState(() => _error = '设备版本已变化，请刷新设备。');
        return;
      }
      setState(() => _rates = result);
    } catch (e) {
      if (!mounted || ticket != _ticket) return;
      if (e is BridgeError &&
          {
            'ACCOUNT_KEY_INACTIVE',
            'ACCOUNT_SCOPE_DENIED',
            'JOB_LOGIN_EXPIRED',
          }.contains(e.code)) {
        widget.onInvalid('设置授权已失效，请重新登录。');
      } else {
        setState(() => _error = '未能核对当前报价，请重新查询。');
      }
    } finally {
      if (mounted && ticket == _ticket) setState(() => _fetching = false);
    }
  }

  void _reviewRate(SupplyRate rate) {
    final kind = _rates!.modality;
    final first = ledgerInput(_first.text);
    final output = kind == 'text' ? ledgerInput(_output.text) : '0';
    if (first == null || output == null) {
      setState(
        () => _error = usdSandbox
            ? '最低净价请输入非负美元金额，最多六位小数。'
            : '最低净价必须为非负整数，不带小数或前导零。',
      );
      return;
    }
    setState(() {
      _error = null;
      _floor = SupplyFloorUpdate(
        nodeId: id,
        nodeVersion: widget.device.nodeVersion,
        profile: rate.profile,
        expectedRevision: rate.revision,
        priceVersion: rate.priceVersion,
        modality: kind,
        minimumFirst: first,
        minimumOutput: output,
      );
    });
  }

  Widget _field(
    String k,
    TextEditingController c,
    String label, {
    bool number = false,
  }) => TextField(
    key: ValueKey('gate-$k-$id'),
    controller: c,
    enabled: !busy,
    keyboardType: number
        ? TextInputType.numberWithOptions(decimal: usdSandbox)
        : TextInputType.text,
    autocorrect: false,
    enableSuggestions: false,
    decoration: InputDecoration(labelText: label),
  );

  Widget _cancel() =>
      TextButton(onPressed: () => setState(_clear), child: const Text('取消设置'));

  Widget _windowEditor(SupplySettings s) {
    final pending = _window;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (pending != null) ...[
          Text(
            '确认更改 $id 的接单时段？\n${_describe(pending.days, pending.zone, pending.startMinute, pending.endMinute)}',
          ),
          const Text('放宽时段后设备可能接到新任务。已暂停的设备仍需手动恢复。'),
          FilledButton(
            key: ValueKey('gate-save-$id'),
            onPressed: busy ? null : () => widget.onWindow(pending),
            child: const Text('确认接单时段'),
          ),
        ] else ...[
          const Text('选择开始日。结束时刻不接新单，早于开始时刻表示跨午夜。'),
          Wrap(
            spacing: 6,
            children: [
              for (int d = 0; d < 7; d++)
                FilterChip(
                  label: Text('周${_week[d]}'),
                  selected: (_days & (1 << d)) != 0,
                  onSelected: busy
                      ? null
                      : (_) => setState(() => _days ^= 1 << d),
                ),
            ],
          ),
          _field('zone', _zone, '时区，例如 Asia/Shanghai'),
          Wrap(
            spacing: 14,
            children: [
              SizedBox(width: 164, child: _field('from', _start, '开始时间')),
              SizedBox(width: 164, child: _field('until', _end, '结束时间')),
            ],
          ),
          const Text('指定时区的夏令时跳过的分钟不补算，重复的分钟两次都适用。'),
          Wrap(
            spacing: 10,
            children: [
              OutlinedButton(
                onPressed: busy ? null : () => _preview(),
                key: ValueKey('gate-review-$id'),
                child: const Text('核对时段'),
              ),
              if (s.days != 0)
                TextButton(
                  onPressed: busy ? null : () => _preview(disable: true),
                  child: const Text('取消时段限制'),
                ),
            ],
          ),
        ],
        _cancel(),
      ],
    );
  }

  Widget _offer(SupplyRate item, bool text) {
    final pending = _floor;
    final fee =
        '${item.feeBps ~/ 100}.${(item.feeBps % 100).toString().padLeft(2, "0")}';
    final price = text
        ? '输入 ${ledgerValue(item.firstRate)} / 输出 ${ledgerValue(item.outputRate)}'
        : '每分钟 ${ledgerValue(item.firstRate)}';
    final minimum = text
        ? '输入 ${ledgerValue(item.minimumFirst)} / 输出 ${ledgerValue(item.minimumOutput)}'
        : '每分钟 ${ledgerValue(item.minimumFirst)}';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('模型 ${item.model} · 配置 ${item.profile}'),
        Text('报价 ${item.priceVersion} · 平台费 $fee%'),
        Text('挂牌价 $price · 最低净价 $minimum'),
        Text(item.meets ? '扣费后符合最低价' : '扣费后低于最低价，拒绝新单'),
        if (_rate == null)
          TextButton(
            key: ValueKey('gate-rate-$id-${item.priceVersion}'),
            onPressed: busy
                ? null
                : () {
                    setState(() {
                      _rate = item;
                      _first.text = ledgerEdit(item.minimumFirst);
                      _output.text = ledgerEdit(item.minimumOutput);
                      _error = null;
                    });
                  },
            child: const Text('编辑最低净价'),
          )
        else if (_rate == item) ...[
          if (pending == null) ...[
            _field('first', _first, text ? '输入每千单位' : '每分钟', number: true),
            if (text) _field('output', _output, '输出每千单位', number: true),
            TextButton(
              key: ValueKey('gate-rate-review-$id'),
              onPressed: busy ? null : () => _reviewRate(item),
              child: const Text('核对净价'),
            ),
          ] else ...[
            Text(
              '确认修改 $id 上 ${item.profile} 的最低净价？\n${text ? "输入 ${ledgerEdit(pending.minimumFirst)} / 输出 ${ledgerEdit(pending.minimumOutput)}（每千单位）" : "每分钟 ${ledgerEdit(pending.minimumFirst)}"} $inputUnit',
            ),
            const Text('同设备、同执行配置、同计费单位的报价都受影响。已开始的任务不会改价。'),
            FilledButton(
              key: ValueKey('gate-rate-save-$id'),
              onPressed: busy ? null : () => widget.onFloor(pending),
              child: const Text('确认最低净价'),
            ),
          ],
          _cancel(),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.device.settings!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('本机条件 · ${_states[s.localState] ?? "状态未知"}'),
        Text(
          '${_describe(s.days, s.zone, s.startMinute, s.endMinute)} · ${s.windowOpen ? "时段开放" : "时段外"}',
        ),
        if (widget.device.nodeState != 'revoked') ...[
          if (!_editingWindow && _rate == null)
            Wrap(
              spacing: 10,
              children: [
                OutlinedButton(
                  key: ValueKey('gate-edit-$id'),
                  onPressed: busy ? null : _edit,
                  child: const Text('编辑接单时段'),
                ),
                TextButton(
                  key: ValueKey('gate-text-$id'),
                  onPressed: busy ? null : () => _load('text'),
                  child: const Text('文本净价'),
                ),
                TextButton(
                  key: ValueKey('gate-audio-$id'),
                  onPressed: busy ? null : () => _load('transcription'),
                  child: const Text('转写净价'),
                ),
              ],
            ),
          if (_editingWindow) _windowEditor(s),
          if (_fetching) const LinearProgressIndicator(),
          if (_rates case final rates?) ...[
            Text(
              rates.modality == 'text'
                  ? '单位为$inputUnit / 每千 Token，输入和输出分别核对。'
                  : '单位为$inputUnit / 分钟。',
            ),
            if (rates.data.isEmpty) const Text('当前没有启用的报价。'),
            for (final rate in rates.data)
              if (_rate == null || _rate == rate)
                _offer(rate, rates.modality == 'text'),
            if (_rate == null && rates.nextCursor != null)
              TextButton(
                onPressed: busy
                    ? null
                    : () => _load(rates.modality, rates.nextCursor),
                child: const Text('下一页报价'),
              ),
          ],
          if (_error case final error?) Text(error),
        ],
      ],
    );
  }
}
