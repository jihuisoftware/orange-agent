import 'package:flutter/material.dart';

import 'src/rust/api/owned_node.dart';
import 'src/rust/api/host.dart' show BridgeError;

/// Reads only the local bookmark until the owner explicitly asks to
/// register, fetch the approved route, switch or revoke.
class OwnedNetworkLink extends StatefulWidget {
  const OwnedNetworkLink({
    super.key,
    required this.handle,
    required this.peer,
    required this.busy,
    required this.run,
  });
  final String handle, peer;
  final bool busy;
  final Future<void> Function(Future<void> Function(int)) run;
  @override
  State<OwnedNetworkLink> createState() => _Link();
}

class _Link extends State<OwnedNetworkLink> {
  bool _loaded = false;
  String? _notice, _confirm;
  NetworkLink? _link;
  int _epoch = 0;

  Future<void> _read() async {
    final ticket = ++_epoch;
    try {
      final link = await readOwnedLink(
        handle: widget.handle,
        peer: widget.peer,
      );
      if (!mounted || ticket != _epoch) return;
      setState(() {
        _link = link;
        _loaded = true;
        _confirm = null;
      });
    } catch (_) {
      if (mounted && ticket == _epoch) {
        setState(() {
          _loaded = false;
          _notice = '无法读取本地网络登记。';
        });
      }
    }
  }

