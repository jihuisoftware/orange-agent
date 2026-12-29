import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';

import 'extension_permissions.dart';

import 'package:flutter/services.dart';

import 'chat_gateway.dart';
import 'chat_reference.dart';
import 'extension_selection.dart';
import 'repository_reader.dart';
import 'personal_identity.dart';
import 'personal_task.dart';
import 'personal_order_panel.dart';
import 'owned_pool.dart';
import 'personal_media_panel.dart' show mediaPreview;
import 'src/rust/api/extensions.dart';
import 'src/rust/api/studio.dart'
    show
        studioToolHistory,
        StudioToolEvent,
        StudioToolScope,
        validateStudioToolScope;
import 'studio_tools.dart' show StudioToolLog;
import 'tool_flow_plan.dart';
import 'tool_capabilities.dart';
import 'src/rust/api/personal_media.dart'
    show AttachmentPreview, inspectLocalMedia;
import 'studio_routing.dart' show ModelNeed;
import 'src/rust/api/host.dart'
    show BridgeError, LocalSkillChoice, listLocalSkills, setLocalSkillEnabled;

part 'tool_flow_dialog.dart';
part 'tool_flow_views.dart';

String toolProblem(Object e) => switch (e) {
  BridgeError(code: 'MCP_FLOW_LIMIT') => '调整不能增加调用次数、清空后续步骤或重复保存同一计划。',
  BridgeError(code: 'MCP_FLOW_REPLAY') => '已调用过的工具不能再次加入本次流程。',
  BridgeError(code: 'CODEX_UNAVAILABLE') => '固定版本 Codex 不可用，未切换到其他引擎。',
  BridgeError(code: 'MCP_FLOW_CHANGED') => '工作流状态或版本已变化，已停止。请核对原任务。',
  BridgeError(code: 'MCP_FLOW_INPUT') => '资料或步骤与原计划不同。请使用同一份资料继续。',
  BridgeError(code: 'MCP_FLOW_COPY_MISMATCH') => '与最后一步的原结果不符，请核对文字和换行。未调用模型。',
  BridgeError(code: 'MCP_FLOW_NO_COPY') => '原记录没有可核对的结果校验值，无法继续摘要。未重跑插件。',
  BridgeError(code: 'MCP_FLOW_INVALID') => '请选择一至四个不同的只读文本插件，资料不超过 16000 字节。',
  BridgeError(code: 'MCP_FLOW_EXISTS') => '该资料已有待处理工作流，或已达待办上限。请先核对记录。',
  BridgeError(code: 'STUDIO_CHANGED' || 'STUDIO_LOCKED') =>
    '项目或会话授权已变化，请重新打开。已发出的请求请先核对原服务。',
  BridgeError(code: 'MCP_TRANSFER_CHANGED') => '工具结果或授权已失效，请重新核对来源。',
  BridgeError(code: 'TEXT_LOCAL_ONLY') => ModelNeed.privateNotice,
  BridgeError(code: 'MCP_SELECTION_INVALID') =>
    '请核对选段。请勿选择隐藏控制字符，要求与引用编码后合计最多 3000 字节。',
  BridgeError(code: 'RESOURCE_DISK_LOW') => '磁盘空间不足，尚未开始执行。请在“存储与备份”中核对可用空间。',
  BridgeError(code: 'RESOURCE_STORAGE') => '无法核对本机存储，已停止本次操作。',
  BridgeError(code: 'MCP_PAIRING') =>
    '无法核对配对。请重新打开 Orange-Tools.command，使用新的一次性配对码。',
  BridgeError(code: 'MCP_BUSY') => '另一个配对或工具调用正在进行，请先结束它。',
  BridgeError(code: 'MCP_OFFLINE') => '无法连接本机 MCP 服务，请检查端口与运行状态。',
  BridgeError(code: 'MCP_VERSION') => '服务端不支持所需的协议版本或工具发现。',
  BridgeError(code: 'MCP_SCHEMA') => '工具规则无法在离线环境中安全校验。',
  BridgeError(code: 'MCP_PROTOCOL') => '无效的 MCP 响应，已停止。',
  BridgeError(code: 'MCP_INSTALL_CONFLICT') =>
    '同一端口的同名工具已安装，或已达到 32 个插件上限。更换版本前请先停用并卸载原版。',
  BridgeError(code: 'MCP_CHANGED') => '工具、授权或预览已变化。请重新检查版本。已发送的请求不会自动重试。',
  BridgeError(code: 'MCP_ARGUMENTS' || 'MCP_INVALID') =>
    '参数或工具描述不受支持。请核对 JSON 格式、字段和取值。',
  BridgeError(code: 'MCP_TOOL_ERROR') => '工具返回执行错误。请检查输入和服务记录，不会自动重试。',
  BridgeError(code: 'MCP_UNCONFIRMED') => '调用结果未确认，请核对原服务。不会自动重发。',
  BridgeError(code: 'MCP_SKILL') => '模板授权已变化，请重新选择。',
  BridgeError(code: 'CHAT_LIMIT' || 'MCP_NO_TEXT') =>
    '没有可用的短文本，或结果和模板合计超出本机上下文。',
  BridgeError(code: 'MCP_MEDIA' || 'MEDIA_FORMAT' || 'MEDIA_TOO_LARGE') =>
    '请选择有效的 PNG 或标准 PCM WAV，最大 640 KiB。',
  BridgeError(
    code: 'MODEL_NOT_CONFIGURED' ||
        'MODEL_SERVICE_UNAVAILABLE' ||
        'TXT_MODEL_UNAVAILABLE' ||
        'MODEL_CAPABILITY_UNAVAILABLE',
  ) =>
    '请先在模型页启动本机通用模型。',
  FormatException() => e.message,
  _ => '未能核对结果，操作已停止。请查看最近的调用记录。',
};

class ExtensionsPanel extends StatefulWidget {
  const ExtensionsPanel({
    super.key,
    required this.gateway,
    this.otherIdentity,
    this.orderInUse,
    this.project,
  });
  final VisibleIdentity? otherIdentity;
  final bool Function()? orderInUse;
  final ChatGateway gateway;
  final ({
    StudioToolScope scope,
    bool Function() current,
    Future<bool> Function() verify,
    Future<void> Function(ChatReference) cite,
  })?
  project;
  @override
  State<ExtensionsPanel> createState() => _State();
}

