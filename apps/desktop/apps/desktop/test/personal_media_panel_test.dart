import 'dart:async';
import 'dart:convert';
import 'dart:typed_data' show Uint16List;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/personal_identity.dart';
import 'package:orange_desktop/personal_media_panel.dart';
import 'package:orange_desktop/src/rust/api/account.dart';
import 'package:orange_desktop/src/rust/api/host.dart' show BridgeError;
import 'package:orange_desktop/src/rust/api/personal_jobs.dart';
import 'package:orange_desktop/src/rust/api/personal_media.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

class Media implements RustLibApi {
  PersonalIdentity? other;
  int reads = 0,
      uploads = 0,
      deletes = 0,
      downloads = 0,
      retired = 0,
      saves = 0,
      lookups = 0;
  bool exists = false,
      expired = false,
      protected = false,
      revoked = false,
      failUpload = false,
      pending = false,
      cancelSave = false;
  String? reject;
  Completer<DownloadedAttachment>? delayed;
  final bytes = Uint8List.fromList(utf8.encode('attachment only'));
  AttachmentPreview get preview => AttachmentPreview(
    bytes: bytes.length,
    sha256: 'ab' * 32,
    mediaType: 'text/plain',
    width: 0,
    height: 0,
    rate: 0,
    channels: 0,
    durationMs: 0,
    peaks: Uint16List(0),
    characters: bytes.length,
  );
  AttachmentInfo get row => AttachmentInfo(
    uploadId: 'id',
    versionId: 'version',
    mediaType: 'text/plain',
    sha256: 'ab' * 32,
    bytes: bytes.length,
    state: 'available',
    dueUnix: '1900000000',
    protected: protected,
    expired: expired,
  );
  @override
  Future<PersonalApiEndpoint> crateApiAccountPersonalApiEndpoint({
    required String handle,
  }) async => const PersonalApiEndpoint(
    origin: 'https://service.invalid',
    allowLocalDevelopmentCertificate: false,
  );
  @override
  Future<JobLogin> crateApiPersonalMediaBeginMediaLogin({
    required String handle,
    String? localCertificatePem,
  }) async {
    const gid = 'a9838abd-5ad1-4387-aa40-1945227ee2b3';
    return JobLogin(
      pairingId: gid,
      pairingHandle: 'media-only',
      loginUrl:
          'https://service.invalid/api/v1/auth/desktop-media?grant=$gid&verifier=${"a" * 64}',
    );
  }

  @override
  Future<int> crateApiPersonalMediaConfirmMediaLogin({
    required String handle,
    required String pairingHandle,
    required String proof,
  }) async {
    expect(pairingHandle, 'media-only');
    expect(proof, 'b' * 32);
    return 600;
  }

  @override
  Future<void> crateApiPersonalMediaDisconnectMediaLogin({
    required String handle,
    required String pairingHandle,
  }) async {
    retired++;
  }

  @override
  Future<AttachmentPage> crateApiPersonalMediaListAttachments({
    required String handle,
    required String pairingHandle,
    String? after,
  }) async {
    reads++;
    if (revoked) {
      throw const BridgeError(
        code: 'ACCOUNT_KEY_INACTIVE',
        correlationId: 'test',
      );
    }
    return AttachmentPage(
      userId: 'alice',
      ownerId: 'owner',
      items: [if (exists) row],
      pending: [
        if (pending) const PendingAttachment(uploadId: 'id', deleting: false),
      ],
      limits: const MediaLimits(
        formats: ['txt'],
        pngBytes: 1,
        pngSide: 1,
        pngPixels: 1,
        wavBytes: 1,
        wavSeconds: 1,
        textBytes: 65536,
        stagingSeconds: 3600,
        publishedSeconds: 86400,
      ),
    );
  }

  @override
  Future<AttachmentDraft> crateApiPersonalMediaPrepareAttachment({
    required String handle,
    required String pairingHandle,
    required String extension_,
    required List<int> content,
  }) async {
    expect(extension_, 'txt');
    expect(content, bytes);
    if (reject != null) {
      throw BridgeError(code: reject!, correlationId: 'test');
    }
    return AttachmentDraft(
      uploadId: 'id',
      confirmation: 'upload-ticket',
      preview: preview,
    );
  }

