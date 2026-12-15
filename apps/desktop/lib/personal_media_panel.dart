import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'personal_identity.dart';
import 'src/rust/api/account.dart'
    show PersonalApiEndpoint, personalApiEndpoint;
import 'src/rust/api/host.dart' show BridgeError;
import 'src/rust/api/personal_media.dart';
import 'src/rust/api/personal_jobs.dart' show JobLogin;

class PersonalMediaPanel extends StatefulWidget {
  const PersonalMediaPanel({
    super.key,
    required this.handle,
    this.otherIdentity,
  });
  final String handle;
  final VisibleIdentity? otherIdentity;
  @override
  State<PersonalMediaPanel> createState() => PersonalMediaPanelState();
}

class PersonalMediaPanelState extends State<PersonalMediaPanel>
    with WidgetsBindingObserver {
  static const _channel = MethodChannel('orange_agent/platform');
  final _expand = ExpansibleController();
  final _focus = FocusNode(skipTraversal: true);
  final _pem = TextEditingController();
  final _proof = TextEditingController();
  PersonalApiEndpoint? _endpoint;
  JobLogin? _login;
  AttachmentPage? _page;
  String? _notice, _after;
  AttachmentDraft? _draft;
  Uint8List? _bytes;
  DownloadedAttachment? _remote;
  AttachmentInfo? _opened, _deleting;
  String? _deleteKey, _progress;
  bool _writing = false;
  Timer? _draftTimer;

  final _back = <String?>[];
  Timer? _expiry, _refresh;
  bool _expanded = false, _busy = false, _linked = false, _manual = false;
  int _generation = 0;
  String get _ref => _login!.pairingHandle;
  PersonalIdentity? get visibleIdentity =>
      _page == null ? null : (userId: _page!.userId, ownerId: _page!.ownerId);
  bool _active(int g) => mounted && _expanded && g == _generation;
  void showMedia() {
    if (!_expand.isExpanded) _expand.expand();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_expanded) return;
      _focus.requestFocus();
      Scrollable.ensureVisible(context);
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didUpdateWidget(covariant PersonalMediaPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.handle != widget.handle) {
      _clear(handle: oldWidget.handle);
      _endpoint = null;
      if (_expanded) _discover();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _clear();
    _pem.dispose();
    _proof.dispose();
    _expand.dispose();
    _focus.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!_expanded) return;
    if (state != AppLifecycleState.resumed) {
      if (_login != null && !_linked && !_busy) {
        _proof.clear();
        return;
      }
      setState(() {
        _clear();
        _endpoint = null;
      });
    } else if (_endpoint == null) {
      _discover();
    }
  }

  Future<void> _retire(String handle, JobLogin login, int generation) async {
    try {
      await disconnectMediaLogin(
        handle: handle,
        pairingHandle: login.pairingHandle,
      );
    } catch (_) {
      if (_active(generation)) {
        setState(() => _notice = '本机已断开，服务端撤销尚未确认。');
      }
    }
  }

  void _clear({String? handle, String? message}) {
    if (_writing) message = '传输结果待核对。请重新登录，按原编号只读查询。';
    ++_generation;
    _expiry?.cancel();
    _refresh?.cancel();
    final login = _login;
    _pem.clear();
    _proof.clear();
    _linked = false;
    _manual = false;
    _busy = false;
    _drop();
    _progress = null;
    _writing = false;
    _after = null;
    _back.clear();
    _page = null;
    _login = null;
    _notice = message;
    if (login != null) {
      unawaited(_retire(handle ?? widget.handle, login, _generation));
    }
  }

  void _expire(int seconds) {
    _expiry?.cancel();
    _expiry = Timer(Duration(seconds: seconds), () {
      if (mounted) setState(() => _clear(message: '附件授权已到期，请重新登录。'));
    });
  }

  Future<void> _discover() async {
    final g = _generation;
    try {
      final endpoint = await personalApiEndpoint(handle: widget.handle);
      if (_active(g)) setState(() => _endpoint = endpoint);
    } catch (_) {
      if (_active(g)) setState(() => _notice = '无法核对个人服务地址。');
    }
  }

  Future<void> _begin() async {
    if (_busy || _endpoint == null || _login != null) return;
    final g = ++_generation;
    final handle = widget.handle;
    final origin = _endpoint!.origin;
    final pem = _pem.text.trim();
    setState(() {
      _busy = true;
      _notice = null;
    });
    try {
      final login = await beginMediaLogin(
        handle: handle,
        localCertificatePem: pem.isEmpty ? null : pem,
      );
      final prefix =
          '$origin/api/v1/auth/desktop-media?grant=${login.pairingId}&verifier=';
      if (!_active(g) ||
          !RegExp(
            r'^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$',
          ).hasMatch(login.pairingId) ||
          !login.loginUrl.startsWith(prefix) ||
          !RegExp(r'^[a-f0-9]{64}$')
              .hasMatch(login.loginUrl.substring(prefix.length))) {
        await _retire(handle, login, g);
        throw StateError('Invalid attachment login');
      }
      setState(() {
        _busy = false;
        _login = login;
        _manual = true;
        _pem.clear();
      });
      _expire(480);
      final opened = await _channel.invokeMethod<bool>(
        'openPersonalJobLogin',
        login.loginUrl,
      );
      if (_active(g) && opened == true) setState(() => _manual = false);
    } catch (_) {
      if (_active(g) && _login == null) {
        setState(() => _clear(message: '无法开始附件配对，请核对地址和证书。'));
      }
    }
  }

  Future<void> _confirm() async {
    if (_busy || _linked || _login == null) return;
    final g = ++_generation;
    final proof = _proof.text.trim();
    setState(() {
      _busy = true;
      _proof.clear();
    });
    try {
      final seconds = await confirmMediaLogin(
        handle: widget.handle,
        pairingHandle: _ref,
        proof: proof,
      );
      if (!_active(g)) return;
      if (seconds <= 0 || seconds > 600) {
        throw StateError('Invalid grant expiry');
      }
      _linked = true;
      _expire(seconds);
      await _load();
    } catch (_) {
      if (_active(g)) setState(() => _clear(message: '附件授权失败。'));
    }
  }

  void _drop() {
    _draftTimer?.cancel();
    _bytes = null;
    _draft = null;
    _deleting = null;
    _deleteKey = null;
    _opened = null;
    _remote = null;
  }

  bool _same(AttachmentPage p) =>
      canDisplayPersonalRead(widget.otherIdentity, p.userId, p.ownerId) &&
      (_page == null ||
          visibleIdentity == (userId: p.userId, ownerId: p.ownerId));
  bool _allowed(int g) {
    if (!_active(g) || !_linked || _page == null) return false;
    if (_same(_page!)) return true;
    setState(() => _clear(message: accountConflict));
    return false;
  }

  String _code(Object error) => switch (error) {
    BridgeError e => e.code,
    PlatformException e => e.code,
    _ => '',
  };
  String _error(Object e) => switch (_code(e)) {
    'MEDIA_TOO_LARGE' => '文件过大或解码后超限，请缩小图像、剪短音频或减少文本。',
    'MEDIA_INVALID' => '内容与格式或摘要不符。请重新导出为支持的 PNG、PCM WAV 或 UTF-8 文本。',
    'MEDIA_FORMAT' => '不支持该编码。请选择 8 位 RGB/RGBA PNG、16 位 PCM WAV 或 UTF-8 文本。',
    'MEDIA_FILE_UNAVAILABLE' => '文件无法读取、发生变化或包含链接。请选择原始普通文件。',
    'MEDIA_EXPIRED' => '附件已过期或删除，无法下载。请刷新列表。',
    'MEDIA_NOT_FOUND' => '当前账户下没有可核对的版本。请检查原账户和编号，切勿自动重传。',
    'MEDIA_IN_USE' || 'MEDIA_CONFLICT' => '附件仍被引用、正在传输或版本冲突，请刷新后再核对。',
    'MEDIA_CAPACITY' => '附件空间已满，请先检查占用情况。',
    'MEDIA_REVIEW_EXPIRED' => '确认已过期，请重新检查文件。',
    'MEDIA_JOURNAL' => '无法保存恢复记录，请检查磁盘空间。',
    'MEDIA_DESTINATION' => '无法保存，请指定新的同类型文件。不会覆盖已有文件。',
    'MEDIA_BUSY' || 'PICKER_BUSY' => '另一个文件操作还在进行，请稍后重试。',
    _ => '连接或传输未确认。请检查网络并只读核对原编号。',
  };

  void _schedule() {
    _refresh?.cancel();
    if (!_expanded || !_linked) return;
    final g = _generation;
    _refresh = Timer(const Duration(seconds: 10), () {
      if (!_active(g)) return;
      if (_busy) {
        _schedule();
        return;
      }
      unawaited(_load(after: _after, background: true));
    });
  }

  Future<void> _load({
    String? after,
    bool next = false,
    bool previous = false,
    bool background = false,
    String? notice,
  }) async {
    if (!_linked) return;
    final g = ++_generation;
    _refresh?.cancel();
    if (!background) {
      setState(() {
        _busy = true;
        _progress = '正在核对附件和保留期…';
        _drop();
      });
    }
    try {
      final page = await listAttachments(
        handle: widget.handle,
        pairingHandle: _ref,
        after: after,
      );
      if (!_active(g)) return;
      if (!_same(page)) {
        setState(() => _clear(message: accountConflict));
        return;
      }
      setState(() {
        if (next) _back.add(_after);
        if (previous && _back.isNotEmpty) _back.removeLast();
        if (!next && !previous && after == null) _back.clear();
        _page = page;
        _after = after;
        _busy = false;
        _progress = null;
        if (!background) _notice = notice;
        final active = _opened ?? _deleting;
        if (active != null &&
            !page.items.any(
              (item) =>
                  item.uploadId == active.uploadId &&
                  item.versionId == active.versionId &&
                  item.sha256 == active.sha256 &&
                  !item.expired,
            )) {
          _drop();
          _notice = '原附件已失效，已清除预览和确认。';
        }
      });
      _schedule();
    } catch (_) {
      if (_active(g)) {
        setState(() => _clear(message: '无法重新确认附件权限，已清空视图。请重新登录后核对。'));
      }
    }
  }

  Future<void> _run(
    String progress,
    Future<void> Function(int) work, {
    bool writing = false,
  }) async {
    if (_busy || !_allowed(_generation)) return;
    final g = ++_generation;
    _refresh?.cancel();
    setState(() {
      _progress = progress;
      _busy = true;
      _notice = null;
      _writing = writing;
    });
    try {
      await work(g);
    } catch (error) {
      if (!_active(g)) return;
      final code = _code(error);
      if (const {
        'ACCOUNT_KEY_INACTIVE',
        'ACCOUNT_SCOPE_DENIED',
        'MEDIA_SESSION_CHANGED',
      }.contains(code)) {
        setState(() => _clear(message: '附件授权已失效，已清空视图。'));
        return;
      }
      final message = _error(error);
      setState(() {
        _drop();
        _writing = false;
        _notice = message;
      });
      if (writing || code == 'MEDIA_EXPIRED' || code == 'MEDIA_NOT_FOUND') {
        await _load(notice: message);
      }
    } finally {
      if (_active(g)) {
        setState(() {
          _busy = false;
          _progress = null;
          _writing = false;
        });
        _schedule();
      }
    }
  }

  void _expireDraft() {
    _draftTimer?.cancel();
    _draftTimer = Timer(const Duration(seconds: 120), () {
      if (mounted && (_draft != null || _deleting != null)) {
        setState(() {
          _drop();
          _notice = '确认已过期，未发送文件操作。';
        });
      }
    });
  }

  Future<void> _pick() => _run('正在本机检查文件…', (g) async {
    _drop();
    final formats = _page!.limits.formats;
    final chosen = await _channel.invokeMapMethod<String, dynamic>(
      'selectPersonalAttachment',
      formats,
    );
    if (chosen == null || !_allowed(g)) return;
    final bytes = chosen['content'] as Uint8List;
    final ext = chosen['extension'] as String;
    if (!formats.contains(ext)) throw PlatformException(code: 'MEDIA_FORMAT');
    final draft = await prepareAttachment(
      handle: widget.handle,
      pairingHandle: _ref,
      extension_: ext,
      content: bytes,
    );
    if (!_allowed(g)) return;
    if (bytes.length != draft.preview.bytes) {
      throw PlatformException(code: 'MEDIA_INVALID');
    }
    _bytes = bytes;
    _draft = draft;
    _expireDraft();
  });
  Future<void> _dismiss() => _run('正在清除本地确认…', (g) async {
    _drop();
    await discardAttachment(handle: widget.handle, pairingHandle: _ref);
  });
  Future<void> _upload() => _run('正在上传并校验原始字节…', (g) async {
    final draft = _draft!;
    final bytes = _bytes!;
    _drop();
    final state = await uploadAttachment(
      handle: widget.handle,
      pairingHandle: _ref,
      confirmation: draft.confirmation,
      confirmed: true,
      content: bytes,
    );
    if (!_allowed(g)) return;
    _writing = false;
    if (state != 'available') {
      throw PlatformException(code: 'MEDIA_UNCONFIRMED');
    }
    await _load(notice: '上传已确认，附件可用。');
  }, writing: true);
  Future<void> _reviewDelete(AttachmentInfo item) =>
      _run('正在核对要删除的版本…', (g) async {
        _drop();
        final key = await prepareAttachmentDeletion(
          handle: widget.handle,
          pairingHandle: _ref,
          uploadId: item.uploadId,
          versionId: item.versionId,
        );
        if (!_allowed(g)) return;
        _deleteKey = key;
        _deleting = item;
        _expireDraft();
      });
  Future<void> _delete() => _run('正在确认删除…', (g) async {
    final key = _deleteKey!;
    _drop();
    final state = await deleteAttachment(
      handle: widget.handle,
      pairingHandle: _ref,
      confirmation: key,
      confirmed: true,
    );
    if (!_allowed(g)) return;
    _writing = false;
    if (state != 'deleted') throw PlatformException(code: 'MEDIA_UNCONFIRMED');
    await _load(notice: '原版本已逻辑删除，不能再下载。');
  }, writing: true);

  Future<void> _recover(PendingAttachment op) => _run('正在只读核对原编号…', (g) async {
    final state = await recoverAttachment(
      handle: widget.handle,
      pairingHandle: _ref,
      uploadId: op.uploadId,
    );
    if (!_allowed(g)) return;
    await _load(
      notice: switch (state) {
        'deleted' => '原版本已删除。',
        'available' => op.deleting ? '原版本仍存在，未确认删除。' : '原附件已上传，无需重传。',
        _ => '原操作尚未发布，请稍后核对。',
      },
    );
  });

  Future<void> _download(AttachmentInfo item, {bool save = false}) => _run(
    save ? '正在准备保存…' : '正在下载并核验附件…',
    (g) async {
      _drop();
      String? destination;
      try {
        if (save) {
          destination = await _channel.invokeMethod<String>(
            'choosePersonalAttachmentDestination',
            {'extension': _ext(item.mediaType), 'sha256': item.sha256},
          );
          if (destination == null || !_allowed(g)) return;
        }
        final data = await downloadAttachment(
          handle: widget.handle,
          pairingHandle: _ref,
          uploadId: item.uploadId,
          versionId: item.versionId,
        );
        if (!_allowed(g)) return;
        if (data.preview.sha256 != item.sha256 ||
            data.content.length != item.bytes ||
            data.preview.mediaType != item.mediaType) {
          throw PlatformException(code: 'MEDIA_INVALID');
        }
        if (destination != null) {
          final target = destination;
          destination = null;
          final saved = await _channel.invokeMethod<bool>(
            'savePersonalAttachment',
            {'token': target, 'content': data.content},
          );
          if (!_allowed(g)) return;
          if (saved != true) throw PlatformException(code: 'MEDIA_DESTINATION');
          _notice = '副本已保存，未自动打开。';
        } else {
          _remote = data;
          _opened = item;
        }
      } finally {
        if (destination != null) {
          try {
            await _channel.invokeMethod<void>(
              'discardPersonalAttachmentDestination',
              {'token': destination},
            );
          } catch (_) {
            if (_active(g)) _notice = '未确认释放保存位置，请重新选择。';
          }
        }
      }
    },
  );

  String _due(AttachmentInfo item) {
    if (item.protected) return '使用中，暂不可删除';
    if (item.expired) return '已过期';
    final stamp = int.tryParse(item.dueUnix ?? '');
    if (stamp == null) return '期限待核对';
    return '到期 ${DateTime.fromMillisecondsSinceEpoch(stamp * 1000).toLocal().toString().substring(0, 16)}';
  }

  Widget _attachment(AttachmentInfo item) {
    final ready = item.state == 'available' && !item.expired && !_busy;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Divider(),
        Text(
          '${_ext(item.mediaType).toUpperCase()} · ${_size(item.bytes)} · ${item.state == "staging" ? "待上传" : _due(item)}',
        ),
        SelectableText(
          '编号 ${item.uploadId}',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        Wrap(
          children: [
            TextButton(
              key: ValueKey('media-view-${item.uploadId}'),
              onPressed: ready ? () => _download(item) : null,
              child: const Text('预览'),
            ),
            TextButton(
              key: ValueKey('media-save-${item.uploadId}'),
              onPressed: ready ? () => _download(item, save: true) : null,
              child: const Text('另存为'),
            ),
            TextButton(
              key: ValueKey('media-delete-${item.uploadId}'),
              onPressed: _busy || item.protected
                  ? null
                  : () => _reviewDelete(item),
              child: const Text('删除'),
            ),
          ],
        ),
        if (_opened?.uploadId == item.uploadId && _remote != null) ...[
          mediaPreview(context, _remote!.preview, _remote!.content),
          TextButton(
            onPressed: () => setState(_drop),
            child: const Text('关闭预览'),
          ),
        ],
      ],
    );
  }

  Widget _attachments(AttachmentPage page) {
    final limits = page.limits;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SelectableText('个人账户 ${page.ownerId}'),
        if (limits.formats.contains('png'))
          Text(
            'PNG · 8 位 RGB/RGBA 非交错 · 边长最多 ${limits.pngSide} · 最多 ${limits.pngPixels} 像素 · ${_size(limits.pngBytes)}',
          ),
        if (limits.formats.contains('wav'))
          Text(
            'WAV · 16 位 PCM 标准文件头 · 单或双声道 · 最长 ${limits.wavSeconds} 秒 · ${_size(limits.wavBytes)}',
          ),
        if (limits.formats.contains('txt'))
          Text('TXT · UTF-8 纯文本 · ${_size(limits.textBytes)}'),
        if (_draft case final draft?) ...[
          const Divider(),
          const Text('本机预览 · 尚未上传'),
          mediaPreview(context, draft.preview, _bytes!),
          Text(
            '将把以上文件完整保存到 ${_endpoint!.origin} 的个人附件。未被引用时，发布后保留 ${limits.publishedSeconds ~/ 3600} 小时。不会发起推理。',
          ),
          Wrap(
            children: [
              FilledButton(
                key: const ValueKey('media-upload'),
                onPressed: _busy ? null : _upload,
                child: const Text('确认上传此附件'),
              ),
              TextButton(
                onPressed: _busy ? null : _dismiss,
                child: const Text('放弃上传'),
              ),
            ],
          ),
        ] else if (_deleting case final item?) ...[
          const Divider(),
          SelectableText(
            '确认删除附件 ${item.uploadId}？\n版本 ${item.versionId}\n删除后不能再下载。物理清理由服务端另行完成。',
          ),
          Wrap(
            children: [
              FilledButton(
                key: const ValueKey('media-confirm-delete'),
                onPressed: _busy ? null : _delete,
                child: const Text('确认删除原版本'),
              ),
              TextButton(
                onPressed: _busy ? null : _dismiss,
                child: const Text('保留附件'),
              ),
            ],
          ),
        ] else ...[
          Wrap(
            children: [
              FilledButton.icon(
                key: const ValueKey('media-pick'),
                onPressed: _busy ? null : _pick,
                icon: const Icon(Icons.attach_file),
                label: const Text('选择本地文件'),
              ),
              TextButton(
                key: const ValueKey('media-refresh'),
                onPressed: _busy ? null : () => _load(),
                child: const Text('刷新附件'),
              ),
            ],
          ),
          for (final op in page.pending)
            TextButton(
              onPressed: _busy ? null : () => _recover(op),
              child: Text('只读核对${op.deleting ? "删除" : "上传"} · ${op.uploadId}'),
            ),
          if (page.items.isEmpty) const Text('暂无个人附件。'),
          for (final item in page.items) _attachment(item),
          if (_back.isNotEmpty || page.nextCursor != null)
            Wrap(
              children: [
                TextButton(
                  onPressed: _busy || _back.isEmpty
                      ? null
                      : () => _load(after: _back.last, previous: true),
                  child: const Text('上一页'),
                ),
                TextButton(
                  onPressed: _busy || page.nextCursor == null
                      ? null
                      : () => _load(after: page.nextCursor, next: true),
                  child: const Text('下一页'),
                ),
              ],
            ),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) => Card(
    child: ExpansionTile(
      controller: _expand,
      title: Focus(focusNode: _focus, child: const Text('个人附件')),
      leading: const Icon(Icons.attach_file),
      onExpansionChanged: (v) {
        setState(() {
          _expanded = v;
          _endpoint = null;
          _clear();
        });
        if (v) _discover();
      },
      expandedCrossAxisAlignment: CrossAxisAlignment.start,
      childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
      children: [
        if (_endpoint case final endpoint?) ...[
          Text('服务地址 · ${endpoint.origin}'),
          if (_login == null) ...[
            const Text('单独授权上传、预览、下载和删除本人的附件。文件只保存在个人空间，上传不会下单或发给推理设备。'),
            if (endpoint.allowLocalDevelopmentCertificate)
              TextField(
                key: const ValueKey('media-ca'),
                controller: _pem,
                enabled: !_busy,
                minLines: 2,
                maxLines: 4,
                decoration: const InputDecoration(labelText: '开发服务证书'),
              ),
            FilledButton(
              key: const ValueKey('media-login'),
              onPressed: _busy ? null : _begin,
              child: const Text('登录并管理个人附件'),
            ),
          ] else if (!_linked) ...[
            SelectableText('配对编号 ${_login!.pairingId}'),
            if (_manual) SelectableText(_login!.loginUrl),
            TextField(
              key: const ValueKey('media-proof'),
              controller: _proof,
              obscureText: true,
              autocorrect: false,
              enableSuggestions: false,
              enabled: !_busy,
              decoration: const InputDecoration(labelText: '一次性配对码'),
            ),
            FilledButton(
              onPressed: _busy ? null : _confirm,
              child: const Text('确认附件管理配对'),
            ),
          ],
          if (_login != null)
            TextButton(
              onPressed: () => setState(() => _clear()),
              child: const Text('断开附件授权'),
            ),
        ],
        if (_busy) const LinearProgressIndicator(),
        if (_progress != null) Text(_progress!),
        if (_notice != null) Text(_notice!),
        if (_page case final page?) _attachments(page),
      ],
    ),
  );
}

