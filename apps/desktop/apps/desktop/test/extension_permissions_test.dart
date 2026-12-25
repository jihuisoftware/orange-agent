import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/agent_controller.dart';
import 'package:orange_desktop/extension_permissions.dart';
import 'package:orange_desktop/local_package_dialog.dart';
import 'package:orange_desktop/src/rust/api/extensions.dart';
import 'package:orange_desktop/src/rust/api/host.dart';

class Packages implements LocalPackageCommands {
  int writes = 0;
  @override
  Future<LocalPackageReview> reviewPackage(String manifest) async =>
      const LocalPackageReview(
        skillId: 'local.demo',
        displayName: 'Demo',
        scenario: 'AU-02',
        version: '1.0.0',
        digest: 'reviewed',
        instruction: 'read',
        tools: ['read_file'],
        installed: false,
        installationRevision: '0',
        activationRevision: '0',
      );
  @override
  Future<void> installPackage(
    String manifest,
    LocalPackageReview review,
  ) async {
    expect(review.digest, 'reviewed');
    writes++;
  }

  @override
  Future<void> uninstallPackage(LocalPackageReview review) =>
      throw StateError('unexpected');
}

void main() {
  test('tool permission drift and numeric version changes', () {
    ExtensionTool tool(
      String pin,
      String version, {
      bool read = true,
      int port = 12345,
    }) => ExtensionTool(
      pin: pin,
      server: 'local',
      port: port,
      name: 'demo',
      version: version,
      protocol: '1',
      description: 'desc',
      inputSchema: '{}',
      readOnlyHint: read,
    );
    final original = tool('a', '1.10.0');
    expect(extensionWarnings(original, original), isEmpty);
    expect(
      extensionWarnings(original, tool('b', '1.10.0', read: false)),
      hasLength(2),
    );
    expect(
      extensionWarnings(original, tool('b', '1.9.9')).single,
      contains('较旧'),
    );
    expect(
      () => extensionWarnings(original, tool('c', '2.0.0', port: 5555)),
      throwsFormatException,
    );
  });
  testWidgets('skill installation never carries acknowledgment through edits', (
    t,
  ) async {
    final api = Packages();
    await t.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (ctx) => TextButton(
            onPressed: () => manageLocalPackage(ctx, api),
            child: const Text('test'),
          ),
        ),
      ),
    );
    Future<void> tap(String name) async {
      final f = find.text(name);
      await t.ensureVisible(f);
      await t.pumpAndSettle();
      await t.tap(f);
      await t.pumpAndSettle();
    }

    await tap('test');
    await tap('审核模板');
    await tap('确认安装');
    expect(api.writes, 0);
    await tap('已核对变更，安装后保持停用');
    await tap('返回编辑');
    await tap('审核模板');
    await tap('确认安装');
    expect(api.writes, 0);
    await tap('已核对变更，安装后保持停用');
    await tap('确认安装');
    expect(api.writes, 1);
  });
}
