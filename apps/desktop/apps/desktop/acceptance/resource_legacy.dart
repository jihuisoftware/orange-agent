import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/studio.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final env = Platform.environment;
  final root = env['ORANGE_CHAT_FIXTURE']!;
  final phase = env['ORANGE_UPGRADE_PHASE']!;
  test('build 18 personal data $phase', () async {
    expect(
      root,
      matches(RegExp(r'^/private/tmp/oa-chat-test-[a-zA-Z0-9_-]+$')),
    );
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(env['ORANGE_BUILD18']!),
    );
    final h = (await initializeHost(applicationDataDirectory: '$root/client'))
        .handle;
    try {
      if (phase == 'seed') {
        final project = await createStudioProject(
          handle: h,
          title: 'Legacy test',
        );
        final s = await createStudioSession(handle: h, projectId: project);
        await changeStudioSession(
          handle: h,
          id: s.head.id,
          revision: s.head.revision,
          action: 'draft',
          value: 'Saved by build 18',
        );
        File('$root/legacy-id').writeAsStringSync(s.head.id);
        debugPrint('RESOURCE_LEGACY build=18 seed=true');
      } else {
        expect(phase, 'rollback');
        final s = (await studioSessions(
          handle: h,
          projectId: 'personal',
          query: '',
          archived: false,
        )).single;
        final room = await openStudioSession(handle: h, id: s.id);
        expect(room.head.title, startsWith('恢复 · '));
        expect(room.turns.single.answer, isNotEmpty);
        expect(room.draft, isEmpty);
        await changeStudioSession(
          handle: h,
          id: s.id,
          revision: s.revision,
          action: 'delete',
          value: '',
        );
        final first = await openStudioSession(
          handle: h,
          id: File('$root/legacy-id').readAsStringSync(),
        );
        expect(first.draft, 'Saved by build 18');
        await changeStudioSession(
          handle: h,
          id: first.head.id,
          revision: first.head.revision,
          action: 'draft',
          value: 'Updated after rollback',
        );
        debugPrint(
          'RESOURCE_ROLLBACK build=18 readNew=true removedBackedSession=true',
        );
      }
    } finally {
      await closeHost(handle: h);
      RustLib.dispose();
    }
  });
}
