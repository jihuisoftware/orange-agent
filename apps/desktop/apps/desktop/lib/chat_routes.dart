import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'studio_routing.dart';
import 'studio_budget.dart';

import 'chat_gateway.dart';
import 'external_models.dart';
import 'src/rust/api/gateway.dart';
import 'src/rust/api/host.dart' show BridgeError;

const _protocols = {
  'chat_completions': 'Chat Completions',
  'responses': 'Responses',
  'ollama_chat': 'Ollama Chat',
};

class RouteControls extends StatelessWidget {
  const RouteControls({
    super.key,
    required this.protocol,
    required this.limit,
    required this.onProtocol,
    required this.onLimit,
    this.external = false,
    this.chatLimits,
    this.allowAuto = true,
  });
  final String? protocol;
  final int limit;
  final ValueChanged<String>? onProtocol;
  final ValueChanged<int>? onLimit;
  final bool external;
  final List<int>? chatLimits;
  final bool allowAuto;
  @override
  Widget build(BuildContext context) => Wrap(
    crossAxisAlignment: WrapCrossAlignment.center,
    spacing: 16,
    children: [
      if (protocol != null)
        SizedBox(
          width: 215,
          child: DropdownButton<String>(
            isExpanded: true,
            key: const ValueKey('text-protocol'),
            value: protocol,
            items: [
              for (final e in _protocols.entries)
                if (external || e.key != 'ollama_chat')
                  DropdownMenuItem(
                    value: e.key,
                    child: Text(e.value, overflow: TextOverflow.ellipsis),
                  ),
            ],
            onChanged: onProtocol == null ? null : (p) => onProtocol!(p!),
          ),
        ),
      SizedBox(
        width: 185,
        child: DropdownButton<int>(
          isExpanded: true,
          key: const ValueKey('text-limit'),
          value: limit,
          items: [
            if (chatLimits != null && allowAuto)
              const DropdownMenuItem(value: 0, child: Text('自动分配')),
            for (final n in chatLimits ?? const [64, 128, 256, 512])
              DropdownMenuItem(
                value: n,
                child: Text('最多 $n tokens', overflow: TextOverflow.ellipsis),
              ),
          ],
          onChanged: onLimit == null ? null : (n) => onLimit!(n!),
        ),
      ),
    ],
  );
}

class UsageLine extends StatelessWidget {
  const UsageLine(this.receipt, {super.key});
  final TextReceipt receipt;
  @override
  Widget build(BuildContext context) {
    final r = receipt;
    return Text(
      '${r.route.model} · ${_protocols[r.route.protocol]} · ${r.elapsedMs} ms'
      ' · 输入 ${r.inputTokens ?? "未报告"} · 输出 ${r.outputTokens ?? "未报告"} / ${r.outputLimit} tokens',
      style: Theme.of(context).textTheme.bodySmall,
    );
  }
}

/// The caller supplies only a gateway. No conversation, documents or references
/// are available to a separately installed service.
class LocalServiceDialog extends StatefulWidget {
  const LocalServiceDialog({super.key, required this.api, this.https = false});
  final bool https;
  final ChatGateway api;
  @override
  State<LocalServiceDialog> createState() => _LocalServiceState();
}

