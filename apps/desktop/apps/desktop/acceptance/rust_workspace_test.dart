// One disposable private peer and three desktop processes. No remote shell.
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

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
  final stage = env['ORANGE_RUN_STAGE']!;
  final create = stage == 'create';
  final pin = env['ORANGE_RUST_PIN']!;
  final cargo = env['ORANGE_MULTI'] == '1';
  final kind = cargo ? 'cargo' : 'rust';
  final approve = cargo ? '批准运行 Cargo 测试' : '批准编译并运行测试';
  final verdict = env['ORANGE_TEST_VERDICT']!;
  late String handle;
  late OwnedDevice device;
  late host.WorkspaceView folder;
  final project = Directory('$root/domain');
  final file = File(
    cargo ? '${project.path}/Cargo.lock' : '${project.path}/src/lib.rs',
  );
  final record = File('$root/selected-id');
  host.HostWorkspaceRef scope() => host.HostWorkspaceRef(
    workspaceId: folder.workspaceId,
    permissionVersion: folder.permissionVersion,
    sessionToken: folder.sessionToken!,
  );
  Future<List<VirtualProject>> list() =>
      listVirtualProjects(handle: handle, peer: device.peer);
  setUpAll(() async {
    expect(root, matches(RegExp(r'^/private/tmp/oa-vm-ui-[a-zA-Z0-9_-]+$')));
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

      await confirmOwnedAction(
        handle: handle,
        reviewId: r.reviewId,
        digest: r.digest,
      );
    }
    device = (await listOwnedDevices(handle: handle)).single;
    expect(device.device, env['ORANGE_RUN_DEVICE']);
    folder = await host.authorizeWorkspace(
      handle: handle,
      requestId: 'workspace-$stage',
      selectedDirectory: project.path,
    );
  });
  tearDownAll(() async {
    await host.closeHost(handle: handle);
    RustLib.dispose();
  });
  Future<VirtualProject> review(List<String> names) => reviewRustProject(
    handle: handle,
    peer: device.peer,
    scope: scope(),
    paths: names,
    delaySeconds: 30,
  );
  const selection = ['src/lib.rs', 'src/identity.rs', 'src/price_units.rs'];
  if (create && cargo) {
    test('Cargo preview rejects wrong archives, changed membership and stale approval', () async {
      Future<VirtualProject> reviewWorkspace() => reviewCargoProject(
        handle: handle,
        peer: device.peer,
        scope: scope(),
        delaySeconds: 30,
      );
      final original = file.readAsStringSync();
      file.writeAsStringSync(original.replaceAll('1.0.18', '1.0.19'));
      await expectLater(reviewWorkspace(), throwsA(isA<host.BridgeError>()));
      file.writeAsStringSync(original);
      final plan = await reviewWorkspace();
      expect(plan.cargo, isTrue);
      expect(plan.vmSha256, pin);
      expect(plan.files.length, 8);
      expect(plan.files.first.path, 'Cargo.toml');
      expect(plan.files[1].path, 'Cargo.lock');
      expect(
        plan.files.any(
          (f) =>
              f.path.endsWith('.json') ||
              f.path == 'local.rs' ||
              f.path == '.env',
        ),
        isFalse,
      );
      final extra = File('${project.path}/crates/review/tests/extra.rs')
        ..writeAsStringSync('#[test] fn added(){}');
      await expectLater(
        transferVirtualProject(
          handle: handle,
          id: plan.id,
          approval: plan.approval!,
        ),
        throwsA(isA<host.BridgeError>()),
      );
      extra.deleteSync();
      final stale = await reviewWorkspace();
      await expectLater(
        transferVirtualProject(
          handle: handle,
          id: stale.id,
          approval: plan.approval!,
        ),
        throwsA(isA<host.BridgeError>()),
      );
      expect(await list(), isEmpty);
    });
  }
  if (create && !cargo) {
    test('reject invalid targets, stale approval and changed crate root before transfer', () async {
      for (final names in [
        ['src/lib.rs'],
        ['src/lib.rs', 'Cargo.toml'],
        ['src/lib.rs', 'src/lib.rs'],
        ['src/lib.rs', 'src/.env'],
      ]) {
        await expectLater(review(names), throwsA(isA<host.BridgeError>()));
      }
      final pending = await review(selection);
      expect(pending.vmSha256, pin);
      expect(pending.files.map((e) => e.path), selection);
      await expectLater(
        transferVirtualProject(
          handle: handle,
          id: pending.id,
          approval: '0' * 64,
        ),
        throwsA(isA<host.BridgeError>()),
      );
      final other = await review(selection);
      final before = file.readAsBytesSync();
      file.writeAsStringSync('changed');
      await expectLater(
        transferVirtualProject(
          handle: handle,
          id: other.id,
          approval: other.approval!,
        ),
        throwsA(isA<host.BridgeError>()),
      );
      file.writeAsBytesSync(before);
      expect(await list(), isEmpty);
    });
  }
  testWidgets('KVM $stage $verdict', (t) async {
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
      await wait(() => find.byType(LinearProgressIndicator).evaluate().isEmpty);
      await t.pumpAndSettle();
    }

    final preview = Platform.environment['ORANGE_STUDIO_PREVIEW'];
    final shot = GlobalKey();
    if (preview != null) {
      await t.runAsync(() async {
        final font = FontLoader('Roboto')
          ..addFont(
            File('/System/Library/Fonts/STHeiti Light.ttc')
                .readAsBytes()
                .then((b) => ByteData.view(b.buffer)),
          );
        await font.load();
        final mono = FontLoader('Menlo')
          ..addFont(
            File('/System/Library/Fonts/Menlo.ttc')
                .readAsBytes()
                .then((data) => ByteData.view(data.buffer)),
          );
        await mono.load();
        final icons = FontLoader('MaterialIcons')
          ..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'));
        await icons.load();
      });
    }
    Future<void> capture(String label) async {
      if (preview == null) return;
      await t.pumpAndSettle();
      final surface =
          shot.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      await t.runAsync(() async {
        final image = await surface.toImage(pixelRatio: 1);
        try {
          final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
          await File('$preview/$label.png')
              .writeAsBytes(bytes!.buffer.asUint8List());
        } finally {
          image.dispose();
        }
      });
    }

    await t.pumpWidget(
      MaterialApp(
        builder: (ctx, child) => RepaintBoundary(key: shot, child: child!),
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
      await wait(() => find.text('选择 Rust 项目').evaluate().isNotEmpty);
      await capture('$kind-workspace');
      await tap(cargo ? 'Cargo 多包测试' : '选择 Rust 项目');
      await tap('批准后立即排队');
      await tap('预览生成 30 秒后');
      if (cargo) {
        await tap('核对清单并预览');
        expect(find.textContaining('Cargo.lock ·'), findsOneWidget);
        expect(
          find.textContaining('crates/review/tests/rules.rs ·'),
          findsOneWidget,
        );
        expect(find.textContaining('orange-project.json'), findsNothing);
      } else {
        await tap('列出本机文件');
        expect(find.text('src/.env'), findsNothing);
        await tap('src/identity.rs');
        await tap('src/price_units.rs');
        await tap('预览入口和 2 个模块');
        expect(find.textContaining('src/lib.rs ·'), findsOneWidget);
      }
      expect(find.textContaining('local.rs'), findsNothing);
      expect(find.textContaining(pin), findsOneWidget);
      await capture('$kind-review');
      expect(find.text(approve), findsNothing);
      expect(await t.runAsync(list), isEmpty);
      await tap('仅批准上传副本');
      final staged = (await t.runAsync(list))!.single;
      expect(staged.state, 'ready');
      expect(staged.vmSha256, pin);
      expect(staged.received, cargo ? 8 : 3);
      expect(staged.cargo, cargo);
      expect(staged.files, isEmpty);
      expect(staged.moduleSha256, isEmpty);
      expect(staged.result, isNull);
      expect(find.text(approve), findsOneWidget);
      record.writeAsStringSync(staged.id);
      debugPrint(
        'RUST_UI upload=${cargo ? 8 : 3} approvalSeparate=true historyHidden=true',
      );
    } else {
      final id = record.readAsStringSync();
      final history = (await t.runAsync(list))!.single;
      expect(history.id, id);
      expect(history.vmSha256, pin);
      expect(history.files, isEmpty);
      await tap('核对远端状态');
      if (stage == 'execute') {
        expect(find.text('批准运行统计程序'), findsNothing);
        final ready = await t.runAsync(
          () => readVirtualProject(handle: handle, id: id, scope: scope()),
        );
        expect(ready!.state, 'ready');
        final before = file.readAsBytesSync();
        file.writeAsStringSync('changed');
        await t.runAsync(() async {
          await expectLater(
            executeVirtualProject(
              handle: handle,
              id: id,
              scope: scope(),
              approval: ready.approval!,
            ),
            throwsA(isA<host.BridgeError>()),
          );
        });
        file.writeAsBytesSync(before);
        await tap(approve);
        expect((await t.runAsync(list))!.single.state, 'queued');
        expect(find.textContaining('仍需批准'), findsNothing);
        expect(find.textContaining('计划开始时间'), findsOneWidget);
        await t.runAsync(() async {
          await expectLater(
            executeVirtualProject(
              handle: handle,
              id: id,
              scope: scope(),
              approval: ready.approval!,
            ),
            throwsA(isA<host.BridgeError>()),
          );
        });
        debugPrint(
          'RUST_UI approvedOnce=true staleDenied=true replayDenied=true',
        );
      } else {
        expect(stage, 'collect');
        final key = find.byKey(const ValueKey('workspace-output'));
        final output = t.widget<SelectableText>(key).data!;
        expect(
          find.textContaining(env['ORANGE_EXPECTED_REPORT']!),
          findsOneWidget,
        );
        final expected = switch (verdict) {
          'passed' => ('单元测试通过', '7 passed; 0 failed'),
          'compile_error' => ('编译失败，未运行测试', 'E0308'),
          'test_failed' => ('存在失败的测试', 'expected_failure'),
          'incomplete' => ('未执行全部测试', '0 passed;'),
          _ => throw StateError('verdict'),
        };
        expect(find.text(expected.$1), findsOneWidget);
        if (cargo && verdict != 'compile_error') {
          final summary = switch (verdict) {
            'passed' => '通过 4 · 失败 0 · 跳过 0',
            'test_failed' => '通过 2 · 失败 2 · 跳过 0',
            _ => '通过 2 · 失败 0 · 跳过 2',
          };
          expect(find.text(summary), findsOneWidget);
        }
        if (!cargo || verdict == 'compile_error') {
          expect(output, contains(expected.$2));
        } else {
          expect(output, contains('test result:'));
        }
        expect(find.textContaining('仍需批准'), findsNothing);
        await capture('$kind-$verdict');
        await tap('运行环境与源码清单');
        expect(find.textContaining('仍需批准'), findsNothing);
        expect(find.textContaining('计划开始时间'), findsOneWidget);
        expect(find.textContaining(pin), findsOneWidget);
        await tap('运行环境与源码清单');
        if (verdict != 'passed') expect(find.text('单元测试通过'), findsNothing);
        expect((await t.runAsync(list))!.single.testLog, isNull);
        if (verdict == 'passed') {
          await t.runAsync(() async {
            await host.revokeWorkspace(
              handle: handle,
              workspaceId: folder.workspaceId,
              expectedVersion: folder.permissionVersion,
            );
          });
        } else {
          file.writeAsStringSync('stale');
        }
        await t.pump(const Duration(seconds: 6));
        await wait(() => key.evaluate().isEmpty);
        await wait(() => find.text('删除远程副本').evaluate().isNotEmpty);
        await tap('删除远程副本');
        await tap('确认停止并删除');
        expect(await t.runAsync(list), isEmpty);
        await t.runAsync(() async {
          await revokeOwnedDevice(handle: handle, peer: device.peer);
          expect(await listOwnedDevices(handle: handle), isEmpty);
        });
        debugPrint(
          'RUST_UI report=$verdict retracted=true deleted=true revoked=true',
        );
      }
    }
    await t.pumpWidget(const SizedBox());
  }, timeout: const Timeout(Duration(minutes: 2)));
}
