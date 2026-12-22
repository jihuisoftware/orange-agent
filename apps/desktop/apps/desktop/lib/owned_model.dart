/// Labels only. Rust verifies the complete model digest and backend.
String ownedModelLabel(String digest) => switch (digest) {
  'a8cc1361f3145dc01f6d77c6c82c9116b9ffe3c97b34716fe20418455876c40e' =>
    'Qwen3 14B',
  '02d45dc1cf451ba2475ac33b301c2dd8f985abe4c182ce04a1f2f5bf0260278d' =>
    'Qwen3.5 9B',
  '74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db' =>
    'Qwen2.5 0.5B',
  _ => '未识别的模型',
};
