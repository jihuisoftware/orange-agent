import 'src/rust/api/host.dart';

/// Closing signals the old actor, whose SQLite lock may outlive the view.
/// Only retry opening this same profile. Never close another process, change
/// directories or retry any command on an existing host.
Future<HostView> openPersonalProfile(
  String path, {
  Future<HostView> Function({required String applicationDataDirectory}) open =
      initializeHost,
}) async {
  const delays = [50, 100, 200, 400, 800, 1000];
  for (var i = 0; ; i++) {
    try {
      return await open(applicationDataDirectory: path);
    } on BridgeError catch (error) {
      if (error.code != 'HOST_BUSY' || i == delays.length) rethrow;
      await Future<void>.delayed(Duration(milliseconds: delays[i]));
    }
  }
}

class BridgeStartupFailure implements Exception {
  const BridgeStartupFailure(this.cause);
  final Object cause;
}

/// A bridge belongs to the application process. Opening its journal is a separate,
/// retryable operation and simultaneous callers share the same connection attempt.
class DesktopConnection {
  DesktopConnection({required this.initializeBridge, required this.openHost});
  final Future<void> Function() initializeBridge;
  final Future<HostView> Function() openHost;
  bool _bridgeReady = false;
  Future<HostView>? _pending;

  Future<HostView> connect() =>
      _pending ??= _open().whenComplete(() => _pending = null);

  Future<HostView> _open() async {
    if (!_bridgeReady) {
      try {
        await initializeBridge();
        _bridgeReady = true;
      } catch (error, stack) {
        Error.throwWithStackTrace(BridgeStartupFailure(error), stack);
      }
    }
    return openHost();
  }
}