  @override
  Future<void> crateApiPersonalMediaDiscardAttachment({
    required String handle,
    required String pairingHandle,
  }) async {}
  @override
  Future<String> crateApiPersonalMediaUploadAttachment({
    required String handle,
    required String pairingHandle,
    required String confirmation,
    required bool confirmed,
    required List<int> content,
  }) async {
    expect(confirmation, 'upload-ticket');
    expect(confirmed, isTrue);
    expect(content, bytes);
    uploads++;
    exists = true;
    if (failUpload) {
      pending = true;
      throw const BridgeError(code: 'MEDIA_UNCONFIRMED', correlationId: 'test');
    }
    return 'available';
  }

  @override
  Future<String> crateApiPersonalMediaRecoverAttachment({
    required String handle,
    required String pairingHandle,
    required String uploadId,
  }) async {
    expect(uploadId, 'id');
    lookups++;
    pending = false;
    return 'available';
  }

  @override
  Future<DownloadedAttachment> crateApiPersonalMediaDownloadAttachment({
    required String handle,
    required String pairingHandle,
    required String uploadId,
    required String versionId,
  }) async {
    expect(uploadId, 'id');
    expect(versionId, 'version');
    downloads++;
    if (delayed != null) return delayed!.future;
    return DownloadedAttachment(preview: preview, content: bytes);
  }

  @override
  Future<String> crateApiPersonalMediaPrepareAttachmentDeletion({
    required String handle,
    required String pairingHandle,
    required String uploadId,
    required String versionId,
  }) async {
    expect(uploadId, 'id');
    expect(versionId, 'version');
    return 'delete-ticket';
  }

