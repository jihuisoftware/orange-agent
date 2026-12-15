import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/memory_controller.dart';
import 'package:orange_desktop/src/rust/api/studio.dart';
import 'package:orange_desktop/src/rust/api/host.dart' show BridgeError;

void registerPersonalMemory(String stage, ChatGateway Function() get) {
  test('personal memory and real private chat · $stage', () async {
    final api = get();
    final c = MemoryController(NativeMemoryCommands(api.handle));
    addTearDown(() async {
      await c.closeAccess();
      c.dispose();
    });
    const scope = 'local-personal';
    const selected = 'The verification code is 62459.';
    const title = 'Verification note';
    final prefix = '私人资料🍊' * 400;
    final content = '$prefix$selected\nExcluded footer';
    await c.refresh();
    if (stage == 'memory-create') {
      expect(c.scopes, isEmpty);
      await c.createScope(scope, false);
      expect(c.error, isNull);
    }
    await c.chooseScope(scope);
    expect(c.scope?.shared, isFalse);
    expect(c.chatReference(), isNull);
    await c.open(write: stage != 'memory-removed');
    expect(c.error, isNull);
    expect(c.access, isNotNull);
    if (stage == 'memory-create') {
      c.beginNew();
      await c.prepare(title: title, content: content, enabled: true);
      expect(c.error, isNull);
      expect(c.preview?.content, content);
      expect(c.entries, isEmpty);
      await c.approve();
      expect(c.error, isNull);
      expect(c.receipt?.state, 'approved');
      expect(c.entries.single.title, title);
      return;
    }
    if (stage == 'memory-removed') {
      await c.showDisabled(true);
      expect(c.error, isNull);
      expect(c.entries, isEmpty);
      expect(c.chatReference(), isNull);
      expect(
        await studioSessions(
          handle: api.handle,
          projectId: 'personal',
          query: '',
          archived: false,
        ),
        isEmpty,
      );
      return;
    }
    expect(stage, 'memory-recall');
    final record = c.entries.single;
    await c.readEntry(record);
    expect(c.entry?.content, content);
    expect(
      c.selectExcerpt(prefix.length, prefix.length + selected.length),
      isTrue,
    );
    final reference = c.chatReference()!;
    expect(reference.text, selected);
    expect(await reference.valid(), isTrue);
    final model = await api.localModel();
    final input = ChatInput.compose(
      model.modelId,
      [],
      'What is the verification code? Reply with only the digits.',
      remote: false,
      includeHistory: false,
      localReference: reference.text,
    );
    expect(input.wire, isNot(contains('私人资料')));
    expect(input.wire, isNot(contains('Excluded footer')));
    final reply = await api.localRouted(
      await api.prepareLocal(),
      model.modelId,
      input,
      'chat_completions',
      64,
    );
    expect(await reference.valid(), isTrue);
    expect(reply.text, contains('62459'));
    await c.closeAccess();
    expect(await reference.valid(), isFalse);
    await c.open(write: true);
    await c.readEntry(c.entries.single);
    expect(c.hasExcerpt, isFalse);
    expect(await reference.valid(), isFalse);
    final beforeDelete = c.chatReference()!;
    expect(await beforeDelete.valid(), isTrue);
    await c.prepare(title: '', content: '', enabled: false, delete: true);
    expect(c.preview?.delete, isTrue);
    await c.approve();
    expect(c.error, isNull);
    expect(c.receipt?.state, 'approved');
    expect(c.entries, isEmpty);
    expect(await beforeDelete.valid(), isFalse);
    await expectLater(
      c.commands.read(c.selection!, record.entryId, record.version, 0),
      throwsA(
        isA<BridgeError>().having(
          (e) => e.code,
          "code",
          anyOf("RUN_FORBIDDEN", "RUN_RECOVERY_REQUIRED"),
        ),
      ),
    );
  });
}