class _State extends State<ExtensionsPanel> with WidgetsBindingObserver {
  late final api = widget.gateway;
  String get handle => api.handle;
  final pairingCode = TextEditingController();
  String? ticket;
  int? securePort;
  Timer? checkTimer;
  final port = TextEditingController(text: '43148');
  final arguments = TextEditingController(text: '{}');
  final prompt = TextEditingController();
  final content = TextEditingController();
  bool plain = false;
  static const channel = MethodChannel('orange_agent/platform');
  final top = GlobalKey();
  List<ExtensionPlugin> installed = [];
  List<ExtensionTool> discovered = [];
  List<ExtensionEvent> history = [];
  List<LocalSkillChoice> skills = [];
  ExtensionPlugin? selected;
  ExtensionTool? installing;
  ExtensionPlugin? replacing;
  String? acknowledged;
  ExtensionReview? review;
  ExtensionAnswer? answer;
  final market = GlobalKey<PersonalOrderPanelState>();
  ExtensionComputeInput? transfer;
  LocalSkillChoice? skill;
  AttachmentPreview? attachment;
  Uint8List bytes = Uint8List(0);
  String? note, summary, request, field;
  Timer? expiry, monitor, projectWatch;
  bool busy = false, removing = false;
  int epoch = 0;
  bool live(int n) =>
      mounted && !expired && n == epoch && (widget.project?.current() ?? true);
  bool get locked => busy || review != null;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(refresh());
    watchScope();
  }

  List<StudioToolEvent>? receipts;
  bool expired = false;

  Future<void> showReceipts() async {
    final project = widget.project;
    if (project == null) return;
    await perform((n) async {
      final rows = await studioToolHistory(
        handle: handle,
        scope: project.scope,
      );
      if (live(n) && await project.verify() && live(n)) {
        setState(() => receipts = rows);
      }
    });
  }

  void expireScope() {
    if (!mounted || expired) return;
    projectWatch?.cancel();
    setState(() {
      expired = true;
      clear();
      forgetPairing();
      discovered = [];
      installed = [];
    });
  }

  void watchScope() {
    final scope = widget.project;
    if (scope == null || expired) return;
    projectWatch = Timer(const Duration(seconds: 2), () async {
      if (!mounted || expired) return;
      final ok = await scope.verify();
      if (!mounted || expired) return;
      if (!ok || !scope.current()) {
        expireScope();
      } else {
        watchScope();
      }
    });
  }

  void scrollTop() => WidgetsBinding.instance.addPostFrameCallback((_) {
    final anchor = top.currentContext;
    if (mounted && anchor != null) {
      Scrollable.ensureVisible(anchor, alignment: .05);
    }
  });
  Future<void> discard(String id) async {
    try {
      await discardExtensionCall(handle: handle, id: id);
    } catch (_) {
      /* A consumed ticket is not reusable. */
    }
  }

  Future<void> stop(String id) async {
    try {
      await api.cancelLocal(id);
    } catch (_) {
      /* The model call may already have stopped. */
    }
  }

  void clear() {
    ++epoch;
    expiry?.cancel();
    monitor?.cancel();
    final id = review?.id ?? answer?.id;
    if (id != null) unawaited(discard(id));
    if (request != null) unawaited(stop(request!));
    pairingCode.clear();
    content.clear();
    prompt.clear();
    arguments.text = '{}';
    selected = null;
    installing = null;
    replacing = null;
    acknowledged = null;
    review = null;
    answer = null;
    transfer = null;
    skill = null;
    summary = null;
    request = null;
    plain = false;
    field = null;
    history = [];
    receipts = null;
    skills = [];
    bytes = Uint8List(0);
    attachment = null;
    busy = false;
    removing = false;
    note = null;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    projectWatch?.cancel();
    clear();
    forgetPairing();
    pairingCode.dispose();
    arguments.dispose();
    content.dispose();
    prompt.dispose();
    port.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      setState(() {
        clear();
        installed = [];
        discovered = [];
        if (securePort == null || state != AppLifecycleState.inactive) {
          forgetPairing();
        }
      });
    } else {
      unawaited(refresh());
    }
  }

  List<String> fields(ExtensionTool tool) {
    final properties = jsonDecode(tool.inputSchema)['properties'];
    if (properties is! Map) return [];
    return [
      for (final entry in properties.entries)
        if (entry.key != 'media_base64' &&
            entry.value is Map &&
            entry.value['type'] == 'string')
          entry.key as String,
    ];
  }

  Future<void> perform(Future<void> Function(int) work) async {
    if (busy) return;
    final n = ++epoch;
    setState(() {
      busy = true;
      note = null;
    });
    try {
      if (widget.project case final project?) {
        if (!await project.verify() || !live(n)) {
          if (mounted && epoch == n) {
            setState(() {
              clear();
              forgetPairing();
              note = '项目已变化，未继续操作，请重新打开。';
            });
          }
          return;
        }
      }
      await work(n);
    } catch (e) {
      if (live(n)) {
        final id = request;
        if (id != null) unawaited(stop(id));
        setState(() {
          note = toolProblem(e);
          request = null;
        });
      }
    } finally {
      if (live(n)) setState(() => busy = false);
    }
  }

  Future<void> refresh([String? message]) async {
    setState(() {
      if (securePort == null) forgetPairing();
      clear();
      installed = [];
      discovered = [];
    });
    await perform((n) async {
      final list = await listExtensions(handle: handle);
      if (live(n)) {
        setState(() {
          installed = list;
          note = message;
        });
      }
    });
    scrollTop();
  }

  Future<bool> release(String id) async {
    try {
      return await disconnectExtensionSession(handle: handle, ticket: id);
    } catch (_) {
      return false;
    }
  }

  void forgetPairing() {
    checkTimer?.cancel();
    final id = ticket;
    ticket = null;
    securePort = null;
    if (id != null) unawaited(release(id));
  }

  void watchPairing(String id) {
    checkTimer?.cancel();
    checkTimer = Timer(const Duration(seconds: 5), () async {
      if (!mounted || ticket != id) return;
      try {
        await checkExtensionSession(handle: handle, ticket: id);
        if (mounted && ticket == id) watchPairing(id);
      } catch (_) {
        if (!mounted || ticket != id) return;
        forgetPairing();
        await refresh('本机工具连接已失效，内容已收起。请重新配对。已发出的调用不会重发。');
      }
    });
  }

  Future<void> disconnect() async {
    final id = ticket;
    if (id == null) return;
    checkTimer?.cancel();
    setState(() {
      clear();
      ticket = null;
      securePort = null;
      discovered = [];
      busy = true;
    });
    final n = epoch;
    final ok = await release(id);
    if (live(n)) {
      await refresh(
        ok ? '已断开配对，服务确认撤销。已发出的操作无法收回。' : '已清空本机视图，服务端撤销未确认。请关闭对应的工具进程。',
      );
    }
  }

  Future<void> pair() async {
    if (busy || ticket != null) return;
    final code = pairingCode.text.trim();
    setState(() {
      clear();
      discovered = [];
    });
    if (!code.startsWith('ot2.')) {
      setState(() => note = '请粘贴 Orange Tools 终端窗口中的完整配对码。');
      return;
    }
    await perform((n) async {
      final id = await beginExtensionPairing(handle: handle);
      if (!live(n)) {
        await release(id);
        return;
      }
      ticket = id;
      try {
        final number = await connectExtensionSession(
          handle: handle,
          ticket: id,
          code: code,
        );
        if (!live(n) || ticket != id) {
          await release(id);
          return;
        }
        setState(() {
          securePort = number;
          port.text = number.toString();
        });
        watchPairing(id);
        final items = await discoverExtensions(handle: handle, port: number);
        if (live(n) && ticket == id) {
          setState(() {
            discovered = items;
            note = '已核对证书，发现 ${items.length} 个工具。每次调用都需要你的批准。';
          });
        }
      } catch (_) {
        if (ticket == id) forgetPairing();
        rethrow;
      }
    });
  }

  Future<void> discover() async {
    final number = int.tryParse(port.text);
    if (number == null || number < 1024 || number > 65535) {
      setState(() => note = '请填写 1024 到 65535 之间的端口。');
      return;
    }
    setState(() {
      clear();
      discovered = [];
    });
    await perform((n) async {
      final items = await discoverExtensions(handle: handle, port: number);
      if (live(n)) {
        setState(() {
          discovered = items;
          note = items.isEmpty ? '服务未公布工具。' : '发现 ${items.length} 个工具，尚未调用。';
        });
      }
    });
  }

  Future<void> configure(
    ExtensionTool t,
    String action, [
    ExtensionPlugin? plugin,
  ]) async {
    if (action == 'update' &&
        extensionWarnings(plugin!.tool, t).isNotEmpty &&
        acknowledged != t.pin) {
      return;
    }
    await perform((n) async {
      if (action == 'update') {
        final old = plugin!;
        final result = await replaceExtension(
          handle: handle,
          previousPin: old.tool.pin,
          previousRevision: old.revision,
          pin: t.pin,
        );
        if (result.tool != t ||
            result.enabled ||
            result.revision == old.revision) {
          throw const FormatException('未能核对版本变更。');
        }
      } else if (action == 'install') {
        final result = await installExtension(handle: handle, pin: t.pin);
        if (result.tool != t || result.enabled) {
          throw const FormatException('未能核对安装记录。');
        }
      } else {
        await changeExtension(
          handle: handle,
          pin: t.pin,
          revision: plugin!.revision,
          action: action,
        );
      }
      if (!live(n)) return;
      final updated = await listExtensions(handle: handle);
      if (live(n)) {
        setState(() {
          clear();
          installed = updated;
          note = switch (action) {
            'install' => '已安装，尚未启用。',
            'update' => '版本已更换，旧批准和输出已失效。新版本需要重新启用。',
            'enable' => '已启用，每次调用仍需预览。',
            'disable' => '已停用，未使用的批准已失效。',
            _ => '已卸载并删除本机调用记录。',
          };
        });
      }
    });
    scrollTop();
  }

  Future<void> open(ExtensionPlugin p) async {
    setState(clear);
    await perform((n) async {
      final rows = await extensionHistory(
        handle: handle,
        pin: p.tool.pin,
        scope: widget.project?.scope,
      );
      if (live(n)) {
        setState(() {
          selected = p;
          history = rows;
          field = fields(p.tool).firstOrNull;
          final props = jsonDecode(p.tool.inputSchema)['properties'];
          plain = field != null && props is Map && props.length == 1;
        });
      }
    });
    scrollTop();
  }

  void plainText(String value) {
    arguments.text = value.isEmpty ? '{}' : jsonEncode({field!: value});
  }

  Future<void> importText() async {
    if (content.text.isNotEmpty) {
      setState(() => note = '请先清空当前输入，再选择文件。');
      return;
    }
    await perform((n) async {
      final types = switch (field) {
        'csv' => ['csv', 'txt'],
        'markdown' => ['md', 'txt'],
        'calendar' => ['ics', 'txt'],
        _ => ['txt', 'md'],
      };
      final picked = await channel.invokeMapMethod<String, dynamic>(
        'selectExtensionInput',
        types,
      );
      if (!live(n) || picked == null) return;
      final data = picked['content'];
      if (!types.contains(picked['extension']) ||
          data is! Uint8List ||
          data.length > 32768 ||
          data.isEmpty) {
        throw const FormatException('请选择不超过 32 KiB 的文本。');
      }
      final text = utf8.decode(data);
      if (text.contains('\u0000')) {
        throw const FormatException('请使用有效 UTF-8 文本。');
      }
      content.text = text;
      plainText(text);
      setState(() => note = '只读取了文件正文。请检查内容，尚未发送。');
    });
  }

  Future<void> saveResult(ExtensionAnswer result) async {
    await perform((n) async {
      final info = result.media!;
      final token = await channel.invokeMethod<String>(
        'choosePersonalAttachmentDestination',
        {
          'extension': info.mediaType == 'image/png' ? 'png' : 'wav',
          'sha256': info.sha256,
        },
      );
      if (token == null) return;
      var consumed = false;
      try {
        if (!live(n) || answer?.id != result.id) return;
        final plugins = await listExtensions(handle: handle);
        if (!live(n) || answer?.id != result.id) return;
        if (!plugins.any(
          (p) =>
              p.enabled &&
              p.tool.pin == result.pin &&
              p.revision == result.revision,
        )) {
          throw const FormatException('工具授权已变化，未保存。');
        }
        if (widget.project case final project?) {
          if (!await project.verify() || !live(n) || answer?.id != result.id) {
            throw const FormatException('会话已变化，未保存。');
          }
        }
        consumed = true;
        final ok = await channel.invokeMethod<bool>('savePersonalAttachment', {
          'token': token,
          'content': result.bytes,
        });
        if (live(n)) {
          setState(
            () => note = ok == true ? '已保存独立副本，未打开。' : '无法确认保存结果，请检查文件。',
          );
        }
      } finally {
        if (!consumed) {
          await channel.invokeMethod<void>(
            'discardPersonalAttachmentDestination',
            {'token': token},
          );
        }
      }
    });
  }

  Future<void> pick(ExtensionTool tool) async {
    final type = tool.assetType == 'image/png' ? 'png' : 'wav';
    await perform((n) async {
      final chosen = await const MethodChannel('orange_agent/platform')
          .invokeMapMethod<String, dynamic>('selectPersonalAttachment', [type]);
      if (!live(n) || chosen == null) return;
      final raw = chosen['content'];
      if (chosen['extension'] != type ||
          raw is! Uint8List ||
          raw.isEmpty ||
          raw.length > 640 * 1024) {
        throw const FormatException('请使用不超过 640 KiB 的指定类型文件。');
      }
      final info = await inspectLocalMedia(fileType: type, content: raw);
      if (!live(n)) return;
      if (info.mediaType != tool.assetType || info.bytes != raw.length) {
        throw const FormatException('文件类型不匹配。');
      }
      setState(() {
        bytes = raw;
        attachment = info;
      });
    });
  }

  Future<void> prepare(ExtensionPlugin p) async {
    await perform((n) async {
      final r = await reviewExtensionCall(
        handle: handle,
        scope: widget.project?.scope,
        pin: p.tool.pin,
        revision: p.revision,
        arguments: arguments.text,
        bytes: bytes,
      );
      if (!live(n)) {
        await discard(r.id);
        return;
      }
      if (r.plugin != p || r.media?.sha256 != attachment?.sha256) {
        await discard(r.id);
        throw const FormatException('文件或工具已变化。');
      }
      final ms =
          int.parse(r.expiresUnix) * 1000 -
          DateTime.now().millisecondsSinceEpoch;
      expiry = Timer(Duration(milliseconds: ms.clamp(0, 120000)), () {
        if (mounted && review?.id == r.id && !busy) {
          unawaited(refresh('批准超时，未发送。'));
        }
      });
      setState(() => review = r);
    });
    scrollTop();
  }

  Future<void> send(ExtensionReview r) async {
    expiry?.cancel();
    await perform((n) async {
      try {
        final result = await confirmExtensionCall(
          handle: handle,
          scope: widget.project?.scope,
          id: r.id,
          digest: r.digest,
        );
        if (!live(n)) {
          await discard(r.id);
          return;
        }
        if (result.id != r.id ||
            result.pin != r.plugin.tool.pin ||
            result.revision != r.plugin.revision) {
          await discard(r.id);
          throw const FormatException('工具回执不匹配。');
        }
        setState(() {
          answer = result;
          review = null;
          bytes = Uint8List(0);
          attachment = null;
          content.clear();
          prompt.clear();
          arguments.text = '{}';
        });
        expiry = Timer(const Duration(minutes: 2), () {
          if (mounted && answer?.id == r.id) unawaited(refresh('已收起本次结果。'));
        });
        watch(result);
      } catch (e) {
        if (live(n)) setState(() => review = null);
        rethrow;
      } finally {
        if (live(n)) {
          final rows = await extensionHistory(
            handle: handle,
            scope: widget.project?.scope,
            pin: r.plugin.tool.pin,
          );
          if (live(n)) setState(() => history = rows);
        }
      }
    });
    scrollTop();
  }

  void watch(ExtensionAnswer r) {
    monitor?.cancel();
    monitor = Timer(const Duration(seconds: 4), () async {
      if (!mounted || answer?.id != r.id) return;
      try {
        final tools = await listExtensions(handle: handle);
        if (!mounted || answer?.id != r.id) return;
        if (!tools.any(
          (p) => p.tool.pin == r.pin && p.revision == r.revision && p.enabled,
        )) {
          throw const FormatException();
        }
        final s = skill;
        if (s != null && summary != null) {
          final templates = await listLocalSkills(handle: handle);
          if (!mounted || answer?.id != r.id) return;
          if (!templates.any(
            (v) =>
                v.enabled && v.digest == s.digest && v.revision == s.revision,
          )) {
            setState(() {
              skill = null;
              summary = null;
              skills = [];
              note = '模板授权已变化，已收起处理结果。';
            });
          }
        }
        watch(r);
      } catch (_) {
        if (mounted && answer?.id == r.id) unawaited(refresh('无法核对授权，结果已收起。'));
      }
    });
  }

  Future<void> modelCall(
    Future<String> Function(String, String) invoke,
    void Function(String) apply,
  ) async {
    await perform((n) async {
      final model = await api.localModel();
      if (!live(n)) return;
      final id = await api.prepareLocal();
      if (!live(n)) {
        await stop(id);
        return;
      }
      request = id;
      final result = await invoke(id, model.modelId);
      if (!live(n)) return;
      request = null;
      setState(() => apply(result));
    });
  }

  void draft(ExtensionPlugin p) {
    final name = field;
    if (name == null || prompt.text.trim().isEmpty) {
      setState(() => note = '请先填写本机模型指令。');
      return;
    }
    Map<String, dynamic> obj;
    try {
      final parsed = jsonDecode(arguments.text);
      if (parsed is! Map<String, dynamic>) throw const FormatException();
      obj = parsed;
    } catch (_) {
      setState(() => note = '请先检查 JSON 参数。');
      return;
    }
    if (obj.containsKey(name)) {
      setState(() => note = '该字段已有内容，请先手动移除再生成。');
      return;
    }
    unawaited(
      modelCall(
        (id, model) => draftExtensionInput(
          handle: handle,
          scope: widget.project?.scope,
          pin: p.tool.pin,
          revision: p.revision,
          field: name,
          task: prompt.text,
          requestId: id,
          modelId: model,
        ),
        (s) {
          if (plain) content.text = s;
          obj[name] = s;
          arguments.text = const JsonEncoder.withIndent('  ').convert(obj);
          note = '已生成草稿，尚未发送。请检查输入。';
        },
      ),
    );
  }

  Future<void> templates({bool enable = false}) async {
    await perform((n) async {
      if (enable) {
        final s = skill!;
        await setLocalSkillEnabled(
          handle: handle,
          skillId: s.skillId,
          version: s.version,
          digest: s.digest,
          expectedRevision: s.revision,
          enabled: true,
        );
      }
      if (!live(n)) return;
      final list = (await listLocalSkills(handle: handle))
          .where((s) => s.tools.isEmpty)
          .toList();
      if (!live(n)) return;
      setState(() {
        skills = list;
        skill =
            list.where((s) => s.digest == skill?.digest).firstOrNull ??
            list.firstOrNull;
        summary = null;
        note = list.isEmpty ? '未找到纯文本模板。' : null;
      });
    });
  }

  void summarize() {
    final s = skill!, r = answer!;
    unawaited(
      modelCall(
        (id, model) => summarizeExtensionOutput(
          handle: handle,
          scope: widget.project?.scope,
          id: r.id,
          skillDigest: s.digest,
          skillRevision: s.revision,
          requestId: id,
          modelId: model,
        ),
        (value) => summary = value,
      ),
    );
  }

  String pretty(String raw) =>
      const JsonEncoder.withIndent('  ').convert(jsonDecode(raw));

  Future<void> previewCompute(
    String destination,
    String task,
    String excerpt,
  ) async {
    final r = answer;
    if (r == null || busy || transfer != null) return;
    if (destination == 'market' &&
        market.currentState?.acceptsExtension != true) {
      setState(
        () => note = market.currentState?.extensionProblem ?? '请先断开个人账户页的下单授权。',
      );
      scrollTop();
      return;
    }
    await perform((n) async {
      final value = await previewExtensionCompute(
        handle: handle,
        outputId: r.id,
        destination: destination,
        task: task,
        excerpt: excerpt,
      );
      if (!live(n) ||
          answer?.id != r.id ||
          value.outputId != r.id ||
          value.destination != destination ||
          (destination == 'market' &&
              market.currentState?.acceptsExtension != true)) {
        await discardExtensionCompute(
          handle: handle,
          transferId: value.transferId,
        );
        if (live(n)) setState(() => note = '会话或工具已变化，请重新预览。');
        return;
      }
      setState(() => transfer = value);
      if (destination == 'market') scrollTop();
    });
  }

  Future<void> cancelTransfer(ExtensionComputeInput input) async {
    if (busy || transfer != input) return;
    await perform((n) async {
      await discardExtensionCompute(
        handle: handle,
        transferId: input.transferId,
      );
      if (live(n)) setState(() => transfer = null);
    });
  }

  String origin(ExtensionTool t) =>
      '${t.server} · ${t.version} · 127.0.0.1:${t.port}';
  String title(String name) => switch (name) {
    'text_metrics' => '文字统计',
    'markdown_tasks' => 'Markdown 待办',
    'csv_profile' => 'CSV 列检查',
    'calendar_events' => '日历事件',
    'png_info' => 'PNG 检查',
    'wav_clip' => 'WAV 片段',
    _ => name,
  };
  @override
  Widget build(BuildContext context) {
    if (expired || widget.project?.current() == false) {
      return const Text('项目或会话已变化，请关闭并重新打开。');
    }
    if (receipts case final rows?) {
      return Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextButton.icon(
              onPressed: () => setState(() => receipts = null),
              icon: const Icon(Icons.arrow_back),
              label: const Text('返回工具列表'),
            ),
            StudioToolLog(
              events: rows,
              inSession: widget.project!.scope.sessionId != null,
            ),
          ],
        ),
      );
    }
    final p = selected, t = installing;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          key: top,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text('工具与扩展', style: Theme.of(context).textTheme.titleLarge),
                if (widget.project case final project?
                    when p == null && t == null && !busy && !expired)
                  TextButton.icon(
                    key: const ValueKey('studio-flow-open'),
                    icon: const Icon(Icons.account_tree_outlined),
                    label: const Text('工作流'),
                    onPressed: () async {
                      await showDialog<void>(
                        context: context,
                        barrierDismissible: false,
                        builder: (_) => ToolFlowDialog(
                          gateway: api,
                          scope: project.scope,
                          current: project.current,
                        ),
                      );
                      if (mounted && !expired) await refresh();
                    },
                  ),
                if (widget.project != null && p == null && t == null && !busy)
                  TextButton.icon(
                    key: const ValueKey('studio-tool-log'),
                    onPressed: showReceipts,
                    icon: const Icon(Icons.receipt_long_outlined),
                    label: const Text('工具记录'),
                  ),
                if (p != null || t != null || busy)
                  TextButton.icon(
                    onPressed: () =>
                        refresh(busy ? '已停止本机等待。已发出的调用可能仍在执行。' : null),
                    icon: const Icon(Icons.arrow_back),
                    label: Text(busy ? '停止等待' : '返回工具列表'),
                  )
                else
                  IconButton(
                    tooltip: '刷新已安装工具',
                    icon: const Icon(Icons.refresh),
                    onPressed: refresh,
                  ),
              ],
            ),
            if (p == null &&
                t == null &&
                !busy &&
                review == null &&
                answer == null)
              Wrap(
                spacing: 10,
                runSpacing: 8,
                children: [
                  for (final site in RepositorySite.values)
                    OutlinedButton.icon(
                      key: ValueKey('${site.name}-reader'),
                      icon: const Icon(Icons.source_outlined),
                      label: Text('${site.label} 仓库 · 只读'),
                      onPressed: () => showDialog<void>(
                        context: context,
                        barrierDismissible: false,
                        builder: (_) => RepositoryReader(
                          gateway: api,
                          site: site,
                          verifyProject: widget.project == null
                              ? null
                              : () async {
                                  if (!mounted || expired) return false;
                                  return await widget.project!.verify() &&
                                      mounted &&
                                      !expired;
                                },
                        ),
                      ),
                    ),
                ],
              ),
            if (widget.project == null && widget.orderInUse?.call() != true)
              PersonalOrderPanel(
                key: market,
                handle: handle,
                otherIdentity: widget.otherIdentity,
                extensionOnly: true,
                extensionInput: transfer?.destination == 'market'
                    ? transfer
                    : null,
              )
            else if (widget.project == null)
              const Text('个人账户页已有订单会话。若要用市场处理选段，请先断开原下单授权。'),
            if (securePort != null)
              Wrap(
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 10,
                children: [
                  const Icon(Icons.lock_outline, size: 18),
                  Text(
                    'Orange Tools 已配对 · 本机 $securePort',
                    key: const ValueKey('paired-status'),
                  ),
                  TextButton(
                    onPressed: disconnect,
                    key: const ValueKey('paired-end'),
                    child: const Text('断开配对'),
                  ),
                ],
              ),
            if (busy) const LinearProgressIndicator(),
            if (note != null)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 10),
                child: Text(note!, key: const ValueKey('mcp-note')),
              ),
            if (t != null) ...[
              if (replacing case final old?) ...[
                ...changes(old.tool, t),
                if (extensionWarnings(old.tool, t).isNotEmpty)
                  CheckboxListTile(
                    title: const Text('已核对本次变更，保持新版停用'),
                    subtitle: Text(extensionWarnings(old.tool, t).join('\n')),
                    value: acknowledged == t.pin,
                    onChanged: busy
                        ? null
                        : (on) => setState(
                            () => acknowledged = on == true ? t.pin : null,
                          ),
                  ),
                FilledButton(
                  key: const ValueKey('mcp-confirm-update'),
                  onPressed:
                      busy ||
                          (extensionWarnings(old.tool, t).isNotEmpty &&
                              acknowledged != t.pin)
                      ? null
                      : () => configure(t, 'update', old),
                  child: const Text('确认更换并停用'),
                ),
              ] else ...[
                ...descriptor(t),
                for (final warning in extensionWarnings(null, t)) Text(warning),
                const Text('只保存工具描述与版本摘要，不启动外部程序。请先核对服务来源，安装后默认停用。'),
                FilledButton(
                  onPressed: busy ? null : () => configure(t, 'install'),
                  child: const Text('确认安装此工具'),
                ),
              ],
            ] else if (p != null)
              ...detail(p)
            else
              ...catalog(),
          ],
        ),
      ),
    );
  }

  Iterable<Widget> catalog() sync* {
    if (securePort == null) {
      yield Text(
        '配对 Orange Tools',
        style: Theme.of(context).textTheme.titleMedium,
      );
      yield const Text(
        '打开随包的 Orange-Tools.command，复制终端中以 ot2. 开头的整行。配对码限用一次，3 分钟内有效。',
      );
      yield const SizedBox(height: 10);
      yield TextField(
        key: const ValueKey('mcp-pair-code'),
        controller: pairingCode,
        enabled: !busy,
        obscureText: true,
        autocorrect: false,
        enableSuggestions: false,
        enableIMEPersonalizedLearning: false,
        inputFormatters: [LengthLimitingTextInputFormatter(128)],
        decoration: const InputDecoration(
          labelText: '一次性配对码',
          prefixIcon: Icon(Icons.key),
          border: OutlineInputBorder(),
        ),
        onSubmitted: (_) => pair(),
      );
      yield const SizedBox(height: 8);
      yield Wrap(
        spacing: 12,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          FilledButton.icon(
            key: const ValueKey('mcp-pair'),
            onPressed: busy ? null : pair,
            icon: const Icon(Icons.link),
            label: const Text('配对并读取工具'),
          ),
          const Text('仅本次会话 · 最多 15 分钟'),
        ],
      );
      yield const Divider(height: 28);
    }

    yield const SizedBox(height: 12);
    yield Text(
      '已安装 · ${installed.length}/32',
      style: Theme.of(context).textTheme.titleMedium,
    );
    if (installed.isEmpty) {
      yield const Text('还没有工具。可先打开预览目录的 Orange-Tools.command。');
    }
    for (final p in installed) {
      yield Wrap(
        spacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          OutlinedButton.icon(
            key: ValueKey('plugin-${p.tool.name}-${p.tool.port}'),
            icon: Icon(
              p.enabled ? Icons.extension : Icons.extension_off_outlined,
            ),
            label: Text('${title(p.tool.name)} · ${p.enabled ? "已启用" : "已停用"}'),
            onPressed: busy ? null : () => open(p),
          ),
          Text(origin(p.tool), style: Theme.of(context).textTheme.bodySmall),
        ],
      );
    }
    yield const Divider(height: 30);
    yield Text('发现本机工具', style: Theme.of(context).textTheme.titleMedium);
    yield Text(
      securePort == null
          ? '普通本机 MCP 服务使用 HTTP，端口和描述无法验证身份。仅连接你信任的免费服务。随包工具请在上方配对。'
          : '指定已配对端口会使用 HTTPS。其他端口使用普通 HTTP，不附带配对凭据。',
    );
    yield const SizedBox(height: 10);
    yield Wrap(
      spacing: 12,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        SizedBox(
          width: 212,
          child: TextField(
            key: const ValueKey('mcp-port'),
            enabled: !busy,
            controller: port,
            keyboardType: TextInputType.number,
            inputFormatters: [
              FilteringTextInputFormatter.digitsOnly,
              LengthLimitingTextInputFormatter(5),
            ],
            decoration: const InputDecoration(
              prefixText: '127.0.0.1:',
              labelText: 'MCP 端口',
              border: OutlineInputBorder(),
            ),
            onChanged: (_) => setState(() {
              discovered = [];
              note = null;
            }),
          ),
        ),
        FilledButton.tonalIcon(
          onPressed: busy ? null : discover,
          icon: const Icon(Icons.search),
          label: const Text('读取工具目录'),
        ),
      ],
    );
    for (final t in discovered) {
      final found = installed
          .where((p) => p.tool.port == t.port && p.tool.name == t.name)
          .firstOrNull;
      yield const Divider();
      yield Text(title(t.name), style: Theme.of(context).textTheme.titleSmall);
      yield Text(
        '${origin(t)} · ${t.name}',
        style: Theme.of(context).textTheme.bodySmall,
      );
      yield Text(t.description, maxLines: 3, overflow: TextOverflow.ellipsis);
      yield Align(
        alignment: Alignment.centerLeft,
        child: TextButton(
          key: ValueKey('inspect-${t.name}'),
          onPressed:
              busy ||
                  found?.tool.pin == t.pin ||
                  (found != null && found.tool.server != t.server)
              ? null
              : () {
                  setState(() {
                    installing = t;
                    replacing = found;
                    acknowledged = null;
                    note = null;
                  });
                  scrollTop();
                },
          child: Text(
            found == null
                ? '核对并安装'
                : found.tool.pin == t.pin
                ? '已安装此版本'
                : found.tool.server == t.server
                ? '比较版本与权限'
                : '服务来源不同，不能直接更换',
          ),
        ),
      );
    }
  }

  Iterable<Widget> changes(ExtensionTool old, ExtensionTool next) sync* {
    yield Text(
      '核对工具更新 · ${next.name}',
      style: Theme.of(context).textTheme.titleMedium,
    );
    yield Text(
      '${old.server} · 127.0.0.1:${old.port} · ${old.version} → ${next.version}',
    );
    yield const Text('更换后新版本默认停用，旧批准和结果失效。保留调用状态，未确认的操作不会重发。');
    String rights(ExtensionTool t) => t.readOnlyHint ? '服务声明只读' : '可能产生写入或外部操作';
    yield Text('读写声明 · ${rights(old)} → ${rights(next)}');
    yield Text('媒体输入 · ${old.assetType ?? "无"} → ${next.assetType ?? "无"}');
    for (final entry in [
      ('工具描述', old.description, next.description),
      ('参数规则', pretty(old.inputSchema), pretty(next.inputSchema)),
      ('结果规则', old.outputSchema ?? '无', next.outputSchema ?? '无'),
      ('协议', old.protocol, next.protocol),
      ('版本摘要', old.pin, next.pin),
    ]) {
      if (entry.$2 != entry.$3) {
        yield SelectableText('${entry.$1}\n原版  ${entry.$2}\n新版  ${entry.$3}\n');
      }
    }
  }

  Iterable<Widget> descriptor(ExtensionTool t) sync* {
    yield Text(title(t.name), style: Theme.of(context).textTheme.titleMedium);
    yield Text('${origin(t)} · ${t.name}');
    yield Text(t.description);
    yield Text(t.readOnlyHint ? '服务声称只读，仍需单独授权。' : '可能修改数据或触发外部操作，请仔细核对。');
    yield ExpansionTile(
      title: const Text('协议、摘要与参数规则'),
      children: [
        SelectableText(
          'MCP ${t.protocol}\n${t.pin}\n输入\n${pretty(t.inputSchema)}${t.outputSchema == null ? "" : "\n输出\n${pretty(t.outputSchema!)}"}',
        ),
      ],
    );
  }

  Iterable<Widget> detail(ExtensionPlugin p) sync* {
    final t = p.tool;
    yield* descriptor(t);
    if (!p.enabled) {
      yield const Text('此工具处于停用状态。启用不会自动调用。');
      yield Wrap(
        spacing: 8,
        children: [
          FilledButton(
            onPressed: busy ? null : () => configure(t, 'enable', p),
            child: const Text('启用此版本'),
          ),
          TextButton(
            onPressed: busy
                ? null
                : () {
                    if (removing) {
                      unawaited(configure(t, 'remove', p));
                    } else {
                      setState(() => removing = true);
                    }
                  },
            child: Text(removing ? '确认卸载并清除本机记录' : '卸载工具'),
          ),
        ],
      );
    } else {
      yield Align(
        alignment: Alignment.centerLeft,
        child: TextButton(
          onPressed: busy ? null : () => configure(t, 'disable', p),
          child: const Text('停用并撤销批准'),
        ),
      );
      if (t.server == 'orange-tools-paired' && t.port != securePort) {
        yield const Text('请返回工具列表，重新配对此端口的 Orange Tools。');
        return;
      }
      if (answer case final r?) {
        yield* showAnswer(r);
      } else if (review case final r?) {
        if (widget.project != null) {
          yield const Text('本次批准仅限当前项目和会话。不会附带聊天内容，返回的文字只能在本机引用。');
        }
        yield const Text('将发送以下参数和选定附件，仅本次有效。请核对目的端口，勿发送密码、令牌或未获授权的内容。');
        yield SelectableText(r.arguments, key: const ValueKey('mcp-reviewed'));
        if (r.media case final f?) yield mediaPreview(context, f, bytes);
        yield Text('调用编号 ${r.id}');
        yield Wrap(
          spacing: 8,
          children: [
            FilledButton(
              onPressed: busy ? null : () => send(r),
              child: const Text('仅批准本次调用'),
            ),
            TextButton(
              onPressed: busy
                  ? null
                  : () {
                      expiry?.cancel();
                      unawaited(discard(r.id));
                      setState(() {
                        review = null;
                        note = '已放弃本次批准。';
                      });
                    },
              child: const Text('返回修改'),
            ),
          ],
        );
      } else {
        if (field != null) {
          yield ExpansionTile(
            title: const Text('让本机模型起草参数'),
            children: [
              const Text('仅用本机通用模型，生成后还可编辑。不会自动调用工具。'),
              DropdownButton<String>(
                value: field,
                isExpanded: true,
                items: [
                  for (final f in fields(t))
                    DropdownMenuItem(value: f, child: Text(f)),
                ],
                onChanged: busy ? null : (v) => setState(() => field = v),
              ),
              TextField(
                controller: prompt,
                enabled: !busy,
                autocorrect: false,
                enableSuggestions: false,
                decoration: const InputDecoration(labelText: '本机模型指令'),
              ),
              TextButton(
                onPressed: busy ? null : () => draft(p),
                child: const Text('生成字段草稿'),
              ),
            ],
          );
        }
        yield const SizedBox(height: 10);
        if (plain) {
          yield TextField(
            key: const ValueKey('mcp-text'),
            controller: content,
            minLines: 3,
            maxLines: 10,
            autocorrect: false,
            enableSuggestions: false,
            enabled: !busy,
            onChanged: plainText,
            decoration: InputDecoration(
              labelText: '输入 · $field',
              border: const OutlineInputBorder(),
            ),
          );
          yield Wrap(
            children: [
              TextButton.icon(
                onPressed: busy ? null : importText,
                icon: const Icon(Icons.insert_drive_file_outlined),
                label: const Text('从文件填入'),
              ),
              TextButton(
                onPressed: busy
                    ? null
                    : () {
                        content.clear();
                        plainText('');
                      },
                child: const Text('清空输入'),
              ),
            ],
          );
        } else if ((jsonDecode(t.inputSchema)['properties'] as Map?)?.length !=
                1 ||
            t.assetType == null) {
          yield TextField(
            key: const ValueKey('mcp-arguments'),
            controller: arguments,
            minLines: 3,
            maxLines: 10,
            enabled: !busy,
            autocorrect: false,
            enableSuggestions: false,
            decoration: const InputDecoration(
              labelText: 'JSON 参数',
              border: OutlineInputBorder(),
              helperText: '媒体通过下方选择器添加，不要粘贴编码数据。',
            ),
          );
        }
        if (t.assetType != null) {
          yield OutlinedButton.icon(
            onPressed: busy ? null : () => pick(t),
            icon: const Icon(Icons.attach_file),
            label: Text('选择 ${t.assetType} · 最大 640 KiB'),
          );
        }
        if (attachment case final info?) {
          yield mediaPreview(context, info, bytes);
        }
        yield FilledButton(
          onPressed: busy || (t.assetType != null && attachment == null)
              ? null
              : () => prepare(p),
          child: const Text('预览本次调用'),
        );
      }
    }
    if (history.isNotEmpty) {
      yield ExpansionTile(
        title: const Text('最近调用 · 不含正文'),
        children: [
          const Text('结果未确认的操作可能已生效。请先在原服务核对，切勿直接重复调用。'),
          for (final e in history)
            SelectableText(
              '${DateTime.fromMillisecondsSinceEpoch(int.parse(e.issuedUnix) * 1000).toString().split(".").first} · ${e.state == "completed"
                  ? "已收到结果"
                  : e.state == "tool_error"
                  ? "工具报告失败"
                  : "结果未确认"}${e.pin != t.pin ? ' · 旧版本 ${e.pin.substring(0, 12)}' : ''}\n${e.id}',
            ),
        ],
      );
    }
  }

  Future<void> cite(ExtensionAnswer r, String text) async {
    final link = widget.project;
    final p = selected;
    if (busy ||
        link == null ||
        p == null ||
        answer?.id != r.id ||
        !link.current()) {
      return;
    }
    final n = epoch;
    Future<bool> valid() async {
      if (!live(n) || answer?.id != r.id || !await link.verify()) return false;
      final raw = await readExtensionSource(
        handle: handle,
        scope: widget.project?.scope,
        id: r.id,
        pin: r.pin,
        revision: r.revision,
      );
      return live(n) && answer?.id == r.id && raw == text;
    }

    String? selectedText = text;
    if (utf8.encode(text).length > 2000) {
      selectedText = await showDialog<String>(
        context: context,
        builder: (_) => _ToolExcerpt(text, valid),
      );
    }
    if (selectedText == null ||
        !live(n) ||
        !text.contains(selectedText) ||
        selectedText.trim().isEmpty ||
        utf8.encode(selectedText).length > 2000) {
      return;
    }
    final ref = ChatReference(
      '${p.tool.name} · ${r.pin.substring(0, 12)}',
      selectedText,
      valid,
    );
    if (!await ref.valid()) {
      if (live(n)) await refresh('工具版本、结果或项目权限已变化，未引用。');
      return;
    }
    if (live(n)) await link.cite(ref);
  }

  Iterable<Widget> showAnswer(ExtensionAnswer r) sync* {
    yield Text('工具结果', style: Theme.of(context).textTheme.titleMedium);
    yield const Text('内容由服务返回。两分钟后或离开页面时清除本机显示。');
    if (transfer case final input?) {
      yield Text(
        input.destination == 'pool' ? '自有设备 · 仅本次' : '测试积分市场 · 请在上方下单面板核对',
      );
      yield SelectableText(input.prompt, key: const ValueKey('compute-exact'));
      yield const Text('取消预览会停止后续授权，无法撤回已上传的内容。已提交任务请在原设备或个人账户查看。');
      yield OutlinedButton(
        key: const ValueKey('compute-withdraw'),
        onPressed: busy ? null : () => cancelTransfer(input),
        child: const Text('撤回选段，返回工具结果'),
      );
      if (input.destination == 'pool') {
        yield OwnedPool(
          key: ValueKey(input.transferId),
          handle: handle,
          extensionInput: input,
        );
      }
      return;
    }
    final raw = r.text.trim().isNotEmpty ? r.text : r.structured ?? '';
    if (widget.project == null &&
        raw.trim().isNotEmpty &&
        r.media == null &&
        r.bytes.isEmpty &&
        selected?.tool.assetType == null) {
      yield ExtensionSelection(
        key: ValueKey(r.id),
        source: raw,
        busy: busy,
        preview: previewCompute,
      );
    }
    if (widget.project != null &&
        raw.trim().isNotEmpty &&
        r.media == null &&
        r.bytes.isEmpty &&
        selected?.tool.assetType == null) {
      yield OutlinedButton.icon(
        key: const ValueKey('mcp-project-source'),
        onPressed: busy ? null : () => cite(r, raw),
        icon: const Icon(Icons.format_quote),
        label: const Text('加入本机项目摘要'),
      );
    }
    if (r.text.isNotEmpty) {
      yield SelectableText(r.text, key: const ValueKey('mcp-answer'));
    }
    if (r.structured != null) {
      yield ExpansionTile(
        title: const Text('结构化结果'),
        children: [SelectableText(pretty(r.structured!))],
      );
    }
    if (r.media case final f?) {
      yield mediaPreview(context, f, r.bytes);
      yield OutlinedButton.icon(
        onPressed: busy ? null : () => saveResult(r),
        icon: const Icon(Icons.save_alt),
        label: const Text('另存为新文件'),
      );
    }
    if (r.text.isNotEmpty || r.structured != null) {
      yield TextButton(
        onPressed: busy ? null : () => templates(),
        child: const Text('选择本机纯文本模板'),
      );
      if (skill case final s?) {
        yield DropdownButton<LocalSkillChoice>(
          isExpanded: true,
          value: s,
          items: [
            for (final item in skills)
              DropdownMenuItem(
                value: item,
                child: Text('${item.displayName} · ${item.version}'),
              ),
          ],
          onChanged: busy
              ? null
              : (v) => setState(() {
                  skill = v;
                  summary = null;
                }),
        );
        yield SelectableText('${s.instruction}\n${s.digest}');
        if (!s.enabled) {
          yield OutlinedButton(
            onPressed: busy ? null : () => templates(enable: true),
            child: const Text('在本机启用此模板'),
          );
        } else {
          yield FilledButton(
            onPressed: busy ? null : summarize,
            child: const Text('用本机模型处理结果'),
          );
        }
        if (summary != null) {
          yield SelectableText(summary!, key: const ValueKey('mcp-summary'));
        }
      }
    }
    yield OutlinedButton(
      onPressed: busy ? null : () => open(selected!),
      child: const Text('清除结果并重新填写'),
    );
  }
}

