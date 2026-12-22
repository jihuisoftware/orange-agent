import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/src/rust/api/host.dart';

import '../integration_test/owned_model_fixture.dart';

void main() {
  const original = BridgeError(
    code: 'MODEL_START_FAILED',
    correlationId: 'original',
  );
  final secondary = StateError('unconfirmed stop');
  test(
    'a secondary cleanup failure preserves the actual first model error',
    () async {
      Object? primary;
      Future<void> fixture() async {
        try {
          throw original;
        } catch (error) {
          primary = error;
          rethrow;
        } finally {
          await cleanupAfter(primary, () async => throw secondary);
        }
      }

      await expectLater(fixture(), throwsA(same(original)));
      await expectLater(
        cleanupAfter(null, () async => throw secondary),
        throwsA(same(secondary)),
      );
    },
  );
}
