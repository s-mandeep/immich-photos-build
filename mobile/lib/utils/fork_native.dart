// Fork (mandeep/photos): small native helpers for iOS background backup, on the fork's method channel
// (MirrorApiImpl.swift). Every call fails soft: off iOS or without the channel it returns null.
import 'package:flutter/services.dart';
import 'package:immich_mobile/extensions/platform_extensions.dart';

class ForkNative {
  static const _channel = MethodChannel('immich.fork/mirror');

  /// Native code tries important-use, volume and file-system capacity, in order.
  static Future<int?> freeBytes() async {
    if (!CurrentPlatform.isIOS) {
      return null;
    }
    for (final source in const ['importantUsage', 'volumeAvailableCapacity', 'systemFreeSize']) {
      try {
        final bytes = await _channel.invokeMethod<int>('freeBytes', source).timeout(const Duration(seconds: 3));
        if (bytes != null && bytes > 0) {
          return bytes;
        }
      } catch (_) {
        // Try the next independent reading. A timeout is not proof of a full disk.
      }
    }
    return null;
  }

  /// Runs [action] inside a UIApplication background task, so iOS gives the app about 30 s to finish
  /// it after the app is sent to the background or woken by the background URLSession.
  static Future<T> withBackgroundTime<T>(Future<T> Function() action) async {
    int? id;
    if (CurrentPlatform.isIOS) {
      try {
        id = await _channel.invokeMethod<int>('beginBackgroundTask');
      } catch (_) {}
    }
    try {
      return await action();
    } finally {
      if (id != null) {
        try {
          await _channel.invokeMethod('endBackgroundTask', id);
        } catch (_) {}
      }
    }
  }
}
