import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'chat_gateway.dart';
import 'src/rust/api/gateway.dart';
import 'src/rust/api/studio.dart' show StudioContext;
import 'src/rust/api/host.dart' show BridgeError;

String httpsOrigin(String input) =>
    RegExp(
      r'^(https://[a-z0-9.-]+\.[a-z0-9-]+)(?:/v1)?/?$',
      caseSensitive: false,
    ).firstMatch(input.trim())?.group(1)?.toLowerCase() ??
    '';

String providerError(Object error) => switch (error) {
  PlatformException(code: 'PROVIDER_CHANGED') => '提供商已变化，请重新打开模型列表。',
  PlatformException() || MissingPluginException() => '无法使用本机钥匙串。请确认已解锁并允许访问。',
  BridgeError(code: 'ROUTE_OFFLINE') => '连接失败，请检查网络、HTTPS 域名和证书。',
  BridgeError(code: 'ROUTE_DENIED') => '接口拒绝访问或地址不受支持，请核对域名和令牌。',
  BridgeError(code: 'ROUTE_BUSY') => '服务繁忙，请稍后再试。',
  BridgeError(code: 'ROUTE_BUDGET') => '请调低本轮输出上限。',
  BridgeError(code: 'TEXT_LOCAL_ONLY') => '内容含仅本机标记或疑似凭据，未发送。',
  BridgeError(code: 'ROUTE_CHANGED') => '模型或授权已变化，请重新读取模型列表。',
  BridgeError(code: 'CHAT_LIMIT') => '上下文过长，请减少引用。',
  FormatException(:final message) => message,
  _ => '无法确认模型或任务状态，请核对配置和原记录。未自动重试。',
};

class ProviderInfo {
  ProviderInfo(Map data)
    : id = data['id'] as String,
      name = data['name'] as String,
      origin = data['origin'] as String,
      protocol = data['protocol'] as String,
      limit = data['limit'] as int,
      protected = data['protected'] as bool,
      models = Map<String, String>.from(data['models'] as Map);
  final String id, name, origin, protocol;
  final bool protected;
  final int limit;
  final Map<String, String> models;
}

class SavedModel {
  SavedModel(this.provider, this.route);
  final ProviderInfo provider;
  final String route;
  String get id => 'https:${provider.id}:$route';
  String get name => provider.models[route]!;
  String get label => '${provider.name} · $name';
  bool matches(TextRoute r) =>
      r.id == route &&
      r.model == name &&
      r.location == 'https' &&
      r.endpoint == provider.origin &&
      r.protocol == provider.protocol &&
      r.needsApproval &&
      !r.permitsReferences;
}

/// No API key is included in this snapshot, the task or the session.
class ProviderBook {
  ProviderBook(this.scope, Map data)
    : revision = data['revision'] as String,
      preferred = data['preferred'] as String,
      providers = (data['providers'] as List)
          .cast<Map>()
          .map(ProviderInfo.new)
          .toList();
  static const _channel = MethodChannel('orange_agent/platform');
  final String scope, revision, preferred;
  final List<ProviderInfo> providers;
  Iterable<SavedModel> get models sync* {
    for (final p in providers) {
      for (final id in p.models.keys) {
        yield SavedModel(p, id);
      }
    }
  }

  SavedModel? find(String? id) => models.where((m) => m.id == id).firstOrNull;
  static bool get supported => Platform.isMacOS;
  static Future<ProviderBook> load(String handle) async {
    final scope = await externalProfileScope(handle: handle);
    return _read({'op': 'list', 'scope': scope});
  }

  static Future<ProviderBook> _read(Map<String, Object> data) async =>
      ProviderBook(
        data['scope']! as String,
        (await _channel.invokeMapMethod('personalExternalProviders', data))!,
      );
  Future<ProviderBook> change(String op, Map<String, Object> data) =>
      _read({...data, 'scope': scope, 'revision': revision, 'op': op});
  Future<String> credential(ProviderInfo p) async =>
      (await _channel.invokeMethod<String>('personalExternalProviders', {
        'scope': scope,
        'revision': revision,
        'op': 'key',
        'id': p.id,
        'origin': p.origin,
        'protocol': p.protocol,
      }))!;
}

/// Confirm exactly one revision. Never queue or retry an external call.
Future<bool> runExternalWork({
  required BuildContext context,
  required ChatGateway api,
  required ProviderBook book,
  required SavedModel model,
  required String record,
  required String revision,
  required bool goal,
  required StudioContext selection,
  required bool Function() active,
}) async {
  final p = model.provider;
  if (selection.outputLimit > p.limit ||
      selection.protocol != p.protocol ||
      book.find(model.id) == null ||
      book.scope != await externalProfileScope(handle: api.handle)) {
    throw const FormatException('提供商或预算已变化，请重新选择。');
  }
  if (!active()) return false;
  final key = await book.credential(p);
  if (!active()) return false;
  final catalog = await api.discoverHttps(p.origin, p.protocol, key);
  if (!active()) return false;
  if (!catalog.any(model.matches)) {
    throw const FormatException('原模型已下架或配置已变化，请刷新提供商。');
  }
  final review = await reviewExternalWork(
    handle: api.handle,
    routeId: model.route,
    provider: p.id,
    record: record,
    revision: revision,
    goal: goal,
    selection: selection,
  );
  bool consumed = false;
  try {
    if (!active() ||
        !context.mounted ||
        !model.matches(review.route) ||
        review.outputLimit != selection.outputLimit) {
      return false;
    }
    final approved = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(goal ? '核对外部任务步骤' : '核对外部问答'),
        scrollable: true,
        content: SizedBox(
          width: 500,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('${model.label}\n${p.origin} · ${p.protocol}'),
              Text(
                '本次仅 1 次推理，最多 ${review.outputLimit} 输出 tokens。外部服务可能收费，平台无法限制实际金额。',
              ),
              const Divider(),
              Text(
                goal
                    ? '将发送以下任务文本'
                    : '将发送以下文本，含 ${selection.ordinals.length} 轮历史',
              ),
              SelectableText(review.question),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('仅批准本次发送'),
          ),
        ],
      ),
    );
    if (approved != true ||
        !active() ||
        !ChatGateway.validUntil(review.expiresUnix)) {
      return false;
    }
    final fresh = await book.credential(p);
    if (!active() || fresh != key) return false;
    consumed = true;
    await confirmExternalWork(
      handle: api.handle,
      origin: p.origin,
      key: fresh,
      requestId: review.requestId,
      digest: review.digest,
    );
    return true;
  } finally {
    if (!consumed) {
      await api.stopService(review.requestId);
    }
  }
}
