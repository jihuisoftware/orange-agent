import 'dart:convert';
import 'dart:io';

import 'package:flutter_rust_bridge_hooks/flutter_rust_bridge_hooks.dart';

void main(List<String> args) async {
  await build(args, (input, output) async {
    final verifier = input.packageRoot.resolve(
      '../../scripts/import-runtime.py',
    );
    final lock = input.packageRoot.resolve('../../config/runtime.lock.json');
    final linkerConfig = input.packageRoot.resolve(
      '../../crates/desktop-bridge/build.rs',
    );
    // The paired manifest tracks the complete host source, including changes
    // that leave the generated Dart API and ABI hash unchanged.
    final bridgeLock = input.packageRoot.resolve(
      '../../config/generated-bridge.lock.json',
    );
    output.dependencies.addAll([
      verifier,
      lock,
      linkerConfig,
      bridgeLock,
      input.packageRoot.resolve('../../scripts/shared_inputs.py'),
      input.packageRoot.resolve('../../config/orange-network.lock.json'),
      input.packageRoot.resolve('../../../../Cargo.toml'),
      input.packageRoot.resolve('../../../../Cargo.lock'),
    ]);
    final result = await Process.run('python3', [
      File.fromUri(verifier).path,
      '--verify',
    ]);
    if (result.exitCode != 0) {
      throw StateError(
        'Shared Runtime source verification failed: ${result.stderr}${result.stdout}',
      );
    }
    final fingerprintTool = input.packageRoot.resolve(
      '../../scripts/model-bundle-fingerprint.py',
    );
    final bundleManifest = input.packageRoot.resolve(
      '../../.local/model-bundle/manifest.json',
    );
    output.dependencies.addAll([
      fingerprintTool,
      input.packageRoot.resolve('../../scripts/model_bundle.py'),
    ]);
    if (await File.fromUri(bundleManifest).exists()) {
      output.dependencies.add(bundleManifest);
    }
    final fingerprint = await Process.run('python3', [
      File.fromUri(fingerprintTool).path,
      '--hook-input',
    ]);
    output.dependencies.add(
      input.packageRoot.resolve('../../.local/model-hook-input'),
    );
    final digest = (fingerprint.stdout as String).trim();
    if (fingerprint.exitCode != 0 ||
        !(digest == 'not-packaged' ||
            RegExp(r'^[0-9a-f]{64}$').hasMatch(digest))) {
      throw StateError('Model bundle fingerprint verification failed');
    }
    final signedPin = File.fromUri(
      input.packageRoot.resolve('../../.local/embedded-codex.sha256'),
    );
    String? enginePin = Platform.environment['ORANGE_CODEX_BUILD_SHA256'];
    if (await signedPin.exists()) {
      if (await FileSystemEntity.isLink(signedPin.path)) {
        throw StateError('Linked engine pin');
      }
      output.dependencies.add(signedPin.uri);
      final pinned = (await signedPin.readAsString()).trim();
      if (enginePin != null && enginePin != pinned) {
        throw StateError('Conflicting engine pins');
      }
      enginePin = pinned;
    }
    if (enginePin != null && !RegExp(r'^[a-f0-9]{64}$').hasMatch(enginePin)) {
      throw StateError('Invalid Codex build digest');
    }
    final nativeFlags = <String, String>{};
    if (Platform.isMacOS) {
      final script = input.packageRoot.resolve(
        '../../scripts/rust_release_paths.py',
      );
      output.dependencies.addAll([
        script,
        input.packageRoot.resolve('../../config/bridge-tools.lock.json'),
      ]);
      final mapping = await Process.run('python3', [
        '-B',
        File.fromUri(script).path,
        '--native-environment',
      ]);
      if (mapping.exitCode != 0) {
        throw StateError('Unable to map private compiler paths');
      }
      final flags =
          jsonDecode(mapping.stdout as String) as Map<String, dynamic>;
      for (final key in ['CARGO_ENCODED_RUSTFLAGS', 'CFLAGS', 'CXXFLAGS']) {
        nativeFlags[key] = flags[key] as String;
      }
    }
    await FlutterRustBridgeNativeAssetsBuilder(
      cratePath: '../../crates/desktop-bridge',
      extraCargoBuildArgs: ['--locked'],
      extraCargoEnvironmentVariables: {
        ...nativeFlags,
        'ORANGE_MODEL_BUNDLE_SHA256': digest,
        'ORANGE_CODEX_BUILD_SHA256': ?enginePin,
      },
    ).run(input: input, output: output);
  });
}
