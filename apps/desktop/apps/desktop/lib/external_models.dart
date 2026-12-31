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
  PlatformException(code: 'PROVIDER_UNLOCK') =>
    '旧配置未解锁，原数据已保留。请在管理常用外部模型中重试迁移。',
  PlatformException(code: 'PROVIDER_LOCAL_KEY') =>
    '本机密钥缺失或权限异常，原配置已保留。请还原与模型数据库配套的本机密钥，勿覆盖原文件。',
  PlatformException() || MissingPluginException() => '无法读写外部模型数据库，请检查本机存储。',
  BridgeError(code: 'ROUTE_MODEL_MISMATCH') => '响应模型与选中模型不一致，未接收回答。',
  BridgeError(code: 'ROUTE_PARAMETERS') => '服务拒绝请求参数，请核对模型、输出上限和协议。',
  BridgeError(code: 'ROUTE_NOT_FOUND') => '接口路径或模型不存在，请检查地址并刷新模型列表。',
  BridgeError(code: 'ROUTE_SERVER') => '模型服务返回服务器错误，未自动重试。',
  BridgeError(code: 'ROUTE_INCOMPLETE') => '服务未返回完整回答，请核对长度上限和服务用量。未自动重试。',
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
      contexts = Map<String, int>.from((data['contexts'] as Map?) ?? const {}),
      outputCaps = Map<String, int>.from(
        (data['outputCaps'] as Map?) ?? const {},
      ),
      protected = data['protected'] as bool,
      models = Map<String, String>.from(data['models'] as Map);
  final String id, name, origin, protocol;
  final bool protected;
  final int limit;
  final Map<String, int> contexts, outputCaps;
  // The old importer always wrote the former ceiling, including for models
  // that had no cap in the catalog. Explicitly smaller settings stay in force.
  bool get legacyMax => limit == 512 && outputCaps.isEmpty;
  int get policy => legacyMax ? 0 : limit;
  final Map<String, String> models;
}

class SavedModel {
  SavedModel(this.provider, this.route);
  final ProviderInfo provider;
  final String route;
  String get id => 'https:${provider.id}:$route';
  String get name => provider.models[route]!;
  int preset = 4096;
  int get ceiling => provider.outputCaps[route] ?? preset;
  int get maxOutput =>
      provider.policy == 0 ? ceiling : provider.policy.clamp(64, ceiling);
  int get goalLimit => maxOutput.clamp(64, 8192);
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
  ProviderBook(this.scope, Map data, {this.handle})
    : needsMigration = data['needsMigration'] == true,
      revision = data['revision'] as String,
      preferred = data['preferred'] as String,
      providers = (data['providers'] as List)
          .cast<Map>()
          .map(ProviderInfo.new)
          .toList();
  static const _channel = MethodChannel('orange_agent/platform');
  final String scope, revision, preferred;
  final bool needsMigration;
  final String? handle;
  final List<ProviderInfo> providers;
  late final List<SavedModel> models = _models().toList();
  Iterable<SavedModel> _models() sync* {
    for (final p in providers) {
      for (final id in p.models.keys) {
        yield SavedModel(p, id);
      }
    }
  }

  SavedModel? find(String? id) => models.where((m) => m.id == id).firstOrNull;
  static bool get supported => Platform.isMacOS;
  static ({String handle, String scope})? _current;
  static Future<ProviderBook> load(String handle) async {
    final current = _current;
    final scope = current != null && current.handle == handle
        ? current.scope
        : await externalProfileScope(handle: handle);
    _current = (handle: handle, scope: scope);
    try {
      return await _read({'op': 'list', 'scope': scope}, handle);
    } on PlatformException catch (e) {
      if (e.code != 'PROVIDER_UNLOCK') rethrow;
      return ProviderBook(scope, const {
        'revision': '',
        'preferred': '',
        'providers': [],
        'needsMigration': true,
      }, handle: handle);
    }
  }

  static Future<ProviderBook> _read(
    Map<String, Object> data,
    String? handle,
  ) async {
    final book = ProviderBook(
      data['scope']! as String,
      (await _channel.invokeMapMethod('personalExternalProviders', data))!,
      handle: handle,
    );
    final missing = book.models
        .where(
          (m) =>
              m.provider.contexts[m.route] == null &&
              (m.provider.policy == 0 || m.provider.outputCaps.isNotEmpty),
        )
        .toList();
    if (missing.isNotEmpty) {
      final caps = await externalModelPresets(
        models: [for (final m in missing) m.name],
      );
      for (final (i, m) in missing.indexed) {
        m.preset = caps[i];
      }
    }
    return book;
  }