class _LocalServiceState extends State<LocalServiceDialog>
    with WidgetsBindingObserver {
  final port = TextEditingController(text: '11434');
  final origin = TextEditingController(), credential = TextEditingController();
  // Rust binds credentials to an origin and supplies /v1 for both requests.
  // Match the entire input before dropping the optional API version.
  String get address => httpsOrigin(origin.text);
  final question = TextEditingController();
  late String protocol = widget.https ? 'chat_completions' : 'ollama_chat';
  int limit = 256, epoch = 0;
  List<TextRoute> routes = const [];
  TextRoute? selected;
  LoopbackReview? pending;
  TextReceipt? receipt;
  Timer? expiry;
  bool busy = false;
  String? notice;
  bool current(int n) => mounted && epoch == n;
  bool get locked => busy || pending != null;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  Future<void> discard(ChatGateway api, String id) async {
    try {
      await api.stopService(id);
    } catch (_) {
      /* A consumed review cannot be submitted again. */
    }
  }

  void invalidate() {
    epoch++;
    expiry?.cancel();
    final id = pending?.requestId;
    if (id != null) unawaited(discard(widget.api, id));
    pending = null;
    receipt = null;
    notice = null;
    busy = false;
  }

  void clear() {
    invalidate();
    routes = const [];
    selected = null;
    question.clear();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    invalidate();
    origin.dispose();
    credential.clear();
    credential.dispose();
    port.dispose();
    question.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed && mounted) {
      setState(() {
        clear();
        credential.clear();
        origin.clear();
      });
    }
  }

  void fail(int n, Object error, {bool sent = false}) {
    if (!current(n)) return;
    final code = error is BridgeError ? error.code : '';
    setState(() {
      invalidate();
      if (code == 'ROUTE_CHANGED') clear();
      final why = switch (code) {
        'ROUTE_CHANGED' => '模型列表或授权已变化，请重新读取。',
        'ROUTE_EMPTY' => '没有找到可用的文本模型。',
        'ROUTE_OFFLINE' =>
          widget.https ? '无法连接，请检查服务地址和证书。' : '无法连接，请检查本机服务和端口。',
        'ROUTE_MODEL_MISMATCH' ||
        'ROUTE_PARAMETERS' ||
        'ROUTE_NOT_FOUND' ||
        'ROUTE_SERVER' => providerError(error),
        'ROUTE_BUSY' => '服务繁忙，请稍后再试。',
        'ROUTE_DENIED' =>
          widget.https ? '接口拒绝访问或地址不可用。请核对域名与授权。' : '服务要求身份凭据，本窗口不发送密钥。',
        'ROUTE_INCOMPLETE' => '回答未完成，未采用部分内容。',
        'TEXT_LOCAL_ONLY' => ModelNeed.privateNotice,
        'ROUTE_BUDGET' => '回答超出所选用量上限。',
        'ROUTE_INVALID' =>
          widget.https ? '请核对 HTTPS 域名、凭据及问题长度。' : '请检查问题，最多 3000 个 UTF-8 字节。',
        _ => '未能核对服务、模型或回答，请检查协议。',
      };
      notice = sent ? '$why 本次结果未确认，不会自动重发。' : why;
    });
  }

  Future<void> load() async {
    if (locked) return;
    final number = widget.https ? 443 : int.tryParse(port.text);
    setState(clear);
    if (widget.https && address.isEmpty) {
      setState(() => notice = '请填 HTTPS 域名，可带 /v1。请勿附加端口、其他路径、参数或密钥。');
      return;
    }
    if (number == null || !widget.https && (number < 1024 || number > 65535)) {
      setState(() => notice = '请输入 1024 到 65535 之间的端口。');
      return;
    }
    final n = epoch;
    setState(() => busy = true);
    try {
      final items = widget.https
          ? await widget.api.discoverHttps(address, protocol, credential.text)
          : await widget.api.discover(number, protocol);
      if (!current(n)) return;
      if (items.isEmpty ||
          items.any(
            (r) =>
                r.protocol != protocol ||
                r.location != (widget.https ? 'https' : 'loopback') ||
                r.endpoint !=
                    (widget.https ? address : 'http://127.0.0.1:$number') ||
                !r.needsApproval ||
                r.permitsReferences,
          )) {
        throw const FormatException();
      }
      setState(() {
        busy = false;
        routes = items;
        selected = items.singleOrNull;
        if (widget.https) {
          limit = StudioBudget.automaticHttps(selected?.maxOutput ?? 4096);
        }
      });
    } catch (e) {
      fail(n, e);
    }
  }

  Future<void> review() async {
    final route = selected;
    if (locked || route == null) return;
    final api = widget.api;
    final text = question.text.trim();
    if (ModelNeed.requiresLocal(text)) {
      setState(() => notice = ModelNeed.privateNotice);
      return;
    }
    if (limit > route.maxOutput ||
        limit >= (route.contextTokens ?? 0x7fffffff)) {
      setState(() => notice = '输出上限超过该模型可用范围，请调低后再预览。');
      return;
    }
    final n = ++epoch;
    setState(() {
      busy = true;
      notice = null;
      receipt = null;
    });
    try {
      final r = await api.reviewService(route.id, text, limit);
      if (!current(n)) {
        await discard(api, r.requestId);
        return;
      }
      pending = r;
      if (r.route != route ||
          r.outputLimit != limit ||
          r.question != text ||
          !ChatGateway.validUntil(r.expiresUnix)) {
        throw const FormatException();
      }
      final ms =
          int.parse(r.expiresUnix) * 1000 -
          DateTime.now().millisecondsSinceEpoch;
      expiry = Timer(Duration(milliseconds: ms.clamp(0, 120000)), () {
        if (current(n)) {
          setState(() {
            invalidate();
            notice = '本次预览已过期，未发送。';
          });
        }
      });
      setState(() => busy = false);
    } catch (e) {
      fail(n, e);
    }
  }

  Future<void> send() async {
    final r = pending;
    if (busy || r == null) return;
    if (!ChatGateway.validUntil(r.expiresUnix)) {
      setState(() {
        invalidate();
        notice = '本次预览已过期，未发送。';
      });
      return;
    }
    expiry?.cancel();
    final n = ++epoch;
    setState(() => busy = true);
    try {
      final reply = widget.https
          ? await widget.api.sendHttps(r, address, credential.text)
          : await widget.api.sendService(r);
      if (!current(n)) return;
      if (reply.route != r.route ||
          reply.requestId != r.requestId ||
          reply.outputLimit != r.outputLimit) {
        throw const FormatException();
      }
      setState(() {
        busy = false;
        pending = null;
        receipt = reply;
      });
    } catch (e) {
      fail(n, e, sent: true);
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: Text(widget.https ? '外部 HTTPS 模型' : '其他本机服务'),
    content: SizedBox(
      width: 480,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (widget.https) ...[
            const Text(
              '只使用你信任的接口，请先核对计费。读取列表会向所填域名发送可选凭据。批准提问时会再次核对列表，只发送当前文本，不带入会话、记忆或文件。服务可能保存请求。',
            ),
            TextField(
              key: const ValueKey('https-origin'),
              controller: origin,
              enabled: !locked,
              autocorrect: false,
              enableSuggestions: false,
              enableIMEPersonalizedLearning: false,
              decoration: const InputDecoration(
                labelText: 'HTTPS 服务地址',
                hintText: 'https://api.example.org/v1',
                helperText: '可省略 /v1。读取列表时自动请求 /v1/models。',
              ),
              onChanged: (_) => setState(() {
                clear();
                credential.clear();
              }),
            ),
            TextField(
              key: const ValueKey('https-key'),
              controller: credential,
              enabled: !locked,
              obscureText: true,
              autocorrect: false,
              enableSuggestions: false,
              enableIMEPersonalizedLearning: false,
              autofillHints: null,
              maxLength: 2048,
              decoration: const InputDecoration(
                labelText: '临时令牌（可选）',
                helperText: '不写入配置，切到后台或修改地址后清除。',
              ),
              onChanged: (_) => setState(clear),
            ),
          ] else
            const Text(
              '只连接 127.0.0.1。请仅使用可信的免费本机服务，服务本身可能转发或保存问题。不会附带历史、记忆、附件或密钥。',
            ),
          RouteControls(
            protocol: protocol,
            limit: limit,
            external: !widget.https,
            allowAuto: false,
            chatLimits: widget.https
                ? StudioBudget.httpsChoices(selected?.maxOutput ?? 393216)
                : null,
            onProtocol: locked
                ? null
                : (p) => setState(() {
                    if (p != protocol) {
                      clear();
                      protocol = p;
                    }
                  }),
            onLimit: locked ? null : (v) => setState(() => limit = v),
          ),
          if (!widget.https)
            TextField(
              controller: port,
              enabled: !locked,
              keyboardType: TextInputType.number,
              inputFormatters: [
                FilteringTextInputFormatter.digitsOnly,
                LengthLimitingTextInputFormatter(5),
              ],
              decoration: const InputDecoration(
                labelText: '服务端口',
                prefixText: '127.0.0.1:',
              ),
              onChanged: (_) => setState(clear),
            ),
          OutlinedButton(
            onPressed: locked ? null : load,
            child: Text(widget.https ? '授权读取模型列表' : '读取模型列表'),
          ),
          if (routes.isNotEmpty)
            DropdownButton<TextRoute>(
              isExpanded: true,
              value: selected,
              hint: const Text('选择模型'),
              items: [
                for (final r in routes)
                  DropdownMenuItem(
                    value: r,
                    child: Text(r.model, overflow: TextOverflow.ellipsis),
                  ),
              ],
              onChanged: locked
                  ? null
                  : (r) => setState(() {
                      if (selected != r) {
                        invalidate();
                        question.clear();
                        selected = r;
                        if (widget.https && r != null) {
                          limit = StudioBudget.automaticHttps(r.maxOutput);
                        }
                      }
                    }),
            ),
          if (selected case final model?)
            Text(
              '文本问答 · 输出上限 ${model.maxOutput} tokens · ${model.contextTokens == null ? "未声明上下文" : "上下文 ${model.contextTokens} tokens"}',
            ),
          if (pending case final r?) ...[
            Text(
              '${r.route.endpoint} · ${r.route.model} · ${_protocols[r.route.protocol]} · 最多 ${r.outputLimit} tokens',
            ),
            SelectableText(r.question),
            if (!busy) ...[
              FilledButton(onPressed: send, child: const Text('仅批准本次发送')),
              TextButton(
                onPressed: () => setState(invalidate),
                child: const Text('返回修改'),
              ),
            ],
          ] else if (selected != null) ...[
            TextField(
              key: const ValueKey('service-question'),
              enabled: !busy,
              controller: question,
              minLines: 2,
              maxLines: 5,
              enableSuggestions: false,
              autocorrect: false,
              onChanged: (_) {
                if (receipt != null) setState(() => receipt = null);
              },
              decoration: const InputDecoration(labelText: '单次提问'),
            ),
            FilledButton(
              onPressed: busy ? null : review,
              child: const Text('预览发送内容'),
            ),
          ],
          if (busy) const LinearProgressIndicator(),
          if (busy && pending != null)
            TextButton(
              onPressed: () => setState(() {
                invalidate();
                notice = '已停止等待，服务可能仍在运行，不会自动重发。';
              }),
              child: const Text('停止等待'),
            ),
          if (notice != null) Text(notice!),
          if (receipt case final r?) ...[SelectableText(r.text), UsageLine(r)],
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: const Text('关闭'),
      ),
    ],
  );
}
