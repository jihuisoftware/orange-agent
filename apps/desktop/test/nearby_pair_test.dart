import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/nearby_pair.dart';
import 'package:orange_desktop/src/rust/api/owned_node.dart';

void main() {
  const model =
      '74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db';
  final row = {
    'device': 'a' * 64,
    'model': model,
    'mark': 'AABBCCDDEE12',
    'ip': '192.168.0.9',
    'target': '43138',
    'port': '50401',
    'cert': base64Encode(List.filled(350, 1)),
  };
  test('discovery rejects public, local and malformed destinations', () {
    for (final ip in ['8.8.8.8', '127.0.0.1', '::1', '192.168.0.9/path']) {
      expect(() => NearbyNode.parse({...row, 'ip': ip}), throwsFormatException);
    }
    expect(
      () => NearbyNode.parse({...row, 'port': '43138'}),
      throwsFormatException,
    );
  });
  test(
    'a request covers only the advertised model, node, endpoint and pairing',
    () {
      final node = NearbyNode.parse(row);
      OwnedReview review({
        String? question,
        String? endpoint,
        String? device,
        String? sha,
      }) => OwnedReview(
        reviewId: 'review',
        digest: 'digest',
        device: device ?? node.device,
        peer: 'peer',
        modelSha256: sha ?? model,
        backend: 'nvidia-llama.cpp',
        endpoint: endpoint ?? node.endpoint,
        expiresUnix: '123',
        question: question,
      );
      expect(node.accepts(review()), isTrue);
      expect(node.accepts(review(question: 'other action')), isFalse);
      expect(
        node.accepts(review(endpoint: 'https://192.168.0.2:43138')),
        isFalse,
      );
      expect(node.accepts(review(device: 'b' * 64)), isFalse);
      expect(node.accepts(review(sha: 'b' * 64)), isFalse);
    },
  );
}