  Future<ProviderBook> change(String op, Map<String, Object> data) =>
      _read({...data, 'scope': scope, 'revision': revision, 'op': op}, handle);

  Map<String, Object> _target(SavedModel model) => {
    'scope': scope,
    'revision': revision,
    'id': model.provider.id,
    'origin': model.provider.origin,
    'protocol': model.provider.protocol,
    'route': model.route,
    'model': model.name,
  };
  Future<({String key, TextRoute? route})> resolve(SavedModel model) async {
    final row = (await _channel.invokeMapMethod('personalExternalProviders', {
      ..._target(model),
      'op': 'resolve',
    }))!;
    if (row['origin'] != model.provider.origin ||
        row['protocol'] != model.provider.protocol ||
        row['route'] != model.route ||
        row['model'] != model.name) {
      throw const FormatException('提供商或模型已变化，请重新选择。');
    }
    final stored = row['snapshot'] as Map?;
    final route = stored == null
        ? null
        : TextRoute(
            id: row['route'] as String,
            location: 'https',
            protocol: row['protocol'] as String,
            model: row['model'] as String,
            backend: 'OpenAI-compatible',
            endpoint: row['origin'] as String,
            identity: stored['identity'] as String,
            contextTokens: stored['context'] as int?,
            maxOutput: stored['maxOutput'] as int,
            needsApproval: true,
            permitsReferences: false,
          );
    return (key: row['token'] as String, route: route);
  }

  Future<void> cache(SavedModel model, TextRoute route) async {
    if (!model.matches(route)) throw const FormatException('原模型已变化，请刷新提供商。');
    await _channel.invokeMethod<bool>('personalExternalProviders', {
      ..._target(model),
      'op': 'cache',
      'snapshot': routeSnapshot(route),
    });
  }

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

Map<String, Object> routeSnapshot(TextRoute route) => {
  'identity': route.identity,
  'maxOutput': route.maxOutput,
  if (route.contextTokens != null) 'context': route.contextTokens!,
};

/// The foreground send action authorizes one pinned chat turn. A separate
/// text goal still requires approval of its assembled step.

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
  void Function(String)? onPrepared,
}) async {
  final p = model.provider;
  if (selection.outputLimit > model.maxOutput ||
      selection.protocol != p.protocol ||
      book.find(model.id) == null ||
      book.handle != api.handle) {
    throw const FormatException('提供商或预算已变化，请重新选择。');
  }
  if (!active()) return false;
  final connection = await book.resolve(model);
  if (!active()) return false;
  final key = connection.key;
  var route = connection.route;
  if (goal || route == null) {
    // Pre-database configurations lack catalog identity fields. Populate
    // those fields once on first use, never while opening the application.
    final catalog = await api.discoverHttps(p.origin, p.protocol, key);
    if (!active()) return false;
    route = catalog.where(model.matches).firstOrNull;
    if (route == null) throw const FormatException('原模型已下架或配置已变化，请刷新提供商。');
    if (!goal) await book.cache(model, route);
  }
  if (!model.matches(route)) throw const FormatException('连接信息已变化。');
  if (selection.outputLimit > route.maxOutput) {
    throw FormatException(
      '当前目录最多允许 ${route.maxOutput} tokens，请刷新提供商或调低本轮输出上限。',
    );
  }
  if (!active()) return false;
  if (!goal) await api.bindSaved(p.id, route, key);
  if (!active()) return false;
  final review = await api.prepareExternal(
    routeId: model.route,
    provider: p.id,
    record: record,
    revision: revision,
    goal: goal,
    selection: selection,
  );
  bool consumed = false;
  try {
    if (!active() || !context.mounted) return false;
    if (!model.matches(review.route) ||
        review.outputLimit != selection.outputLimit) {
      throw const FormatException('模型或上限已变化，请重新选择。');
    }
    onPrepared?.call(review.requestId);
    final approved =
        !goal ||
        await showDialog<bool>(
              context: context,
              builder: (ctx) => AlertDialog(
                title: const Text('核对外部任务步骤'),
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
                      const Text('将发送以下任务文本'),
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
            ) ==
            true;
    if (!approved || !active()) return false;
    if (!ChatGateway.validUntil(review.expiresUnix)) {
      throw const FormatException('请求已过期，请重新发送。');
    }
    final fresh = goal ? await book.credential(p) : key;
    if (!active() || fresh != key) return false;
    consumed = true;
    await api.submitExternal(review, fresh);
    return true;
  } finally {
    if (!consumed) {
      await api.stopService(review.requestId);
    }
  }
}
