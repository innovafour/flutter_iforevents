import 'dart:io' show Platform;
import 'dart:isolate';

/// Sends the uncaught errors of the current isolate to [onError].
void listenToIsolateErrors(
  void Function(Object error, StackTrace? stack) onError,
) {
  final port = RawReceivePort((dynamic pair) {
    if (pair is List && pair.length == 2) {
      final error = pair[0] ?? 'Unknown isolate error';
      final stack = pair[1] is String
          ? StackTrace.fromString(pair[1] as String)
          : null;
      onError(error is Object ? error : error.toString(), stack);
    }
  });
  Isolate.current.addErrorListener(port.sendPort);
}

/// The Dart version, `3.10.0` from `3.10.0 (stable) (...) on "android_arm64"`.
String dartVersion() => Platform.version.split(' ').first;
