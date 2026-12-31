import 'src/rust/api/owned_node.dart' show OwnedDevice;

/// Presentation and local recommendations only. The host verifies model identity.
abstract final class LocalWeights {
  static int chatLimit(String? digest) => switch (digest) {
    nine => 8192,
    large => 4096,
    small => 2048,
    _ => 512,
  };

  static const small =
      '74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db';
  static const coder =
      '1d9614638d18024d0fbb36575a15f1302a3adf044df10345688ec4f6e1c4ff32';
  static const nine =
      '02d45dc1cf451ba2475ac33b301c2dd8f985abe4c182ce04a1f2f5bf0260278d';
  static const large =
      'a8cc1361f3145dc01f6d77c6c82c9116b9ffe3c97b34716fe20418455876c40e';
}

String ownedModelLabel(String digest) => switch (digest) {
  LocalWeights.large => 'Qwen3 14B',
  LocalWeights.nine => 'Qwen3.5 9B',
  LocalWeights.small => 'Qwen2.5 0.5B',
  LocalWeights.coder => 'Qwen2.5 Coder 0.5B',
  _ => '未识别的模型',
};

/// Mirrors owned_node/wire.rs. A pairing alone is never an approval.
bool isOwnedTextDevice(OwnedDevice device) =>
    device.state == 'ready' &&
    switch (device.backend) {
      'cpu-llama.cpp' => device.modelSha256 == LocalWeights.small,
      'nvidia-llama.cpp' => const {
        LocalWeights.small,
        LocalWeights.nine,
        LocalWeights.large,
      }.contains(device.modelSha256),
      _ => false,
    };

/// Planning, branch execution and project batches currently bind the peer's
/// registered 9B weight. A different paired model cannot silently stand in.
bool isOwnedNine(OwnedDevice? device) =>
    device != null &&
    device.modelSha256 == LocalWeights.nine &&
    isOwnedTextDevice(device);