/// Long outputs require a user-selected contiguous range, never silent clipping.
class _ToolExcerpt extends StatefulWidget {
  const _ToolExcerpt(this.text, this.valid);
  final String text;
  final Future<bool> Function() valid;
  @override
  State<_ToolExcerpt> createState() => _ToolExcerptState();
}

class _ToolExcerptState extends State<_ToolExcerpt>
    with WidgetsBindingObserver {
  String selected = '';
  Timer? check;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    watch();
  }

  void watch() {
    check = Timer(const Duration(seconds: 2), () async {
      bool valid = false;
      try {
        valid = await widget.valid();
      } catch (_) {}
      if (!mounted) return;
      if (!valid) {
        close();
      } else {
        watch();
      }
    });
  }

  void close() {
    if (mounted && ModalRoute.of(context)?.isCurrent == true) {
      Navigator.pop(context);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) close();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    check?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final size = utf8.encode(selected).length;
    return AlertDialog(
      title: Text('选择引用范围 · $size / 2000 字节'),
      content: SizedBox(
        width: 560,
        child: SingleChildScrollView(
          child: SelectableText(
            widget.text,
            onSelectionChanged: (range, reason) {
              if (!mounted) return;
              setState(
                () =>
                    selected = range.isValid && range.end <= widget.text.length
                    ? range.textInside(widget.text)
                    : '',
              );
            },
          ),
        ),
      ),
      actions: [
        TextButton(onPressed: close, child: const Text('取消')),
        FilledButton(
          onPressed: selected.trim().isEmpty || size > 2000
              ? null
              : () => Navigator.pop(context, selected),
          child: const Text('仅引用选择的文字'),
        ),
      ],
    );
  }
}