// Decode verified PNG data without populating Flutter's global image cache.
class _LocalImage extends StatefulWidget {
  const _LocalImage({super.key, required this.bytes});
  final Uint8List bytes;
  @override
  State<_LocalImage> createState() => _LocalImageState();
}

class _LocalImageState extends State<_LocalImage> {
  ui.Image? image;
  bool failed = false;
  @override
  void initState() {
    super.initState();
    unawaited(_decode());
  }

  Future<void> _decode() async {
    ui.Codec? codec;
    try {
      codec = await ui.instantiateImageCodec(
        widget.bytes,
        targetWidth: 600,
        allowUpscaling: false,
      );
      final frame = await codec.getNextFrame();
      if (!mounted) {
        frame.image.dispose();
        return;
      }
      setState(() => image = frame.image);
    } catch (_) {
      if (mounted) setState(() => failed = true);
    } finally {
      codec?.dispose();
    }
  }

  @override
  void dispose() {
    image?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => failed
      ? const Text('无法显示此图像，请重新选择。')
      : RawImage(image: image, height: 180, fit: BoxFit.contain);
}

String _ext(String media) => switch (media) {
  'image/png' => 'png',
  'audio/wav' => 'wav',
  'text/plain' => 'txt',
  _ => throw PlatformException(code: 'MEDIA_FORMAT'),
};
String _size(int n) => n >= 1048576
    ? '${(n / 1048576).toStringAsFixed(1)} MiB'
    : n >= 1024
    ? '${(n / 1024).toStringAsFixed(1)} KiB'
    : '$n 字节';

Widget mediaPreview(
  BuildContext context,
  AttachmentPreview info,
  Uint8List bytes,
) {
  return Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text('${_ext(info.mediaType).toUpperCase()} · ${_size(info.bytes)}'),
      if (info.mediaType == 'image/png') ...[
        Text('${info.width} × ${info.height} 像素'),
        _LocalImage(key: ValueKey(info.sha256), bytes: bytes),
      ] else if (info.mediaType == 'audio/wav') ...[
        Text(
          '${info.rate} Hz · ${info.channels} 声道 · ${(info.durationMs / 1000).toStringAsFixed(2)} 秒',
        ),
        SizedBox(
          height: 60,
          child: Row(
            children: [
              for (final peak in info.peaks)
                Expanded(
                  child: Center(
                    child: FractionallySizedBox(
                      widthFactor: .7,
                      heightFactor: (peak / 32768).clamp(.025, 1.0),
                      child: ColoredBox(
                        color: Theme.of(context).colorScheme.primary,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ] else if (info.mediaType == 'text/plain') ...[
        Text('${info.characters} 个字符'),
        ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 160),
          child: SingleChildScrollView(
            child: SelectableText(utf8.decode(bytes)),
          ),
        ),
      ],
      SelectableText(
        'SHA-256 ${info.sha256}',
        style: Theme.of(context).textTheme.bodySmall,
      ),
    ],
  );
}

/// This deliberately holds no account, route, upload action or payment state.
class LocalMediaPanel extends StatefulWidget {
  const LocalMediaPanel({super.key});
  @override
  State<LocalMediaPanel> createState() => _LocalMediaPanelState();
}

class _LocalMediaPanelState extends State<LocalMediaPanel>
    with WidgetsBindingObserver {
  static const channel = MethodChannel('orange_agent/platform');
  AttachmentPreview? details;
  Uint8List? bytes;
  String? error;
  bool busy = false;
  Timer? expire;
  int epoch = 0;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  void reset() {
    epoch++;
    expire?.cancel();
    bytes = null;
    details = null;
    error = null;
    busy = false;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) setState(reset);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    reset();
    super.dispose();
  }

  Future<void> choose() async {
    if (busy) return;
    setState(() {
      reset();
      busy = true;
    });
    final ticket = epoch;
    try {
      final picked = await channel.invokeMapMethod<String, dynamic>(
        'selectLocalMedia',
        const ['png', 'wav', 'txt'],
      );
      if (!mounted || ticket != epoch || picked == null) return;
      final type = picked['extension'], data = picked['content'];
      if (!const ['png', 'wav', 'txt'].contains(type) ||
          data is! Uint8List ||
          data.isEmpty ||
          data.length > (type == 'txt' ? 65536 : 16 * 1024 * 1024)) {
        throw const FormatException('Invalid local file');
      }
      final value = await inspectLocalMedia(
        fileType: type as String,
        content: data,
      );
      if (!mounted || ticket != epoch) return;
      if (value.bytes != data.length || _ext(value.mediaType) != type) {
        throw const FormatException('Unexpected media type');
      }
      setState(() {
        details = value;
        bytes = data;
        expire = Timer(const Duration(minutes: 2), () {
          if (mounted && ticket == epoch) setState(reset);
        });
      });
    } catch (e) {
      if (mounted && ticket == epoch) {
        final code = e is BridgeError
            ? e.code
            : e is PlatformException
            ? e.code
            : '';
        setState(
          () => error = switch (code) {
            'MEDIA_TOO_LARGE' => '文件超过本机检查上限。',
            'MEDIA_FORMAT' => '只支持标准 PNG、16 位 PCM WAV 和 UTF-8 文本。',
            _ => '无法检查该文件，请核对文件格式、完整性和访问权限。',
          },
        );
      }
    } finally {
      if (mounted && ticket == epoch) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final info = details;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Wrap(
              spacing: 12,
              children: [
                OutlinedButton.icon(
                  icon: const Icon(Icons.perm_media_outlined),
                  label: const Text('本机检查 PNG、WAV 或 TXT'),
                  onPressed: busy ? null : choose,
                ),
                if (info != null || busy)
                  TextButton(
                    onPressed: () => setState(reset),
                    child: const Text('清除本机预览'),
                  ),
              ],
            ),
            const Text('离线核对图像尺寸、音频波形或文本。不会上传或调用模型。'),
            if (busy) const LinearProgressIndicator(),
            if (error != null) Text(error!),
            if (info != null && bytes != null) ...[
              mediaPreview(context, info, bytes!),
              if (info.mediaType == 'audio/wav' &&
                  info.peaks.every((p) => p == 0))
                const Text('所有采样均为静音。'),
              if (info.mediaType == 'audio/wav' &&
                  info.peaks.any((p) => p >= 32767))
                const Text('有采样接近满幅，请检查录音是否削波。'),
              const Text('预览将在两分钟后或窗口失焦时清除。'),
            ],
          ],
        ),
      ),
    );
  }
}
