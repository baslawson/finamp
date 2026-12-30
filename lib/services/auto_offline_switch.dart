import 'package:flutter/foundation.dart' show visibleForTesting;

/// Turns offline mode on and off by itself, once what asks for it has lasted: a lift or a tunnel mustn't.
class AutoOfflineSwitch {
  AutoOfflineSwitch({
    required this.enabled,
    required this.wanted,
    required this.isOffline,
    required this.set,
    required this.cutOff,
    required this.streaming,
    this.onWaiting,
  });

  /// Whether offline mode may be switched at all.
  final bool Function() enabled;

  /// Whether offline mode should be on, going by the network there is now.
  final Future<bool> Function() wanted;

  final bool Function() isOffline;
  final void Function(bool offline) set;

  /// Whether the system may keep the app off a network that's there, as Android does in the background.
  final bool Function() cutOff;

  /// Whether music from the server is playing, or waiting for its connection.
  final bool Function() streaming;

  /// Called with true as it starts waiting to see whether a change lasts, and with false once that's over.
  final void Function(bool waiting)? onWaiting;

  /// How long there must be no network to go offline, and how long there must be one to come back.
  @visibleForTesting
  static Duration offlineAfter = const Duration(seconds: 7), onlineAfter = const Duration(seconds: 2);

  /// The same as playback waits for its connection: going offline can take the songs that aren't downloaded out of the
  /// queue.
  @visibleForTesting
  static const offlineAfterStreaming = Duration(minutes: 5);

  bool _checking = false, _again = false;

  /// While it waits to see whether a change lasts: that it didn't, though it may be back by now.
  bool _interrupted = false;

  /// Something changed: looks whether offline mode still suits.
  Future<void> check() async {
    _again = true;
    if (_checking) {
      if (await wanted() == isOffline()) _interrupted = true;
      return;
    }
    _checking = true;
    try {
      while (_again) {
        _again = false;
        await _follow();
      }
    } finally {
      _checking = false;
    }
  }

  Future<void> _follow() async {
    var waited = Duration.zero, waiting = false;
    _interrupted = false;
    try {
      while (enabled()) {
        final offline = await wanted();
        if (!enabled() || offline == isOffline()) return;
        // Looked at again once the app is opened.
        if (offline && cutOff() && !streaming()) return;
        final wait = offline ? (streaming() ? offlineAfterStreaming : offlineAfter) : onlineAfter;
        if (waited >= wait) return set(offline);
        if (!waiting) onWaiting?.call(waiting = true);
        final step = offline ? offlineAfter : onlineAfter;
        await Future<void>.delayed(step);
        waited = _interrupted ? Duration.zero : waited + step;
        _interrupted = false;
      }
    } finally {
      if (waiting) onWaiting?.call(false);
    }
  }
}
