import 'package:flutter/material.dart';

import 'src/rust/api/personal_order.dart';

/// Search stays on this device. Looking up a receipt is a separate decision.
class OrderHistory extends StatefulWidget {
  const OrderHistory({
    required super.key,
    required this.recent,
    required this.busy,
    required this.load,
    required this.open,
    required this.receipt,
  });
  final List<OrderReference> recent;
  final bool busy;
  final OrderReceipt? receipt;
  final Future<OrderHistoryPage?> Function(String, bool, String?) load;
  final ValueChanged<OrderReference> open;

  @override
  State<OrderHistory> createState() => _HistoryState();
}

class _HistoryState extends State<OrderHistory> {
  final query = TextEditingController();
  bool browsing = false, unconfirmed = false;
  final cursors = <String?>[null];
  OrderHistoryPage? page;
  String? issue;
  int epoch = 0;
  final resolved = <String, String>{};

  @override
  void initState() {
    super.initState();
    rememberReceipt();
  }

  @override
  void didUpdateWidget(OrderHistory oldWidget) {
    super.didUpdateWidget(oldWidget);
    rememberReceipt();
  }

  void rememberReceipt() {
    final receipt = widget.receipt;
    if (receipt != null) resolved[receipt.invocationId] = receipt.jobId;
  }

  @override
  void dispose() {
    query.dispose();
    super.dispose();
  }

  void reset() {
    ++epoch;
    issue = null;
    page = null;
    cursors
      ..clear()
      ..add(null);
  }

  Future<void> read({int move = 0}) async {
    if (widget.busy || !browsing) return;
    final id = query.text.trim();
    if (id.isNotEmpty &&
        (!RegExp(r'^[a-zA-Z0-9_.:-]{1,128}$').hasMatch(id) ||
            id == '.' ||
            id == '..')) {
      setState(() {
        reset();
        issue = '请填写完整的调用编号或作业编号。';
      });
      return;
    }
    final before = move > 0
        ? page?.nextBefore
        : move < 0
        ? cursors[cursors.length - 2]
        : null;
    if (move > 0 && before == null) return;
    final ticket = ++epoch;
    setState(() {
      issue = null;
      page = null;
    });
    final result = await widget.load(id, unconfirmed, before);
    if (!mounted || ticket != epoch) return;
    setState(() {
      if (result == null) {
        issue = '未能核对本机记录，请检查授权后重新查找。';
        return;
      }
      if (move > 0) {
        cursors.add(before);
      } else if (move < 0) {
        cursors.removeLast();
      } else {
        cursors
          ..clear()
          ..add(null);
      }
      page = result;
    });
  }

  @override
  Widget build(BuildContext context) {
    final found = browsing ? page?.rows : widget.recent;
    final rows = found
        ?.map(
          (ref) => ref.jobId == null && resolved.containsKey(ref.invocationId)
              ? OrderReference(
                  invocationId: ref.invocationId,
                  jobId: resolved[ref.invocationId],
                )
              : ref,
        )
        .where((ref) => !unconfirmed || ref.jobId == null)
        .toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            key: const ValueKey('order-history'),
            icon: Icon(browsing ? Icons.arrow_back : Icons.manage_search),
            onPressed: widget.busy
                ? null
                : () {
                    setState(() {
                      reset();
                      browsing = !browsing;
                      query.clear();
                      unconfirmed = false;
                    });
                    if (browsing) read();
                  },
            label: Text(browsing ? '返回最近订单' : '查找本机全部订单'),
          ),
        ),
        if (browsing) ...[
          const Text('只在本机查找当前账户和服务的订单。联网核对授权，不发送搜索词。留空可分页浏览。'),
          TextField(
            key: const ValueKey('order-history-query'),
            controller: query,
            enabled: !widget.busy,
            enableSuggestions: false,
            autocorrect: false,
            enableIMEPersonalizedLearning: false,
            onChanged: (_) => setState(reset),
            onSubmitted: (_) => read(),
            decoration: const InputDecoration(
              labelText: '完整调用编号或作业编号',
              border: OutlineInputBorder(),
            ),
          ),
          Wrap(
            spacing: 10,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              FilterChip(
                key: const ValueKey('order-history-unconfirmed'),
                label: const Text('仅提交待核对'),
                selected: unconfirmed,
                onSelected: widget.busy
                    ? null
                    : (v) {
                        setState(() {
                          reset();
                          unconfirmed = v;
                        });
                        read();
                      },
              ),
              FilledButton.tonal(
                key: const ValueKey('order-history-search'),
                onPressed: widget.busy ? null : () => read(),
                child: const Text('查找记录'),
              ),
            ],
          ),
          if (issue != null) Text(issue!),
          if (rows != null && rows.isEmpty)
            const Text('本页没有匹配的记录。请核对账户、服务和原编号，切勿据此重复下单。'),
        ],
        if (rows != null)
          for (final ref in rows)
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(ref.jobId ?? '提交结果待核对'),
              subtitle: SelectableText(ref.invocationId),
              trailing: TextButton(
                key: ValueKey('order-read-${ref.invocationId}'),
                onPressed: widget.busy ? null : () => widget.open(ref),
                child: const Text('只读查询'),
              ),
            ),
        if (browsing &&
            page != null &&
            (cursors.length > 1 || page!.nextBefore != null))
          Wrap(
            spacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              TextButton(
                key: const ValueKey('order-history-prev'),
                onPressed: widget.busy || cursors.length == 1
                    ? null
                    : () => read(move: -1),
                child: const Text('上一页订单'),
              ),
              Text('第 ${cursors.length} 页'),
              TextButton(
                key: const ValueKey('order-history-next'),
                onPressed: widget.busy || page!.nextBefore == null
                    ? null
                    : () => read(move: 1),
                child: const Text('下一页订单'),
              ),
            ],
          ),
      ],
    );
  }
}
