// One disposable private peer and two desktop processes. No remote shell.
import 'dart:io';

import 'package:orange_desktop/src/rust/frb_generated.dart';

import 'package:flutter/material.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/owned_node_panel.dart';
import 'package:orange_desktop/src/rust/api/host.dart' as host;
import 'package:orange_desktop/src/rust/api/owned_node.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final env = Platform.environment;
  final root = env['ORANGE_RUN_ROOT']!;
  final create = env['ORANGE_RUN_STAGE'] == 'create';
  late String handle;
  late OwnedDevice device;
  late host.WorkspaceView folder;
  final project = Directory('$root/docs');
  final file = File('${project.path}/first.txt');
  final record = File('$root/selected-id');
  host.HostWorkspaceRef scope() => host.HostWorkspaceRef(
    workspaceId: folder.workspaceId,
    permissionVersion: folder.permissionVersion,
    sessionToken: folder.sessionToken!,
  );
  Future<List<VirtualProject>> list() =>
      listVirtualProjects(handle: handle, peer: device.peer);
  setUpAll(() async {
    expect(root, matches(RegExp(r'^/private/tmp/oa-run-ui-[a-zA-Z0-9_-]+$')));
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(env['ORANGE_RUN_BRIDGE']!),
    );
    handle = (await host.initializeHost(
      applicationDataDirectory: '$root/client',
    )).handle;
    if (create) {
      final offer = File('$root/pair.json').readAsStringSync();
      final r = await reviewOwnedModelPair(handle: handle, offerJson: offer);
      expect(r.device, env['ORANGE_RUN_DEVICE']);
      expect(r.endpoint, env['ORANGE_RUN_ENDPOINT']);
      expect(r.backend, env['ORANGE_RUN_BACKEND']);
      await confirmOwnedAction(
        handle: handle,
        reviewId: r.reviewId,
        digest: r.digest,
      );
      project.createSync();
      file.writeAsStringSync('first line\nTODO check\n');
      File('${project.path}/second.md')
          .writeAsStringSync('TODO plan\nTODO verify');
      File('${project.path}/private.txt').writeAsStringSync('unselected');
      File('${project.path}/.env').writeAsStringSync('never show');
    }
    device = (await listOwnedDevices(handle: handle)).single;
    expect(device.device, env['ORANGE_RUN_DEVICE']);
    folder = await host.authorizeWorkspace(
      handle: handle,
      requestId: create ? 'workspace-initial' : 'workspace-reopen',
      selectedDirectory: project.path,
    );
  });
  tearDownAll(() async {
    await host.closeHost(handle: handle);
    RustLib.dispose();
  });
  if (create) {
    test('wrong proof, hidden file and changed input never transfer', () async {
      Future<VirtualProject> review(String name) => reviewVirtualProject(
        handle: handle,
        peer: device.peer,
        scope: scope(),
        paths: [name],
      );
      await expectLater(review('.env'), throwsA(isA<host.BridgeError>()));
      final bad = await review('first.txt');
      await expectLater(
        transferVirtualProject(handle: handle, id: bad.id, approval: '0' * 64),
        throwsA(isA<host.BridgeError>()),
      );
      final changed = await review('first.txt');
      final original = file.readAsStringSync();
      file.writeAsStringSync('new version');
      await expectLater(
        transferVirtualProject(
          handle: handle,
          id: changed.id,
          approval: changed.approval!,
        ),
        throwsA(isA<host.BridgeError>()),
      );
      file.writeAsStringSync(original);
      if (env['ORANGE_CHECK_WASM_ONLY'] == '1') {
        final src = Directory('${project.path}/src')..createSync();
        File('${src.path}/lib.rs').writeAsStringSync('mod range;');
        File('${src.path}/range.rs').writeAsStringSync('pub fn add()->u8{3}');
        final rust = await reviewRustProject(
          handle: handle,
          peer: device.peer,
          scope: scope(),
          paths: ['src/lib.rs', 'src/range.rs'],
          delaySeconds: 0,
        );
        await expectLater(
          transferVirtualProject(
            handle: handle,
            id: rust.id,
            approval: rust.approval!,
          ),
          throwsA(
            isA<host.BridgeError>().having(
              (e) => e.code,
              'unsupported profile',
              'OWNED_DENIED',
            ),
          ),
        );
        debugPrint('WASM_ONLY rustRefused=true');
      }
      expect(await list(), isEmpty);
    });
  }
  testWidgets(
    create
        ? 'select, approve upload only, close desktop'
        : 'reopen, approve independent execution, invalidate and delete',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(900, 806);
      addTearDown(t.view.resetDevicePixelRatio);
      addTearDown(t.view.resetPhysicalSize);
      Future<void> wait(bool Function() f) async {
        final limit = DateTime.now().add(const Duration(seconds: 20));
        while (!f()) {
          if (DateTime.now().isAfter(limit)) {
            fail('Expected workspace control or response missing');
          }
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 60)),
          );
          await t.pump(const Duration(milliseconds: 70));
        }
      }

      Future<void> tap(String name) async {
        final f = find.text(name);
        await wait(() => f.evaluate().isNotEmpty);
        await t.ensureVisible(f);
        await t.pumpAndSettle();
        await t.tap(f);
        await t.pump();
        await wait(
          () => find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );
        await t.pumpAndSettle();
      }

      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: OwnedNodePanel(handle: handle, workspaces: [folder]),
            ),
          ),
        ),
      );
      await tap('自有设备推理');
      await tap(device.endpoint);
      await tap('隔离工作区');
      if (create) {
        await tap('选择文件副本');
        await tap('列出本机文件');
        expect(find.text('.env'), findsNothing);
        await tap('first.txt');
        await tap('second.md');
        await tap('预览 2 个文件');
        expect(await t.runAsync(list), isEmpty);
        await tap('仅批准上传副本');
        final view = (await t.runAsync(list))!.single;
        expect(view.state, 'ready');
        expect(view.received, 3);
        expect(view.result, isNull);
        expect(view.files, isEmpty);
        expect(find.text('批准运行统计程序'), findsOneWidget);
        record.writeAsStringSync(view.id);
        debugPrint(
          'WORKSPACE_TRANSFER reviewed=true selected=2 executed=false',
        );
      } else {
        final id = record.readAsStringSync();
        expect((await t.runAsync(list))!.single.id, id);
        await tap('核对远端状态');
        expect(find.text('批准运行统计程序'), findsOneWidget);
        await tap('批准运行统计程序');
        final key = find.byKey(const ValueKey('workspace-output'));
        for (int i = 0; i < 12 && key.evaluate().isEmpty; i++) {
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 250)),
          );
          await tap('同步统计结果');
        }
        final answer = t.widget<SelectableText>(key).data!;
        expect(answer, contains('total files=2  lines=4  TODO=3'));
        expect(answer, isNot(contains('private.txt')));
        expect((await t.runAsync(list))!.single.result, isNull);
        file.writeAsStringSync('changed');
        await t.pump(const Duration(seconds: 6));
        await wait(() => key.evaluate().isEmpty);
        await wait(() => find.text('删除远程副本').evaluate().isNotEmpty);
        await tap('删除远程副本');
        await tap('确认停止并删除');
        expect(await t.runAsync(list), isEmpty);
        await t.runAsync(() async {
          final r = await reviewVirtualProject(
            handle: handle,
            peer: device.peer,
            scope: scope(),
            paths: ['first.txt'],
          );
          final staged = await transferVirtualProject(
            handle: handle,
            id: r.id,
            approval: r.approval!,
          );
          expect(staged.state, 'ready');
          await host.revokeWorkspace(
            handle: handle,
            workspaceId: folder.workspaceId,
            expectedVersion: folder.permissionVersion,
          );
          await expectLater(
            executeVirtualProject(
              handle: handle,
              id: r.id,
              scope: scope(),
              approval: staged.approval!,
            ),
            throwsA(isA<host.BridgeError>()),
          );
          expect(
            (await deleteVirtualProject(
              handle: handle,
              id: r.id,
              peer: device.peer,
            )).state,
            'deleted',
          );
          await revokeOwnedDevice(handle: handle, peer: device.peer);
          expect(await listOwnedDevices(handle: handle), isEmpty);
        });
        debugPrint('WORKSPACE_RESULT verified=true hidden=true revoked=true');
      }
      await t.pumpWidget(const SizedBox());
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