  @override
  Future<String> crateApiPersonalMediaDeleteAttachment({
    required String handle,
    required String pairingHandle,
    required String confirmation,
    required bool confirmed,
  }) async {
    expect(confirmation, 'delete-ticket');
    expect(confirmed, isTrue);
    deletes++;
    exists = false;
    return 'deleted';
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  Finder key(String k) => find.byKey(ValueKey('media-$k'));
  Future<void> tap(WidgetTester t, Finder f) async {
    await t.ensureVisible(f);
    await t.pumpAndSettle();
    await t.tap(f);
    await t.pump();
  }

  Future<Media> start(WidgetTester t, {bool existing = false}) async {
    final api = Media()..exists = existing;
    RustLib.initMock(api: api);
    addTearDown(RustLib.dispose);
    const channel = MethodChannel('orange_agent/platform');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'openPersonalJobLogin':
          expect(call.arguments, contains('desktop-media?'));
          return true;
        case 'selectPersonalAttachment':
          expect(call.arguments, ['txt']);
          return {'content': api.bytes, 'extension': 'txt'};
        case 'choosePersonalAttachmentDestination':
          return api.cancelSave ? null : 'save-target';
        case 'savePersonalAttachment':
          expect(call.arguments['token'], 'save-target');
          expect(call.arguments['content'], api.bytes);
          api.saves++;
          return true;
        case 'discardPersonalAttachmentDestination':
          return null;
        default:
          throw StateError('unexpected native operation');
      }
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: PersonalMediaPanel(
              handle: 'host',
              otherIdentity: () => api.other,
            ),
          ),
        ),
      ),
    );
    await tap(t, find.text('个人附件'));
    await t.pumpAndSettle();
    await tap(t, key('login'));
    await t.pumpAndSettle();
    await t.enterText(key('proof'), 'b' * 32);
    await tap(t, find.text('确认附件管理配对'));
    await t.pumpAndSettle();
    expect(key('pick'), findsOneWidget);
    return api;
  }

  Future<void> done(WidgetTester t) async {
    await t.pumpWidget(const SizedBox.shrink());
    await t.pump();
  }

  testWidgets(
    'only advertised formats, preview before upload and separate delete confirmation',
    (t) async {
      final api = await start(t);
      expect(find.textContaining('WAV ·'), findsNothing);
      await tap(t, key('pick'));
      expect(find.text('attachment only'), findsOneWidget);
      expect(api.uploads, 0);
      await tap(t, find.text('放弃上传'));
      expect(api.uploads, 0);
      await tap(t, key('pick'));
      await tap(t, key('upload'));
      await t.pumpAndSettle();
      expect(api.uploads, 1);
      await tap(t, key('delete-id'));
      expect(api.deletes, 0);
      await tap(t, find.text('保留附件'));
      expect(api.deletes, 0);
      await tap(t, key('delete-id'));
      await tap(t, key('confirm-delete'));
      await t.pumpAndSettle();
      expect(api.deletes, 1);
      expect(key('view-id'), findsNothing);
      await done(t);
    },
  );
  testWidgets('lost upload reply offers lookup and never replays a write', (
    t,
  ) async {
    final api = await start(t)
      ..failUpload = true;
    await tap(t, key('pick'));
    await tap(t, key('upload'));
    await t.pumpAndSettle();
    expect(api.uploads, 1);
    await tap(t, find.text('只读核对上传 · id'));
    await t.pumpAndSettle();
    expect(api.uploads, 1);
    expect(api.lookups, 1);
    expect(find.textContaining('无需重传'), findsOneWidget);
    await done(t);
  });
  testWidgets('revocation removes previews and disables transfer controls', (
    t,
  ) async {
    final api = await start(t, existing: true);
    await tap(t, key('view-id'));
    expect(find.text('attachment only'), findsOneWidget);
    api.revoked = true;
    await t.pump(const Duration(seconds: 11));
    await t.pump();
    expect(find.text('attachment only'), findsNothing);
    expect(key('save-id'), findsNothing);
    expect(api.retired, 1);
    await done(t);
  });
  testWidgets('expired and active references restrict permitted controls', (
    t,
  ) async {
    final api = await start(t, existing: true)
      ..expired = true;
    await tap(t, key('refresh'));
    expect(t.widget<TextButton>(key('save-id')).onPressed, isNull);
    expect(t.widget<TextButton>(key('view-id')).onPressed, isNull);
    api.expired = false;
    api.protected = true;
    await tap(t, key('refresh'));
    expect(t.widget<TextButton>(key('delete-id')).onPressed, isNull);
    expect(api.deletes, 0);
    await done(t);
  });
  testWidgets(
    'cancelled destination produces no download and save requires current response',
    (t) async {
      final api = await start(t, existing: true)
        ..cancelSave = true;
      await tap(t, key('save-id'));
      await t.pumpAndSettle();
      expect(api.downloads, 0);
      api.cancelSave = false;
      await tap(t, key('save-id'));
      await t.pumpAndSettle();
      expect(api.downloads, 1);
      expect(api.saves, 1);
      await done(t);
    },
  );
  testWidgets('late content after account change never reaches disk', (
    t,
  ) async {
    final api = await start(t, existing: true)
      ..delayed = Completer();
    await tap(t, key('save-id'));
    await t.pump();
    api.other = (ownerId: 'peer', userId: 'other');
    api.delayed!.complete(
      DownloadedAttachment(preview: api.preview, content: api.bytes),
    );
    await t.pump();
    await t.pump();
    expect(api.saves, 0);
    expect(api.retired, 1);
    expect(find.text(accountConflict), findsOneWidget);
    await done(t);
  });
  testWidgets('invalid local media has no upload button', (t) async {
    final api = await start(t)
      ..reject = 'MEDIA_INVALID';
    await tap(t, key('pick'));
    await t.pumpAndSettle();
    expect(find.textContaining('与格式或摘要不符'), findsOneWidget);
    expect(key('upload'), findsNothing);
    expect(api.uploads, 0);
    await done(t);
  });
  testWidgets('backgrounding clears the local draft before any write', (
    t,
  ) async {
    final api = await start(t);
    await tap(t, key('pick'));
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await t.pump();
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await t.pump();
    expect(find.text('attachment only'), findsNothing);
    expect(api.uploads, 0);
    expect(api.retired, 1);
    await done(t);
  });
}
