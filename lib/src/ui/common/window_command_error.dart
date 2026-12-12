import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../window_entry.dart';

/// Reports errors from UI callbacks that cannot return a command's Future.
void reportWindowCommand(
    String operation, WindowEntryId id, Future<void> result) {
  unawaited(result.catchError((Object error, StackTrace stack) {
    FlutterError.reportError(FlutterErrorDetails(
      library: 'jdwm',
      context: ErrorDescription('requesting $operation for window $id'),
      exception: error,
      stack: stack,
    ));
  }));
}
