// Test-only driver. Each invocation loads the actual framework from one
// verified release slot. Only a harness-owned temporary root is accepted.
import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/memory.dart' as memory;
import 'package:orange_desktop/src/rust/frb_generated.dart';

import '../integration_test/reopen_host.dart';

void main() {
  test(
    'release preserves data without restoring a previous session grant',
    () async {
      final env = Platform.environment;
      final root = Directory(env['ORANGE_REHEARSAL_ROOT']!);
      final path = root.resolveSymbolicLinksSync();
      expect(path, matches(RegExp(r'^/private/tmp/oa-v01-[a-zA-Z0-9_-]+$')));
      final nonce = env['ORANGE_REHEARSAL_NONCE']!;
      expect(nonce, matches(RegExp(r'^[0-9a-f]{32}$')));
      expect(File('$path/nonce').readAsStringSync(), nonce);
      final phase = env['ORANGE_REHEARSAL_PHASE']!;
      expect(['seed', 'upgrade', 'rollback', 'return'], contains(phase));
      final binary = File(env['ORANGE_REHEARSAL_BRIDGE']!);
      expect(binary.resolveSymbolicLinksSync(), startsWith('$path/'));
      final workspace = Directory('$path/work');
      expect(workspace.resolveSymbolicLinksSync(), workspace.path);
      final data = Directory('$path/data');
      expect(data.resolveSymbolicLinksSync(), data.path);
      await RustLib.init(externalLibrary: ExternalLibrary.open(binary.path));
      final host = await reopenHost(data.path);
      final handle = host.handle;
      try {
        final current = await listWorkspaces(
          handle: handle,
          includeRevoked: true,
        );
        final scopes = (await memory.listScopes(
          handle: handle,
          limit: 10,
        )).scopes;
        const scopeId = 'offline-private';
        const entryId = 'personal-note';
        final seed = phase == 'seed';
        if (seed) {
          expect(current, isEmpty);
          expect(scopes, isEmpty);
          final grant = await authorizeWorkspace(
            handle: handle,
            requestId: 'initial-read',
            selectedDirectory: workspace.path,
          );
          expect(grant.sessionAccess, isTrue);
          await memory.createScope(
            handle: handle,
            scopeId: scopeId,
            shared: false,
          );
        } else {
          expect(current.single.sessionAccess, isFalse);
          expect(current.single.sessionToken, isNull);
          expect(current.single.displayPath, workspace.path);
          expect(scopes.single.scopeId, scopeId);
          expect(scopes.single.shared, isFalse);
          expect(scopes.single.sessionToken, isNull);
          expect(scopes.single.sessionWrite, isFalse);
          if (phase == 'return') {
            expect(current.single.permissionActive, isFalse);
            expect(scopes.single.enabled, isFalse);
            await expectLater(
              restoreWorkspaceAccess(
                handle: handle,
                workspaceId: current.single.workspaceId,
              ),
              throwsA(isA<BridgeError>()),
            );
            await expectLater(
              memory.authorizeScope(
                handle: handle,
                scopeId: scopeId,
                revision: scopes.single.revision,
                requestId: 'no-revive',
                write: false,
              ),
              throwsA(isA<BridgeError>()),
            );
            stdout.writeln('OFFLINE_SLOT return revocation=preserved');
            return;
          }
          expect(current.single.permissionActive, isTrue);
        }
        final scope = (await memory.listScopes(
          handle: handle,
          limit: 10,
        )).scopes.single;
        const sources = memory.MemorySources(
          workspaceIds: [],
          memoryTokens: [],
        );
        final access = await memory.authorizeScope(
          handle: handle,
          scopeId: scopeId,
          revision: scope.revision,
          requestId: 'scope-$phase',
          write: phase != 'rollback',
        );
        final selection = memory.MemorySelection(
          scopeId: scopeId,
          sessionToken: access.sessionToken,
          sources: sources,
        );
        Future<memory.MemoryEntry> read() => memory.readEntry(
          handle: handle,
          selection: selection,
          entryId: entryId,
          startByte: 0,
          maxBytes: 1024,
          includeDisabled: false,
        );
        String? previous;
        if (!seed) {
          final existing = await read();
          expect(
            existing.content,
            '个人资料 · $nonce · ${phase == 'upgrade' ? 'seed' : 'upgrade'}',
          );
          previous = existing.version;
        }
        if (phase == 'rollback') {
          final closed = await revokeWorkspace(
            handle: handle,
            workspaceId: current.single.workspaceId,
            expectedVersion: current.single.permissionVersion,
          );
          expect(closed.permissionActive, isFalse);
          final disabled = await memory.setScopeEnabled(
            handle: handle,
            scopeId: scopeId,
            revision: scope.revision,
            enabled: false,
          );
          expect(disabled.enabled, isFalse);
          await expectLater(read(), throwsA(isA<BridgeError>()));
        } else {
          final content = '个人资料 · $nonce · $phase';
          final preview = await memory.prepareEdit(
            handle: handle,
            selection: selection,
            edit: memory.MemoryEdit(
              requestId: 'edit-$phase',
              entryId: entryId,
              title: '本地记忆',
              content: content,
              enabled: true,
              expectedVersion: previous,
              delete: false,
            ),
          );
          expect(preview.content, content);
          final receipt = await memory.approveEdit(
            handle: handle,
            selection: selection,
            draftId: preview.draftId,
            approvalDigest: preview.approvalDigest,
          );
          expect(receipt.state, 'approved');
          final saved = await read();
          expect(saved.content, content);
          expect(saved.version, receipt.resultVersion);
        }
        stdout.writeln('OFFLINE_SLOT $phase memory=verified');
      } finally {
        await closeHost(handle: handle);
        RustLib.dispose();
      }
    },
  );
}
