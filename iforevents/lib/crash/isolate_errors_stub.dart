/// The web has no isolate error listener; errors arrive through the platform dispatcher.
void listenToIsolateErrors(
  void Function(Object error, StackTrace? stack) onError,
) {}

String dartVersion() => '';