  Future<void> _verifyReceipt(NetworkLink link) async {
    if (widget.busy || link.state != 'revoking') return;
    final handle = widget.handle, peer = widget.peer;
    var value = '';
    final receipt = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('核对撤销回执'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('中继已关闭时，可粘贴协调器签发的回执。本机只核对这次撤销，保留局域网配对。'),
            const SizedBox(height: 12),
            TextField(
              key: const ValueKey('withdrawal-receipt'),
              autofocus: true,
              autocorrect: false,
              enableSuggestions: false,
              maxLength: 256,
              decoration: const InputDecoration(labelText: '撤销回执'),
              onChanged: (s) => value = s.trim(),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, value),
            child: const Text('在本机核对'),
          ),
        ],
      ),
    );
    if (receipt == null ||
        !mounted ||
        widget.busy ||
        handle != widget.handle ||
        peer != widget.peer ||
        _link?.requestId != link.requestId ||
        _link?.state != 'revoking') {
      return;
    }
    await widget.run((_) async {
      String message;
      try {
        await confirmOwnedWithdrawal(
          handle: handle,
          peer: peer,
          requestId: link.requestId,
          receipt: receipt,
        );
        message = '已核实网络登记撤销，原局域网配对保留。';
      } catch (e) {
        message = e is BridgeError && e.code == 'NETWORK_RECEIPT_INVALID'
            ? '回执无效或属于其他登记。本机仍保持阻断。'
            : '未能核实撤销，请检查当前登记。';
      }
      if (!mounted || widget.handle != handle || widget.peer != peer) return;
      setState(() => _notice = message);
      await _read();
    });
  }

  void _act(String name) {
    if (widget.busy || !_loaded) return;
    if (name != 'refresh' && _confirm != name) {
      setState(() {
        _confirm = name;
        _notice = null;
      });
      return;
    }
    final before = _link;
    final handle = widget.handle, peer = widget.peer;
    setState(() {
      _confirm = null;
      _notice = null;
    });
    widget.run((_) async {
      if (!mounted) return;
      String message;
      try {
        switch (name) {
          case 'register':
            await requestOwnedLink(handle: handle, peer: peer, confirmed: true);
            message = '已提交登记。请在提供方核对请求编号并批准。';
          case 'refresh':
            await refreshOwnedLink(handle: handle, peer: peer);
            message = '已通过原配对核对。';
          case 'activate':
            final b = before!;
            await activateReviewedLinkV2(
              allowCandidateExchange: b.adaptiveNode != null,
              handle: handle,
              peer: peer,
              requestId: b.requestId,
              bindingId: b.bindingId!,
              reviewDigest: b.reviewDigest!,
              confirmed: true,
            );
            message = '已核对原设备身份。可在项目与会话中选择模型。';
          case 'direct':
          case 'relay':
            final b = before!;
            final selected = await selectOwnedPath(
              handle: handle,
              peer: peer,
              requestId: b.requestId,
              reviewDigest: b.reviewDigest!,
              direct: name == 'direct',
              confirmed: true,
            );
            message = selected.directActive
                ? '已选择私网直连。尚未发送请求。'
                : '已选择指定中继。尚未发送请求。';
          case 'withdraw':
            await withdrawOwnedLink(
              handle: handle,
              peer: peer,
              requestId: before!.requestId,
              confirmed: true,
            );
            message = '网络登记已撤销，保留原局域网配对。';
          default:
            return;
        }
      } catch (e) {
        message = switch (e is BridgeError ? e.code : '') {
          'NETWORK_WITHDRAWN' => '登记已失效，未更改原局域网配对。',
          'NETWORK_REVOCATION_PENDING' =>
            '已在本机阻断，尚未收到撤销确认。网络恢复后可点“核对撤销”。未启用中继时需连接原局域网。',
          'OWNED_NOT_FOUND' => '未发现此登记，请核对节点版本和登记编号。',
          'OWNED_DENIED' => '设备拒绝登记，请确认机主已开放登记窗口。',
          'NETWORK_LINK_PENDING' => '对端尚未就绪，请核对机主授权与中继状态。',
          _ => '没有确认变更。请检查原配对和网络状态，不要重复发送任务。',
        };
      }
      if (!mounted) return;
      setState(() => _notice = message);
      await _read();
    });
  }

  Widget button(String action, String label) => OutlinedButton(
    key: ValueKey('link-$action'),
    onPressed: widget.busy ? null : () => _act(action),
    child: Text(label),
  );

  @override
  Widget build(BuildContext context) {
    final link = _link;
    return ExpansionTile(
      tilePadding: EdgeInsets.zero,
      key: const ValueKey('owned-network'),
      title: const Text('Orange Network · 跨网实验'),
      subtitle: Text(switch (link?.state) {
        'active' when link?.adaptiveNode != null =>
          switch (link?.observedPath) {
            'direct' => '自动选路 · 最近连接为直连',
            'relay' => '自动选路 · 最近连接为中继',
            _ => '自动选路 · 直连或指定中继',
          },
        'active' => link!.directActive ? '单条推理使用私网直连' : '单条推理使用指定中继',
        'revoking' => '已阻断，撤销待核对',
        'requesting' || 'pending' => '等待机主确认',
        'offered' || 'activating' => '待核对中继和身份',
        _ => '需通过原局域网配对登记',
      }),
      onExpansionChanged: (v) {
        if (v) {
          _read();
        } else {
          _confirm = null;
        }
      },
      expandedCrossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text('仅适用于已配置协调器和专属中继的个人节点。发送的文本可包含你选中的历史问答、文档段落或代码片段。跨网授权不会开放目录或远程执行工具。'),
        if (_notice case final info?) Text(info),
        if (!_loaded)
          TextButton(onPressed: _read, child: const Text('读取本机状态'))
        else if (link == null)
          const Text('先请机主开放五分钟登记窗口。只会通过原连接发送设备标识与新公钥。')
        else ...[
          SelectableText('请求编号 ${link.requestId}\n本机公钥 ${link.caller}'),
          if (link.node != null) SelectableText('节点公钥 ${link.node}'),
          if (link.relay != null)
            SelectableText('中继 ${link.relay}\n协调器 ${link.coordinator}'),
          if (link.adaptiveNode != null) ...[
            SelectableText(
              '本机接口 ${link.adaptiveCaller} · 设备接口 ${link.adaptiveNode}',
            ),
            const Text('自动选路会向已配对设备提供网络候选地址，双方可能看到对方的公网 IP。只在本次授权的直连与指定中继间切换。'),
            if (link.state == 'active')
              TextButton(
                onPressed: widget.busy ? null : _read,
                child: const Text('查看最近连接'),
              ),
          ],
          if (link.directNode != null)
            SelectableText('可选私网直连　${link.directCaller} → ${link.directNode}'),
        ],
        if (_confirm != null) ...[
          Text(switch (_confirm) {
            'register' => '确认向这台已配对设备登记本机？',
            'activate' when link?.adaptiveNode != null =>
              '请核对设备公钥、协调器、中继和本地接口。确认允许双方交换地址并自动选择传输路径？切换连接不会重新提交任务。',
            'activate' => '请从可信渠道逐项核对中继和公钥。启用后单条任务只使用该中继，连接失败不自动改走局域网。',
            'direct' => '请核对两端私网地址。单条推理内容将直接发送给此节点，授权仍经指定中继。连接失败不会自动改用中继。切换会清除待确认操作，不会重发已有任务。',
            'relay' => '后续单条推理和结果查询改经指定中继。切换会清除待确认操作，不会重发已有任务。',
            _ => '撤销这台设备的网络登记？这会停止使用中继及已启用的直连，不会取消已提交的任务或删除局域网配对。',
          }),
          Wrap(
            spacing: 8,
            children: [
              TextButton(
                onPressed: () => setState(() => _confirm = null),
                child: const Text('取消'),
              ),
              button(_confirm!, switch (_confirm) {
                'activate' =>
                  link?.adaptiveNode != null ? '同意交换地址并启用自动选路' : '核对无误，启用中继',
                'register' => '确认登记',
                'direct' => '核对无误，切换直连',
                'relay' => '切换到指定中继',
                _ => '确认撤销网络登记',
              }),
            ],
          ),
        ] else if (_loaded)
          Wrap(
            spacing: 8,
            children: [
              if (link == null)
                button('register', '登记此设备')
              else ...[
                if (link.state == 'active' &&
                    link.directNode != null &&
                    link.reviewDigest != null)
                  link.directActive
                      ? button('relay', '改用指定中继')
                      : button('direct', '改用私网直连'),
                if (link.state != 'revoking') button('refresh', '从原连接核对'),
                if ((link.state == 'offered' || link.state == 'activating') &&
                    link.bindingId != null &&
                    link.reviewDigest != null)
                  button(
                    'activate',
                    link.adaptiveNode != null ? '核对自动选路' : '使用指定中继',
                  ),
                if (link.state == 'revoking' && link.relay != null)
                  TextButton(
                    key: const ValueKey('link-receipt'),
                    onPressed: widget.busy ? null : () => _verifyReceipt(link),
                    child: const Text('已有撤销回执'),
                  ),
                button(
                  'withdraw',
                  link.state == 'revoking' ? '核对撤销' : '撤销网络登记',
                ),
              ],
            ],
          ),
      ],
    );
  }
}
