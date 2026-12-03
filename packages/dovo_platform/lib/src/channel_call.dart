// A method-channel call that answers null when the platform side is missing or fails, for ports
// whose every call is optional (the feature simply stays off).

import 'package:flutter/services.dart';

/// Optional calls on a [MethodChannel].
extension OptionalChannelCall on MethodChannel {
  /// Invokes [method] with [args]; null when the platform has no handler or reports an error.
  Future<T?> invokeOrNull<T>(String method, [Object? args]) async {
    try {
      return await invokeMethod<T>(method, args);
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }
}
