// Must run in a separate Flutter tester process. Never substitute a mock API.
import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'reject a build 13 bridge before initializing the new project report codec',
    () async {
      final old = Platform.environment['ORANGE_PREVIOUS_BRIDGE']!;
      final current = Platform.environment['ORANGE_CURRENT_BRIDGE']!;
      expect(
        File(old).resolveSymbolicLinksSync(),
        isNot(File(current).resolveSymbolicLinksSync()),
      );
      final previous = ExternalLibrary.open(old);
      await expectLater(
        RustLib.init(externalLibrary: previous),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'reason',
            contains('Content hash on Dart side'),
          ),
        ),
      );
      await RustLib.init(externalLibrary: ExternalLibrary.open(current));
      RustLib.dispose();
    },
  );
}
