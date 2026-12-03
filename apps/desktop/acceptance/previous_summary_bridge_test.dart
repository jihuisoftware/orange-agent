import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

void main() {
  test(
    'typed receipt client refuses a preceding native library at initialization',
    () async {
      final bridge = ExternalLibrary.open(
        Platform.environment['ORANGE_PREVIOUS_SUMMARY_BRIDGE']!,
      );
      await expectLater(
        RustLib.init(externalLibrary: bridge),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'source identity',
            contains('different from Rust side'),
          ),
        ),
      );
      stdout.writeln('DESKTOP_PREVIOUS_SUMMARY_BRIDGE refusedBeforeHost=true');
    },
  );
}
