import 'dart:async';
import 'dart:math';

import 'package:chopper/chopper.dart' show ChopperHttpException;
import 'package:finamp/services/app_opened.dart';
import 'package:finamp/services/current_track_metadata_provider.dart';
import 'package:finamp/services/music_player_background_task.dart';
import 'package:finamp/services/network_status.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/widgets.dart' show AppLifecycleState, WidgetsBinding;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:get_it/get_it.dart';

/// Loads again what failed for want of a connection: lists that couldn't be loaded as the app was opened used to stay
/// failed until it was closed. One for all, so many failed lists don't each keep checking for a network.
class SelfRepair {
  SelfRepair._();

  static final instance = SelfRepair._();

  /// How long to wait before the first try; doubles up to [longestPause].
  @visibleForTesting
  static Duration firstPause = const Duration(seconds: 5), longestPause = const Duration(minutes: 1);

  /// The longest single wait, so nothing that's no longer needed is waited for long.
  static const _step = Duration(seconds: 5);

  final _waiting = <_Failed>{};

  /// How many times in a row each provider failed.
  final _failures = Expando<int>();

  bool _running = false;
  Timer? _timer;
  Completer<void> _paused = Completer<void>();

  /// Whether music plays, and each change of it.
  @visibleForTesting
  static Stream<bool> Function() playing = () => GetIt.instance.isRegistered<MusicPlayerBackgroundTask>()
      ? GetIt.instance<MusicPlayerBackgroundTask>().playbackState.map((state) => state.playing)
      : const Stream.empty();

  /// Completes once the app is in front: nobody sees a list in the background, where Android can cut off the app. Or
  /// once music plays: then the lock screen may show what's missing, and Android leaves the app alone.
  @visibleForTesting
  static Future<void> Function() inFront = () async {
    if (!const [
      AppLifecycleState.paused,
      AppLifecycleState.hidden,
      AppLifecycleState.detached,
    ].contains(WidgetsBinding.instance.lifecycleState)) {
      return;
    }
    final ready = Completer<void>();
    void done() {
      if (!ready.isCompleted) ready.complete();
    }

    final listener = onAppOpened(done);
    final music = playing().listen((plays) {
      if (plays) done();
    });
    await ready.future;
    listener.dispose();
    await music.cancel();
  };

  /// Whether [error] can pass by itself: no connection, or a server that's starting or overloaded.
  static bool canPass(Object? error) =>
      NetworkStatus.isNetworkFailure(error) || (error is ChopperHttpException && error.response.statusCode >= 500);

  /// Has everything that failed load again now, as the listener asks for it.
  void retryNow() {
    _retry(_waiting.toList());
  }

  void _retry(List<_Failed> failed) {
    for (final one in failed) {
      if (_remove(one)) one.again();
    }
    refreshTrackInBackground();
  }

  bool _remove(_Failed? failed) {
    if (!_waiting.remove(failed)) return false;
    if (_waiting.isEmpty) _endPause();
    return true;
  }

  Future<void> _pause(Duration duration) {
    _paused = Completer<void>();
    _timer = Timer(duration, _endPause);
    return _paused.future;
  }

  void _endPause() {
    _timer?.cancel();
    if (!_paused.isCompleted) _paused.complete();
  }

  Future<void> _run() async {
    if (_running) return;
    _running = true;
    try {
      while (_waiting.isNotEmpty) {
        final away = Stopwatch()..start();
        await inFront();
        // Just back: whatever kept it from loading is likely over.
        if (away.elapsed > const Duration(seconds: 1)) retryNow();
        switch (await NetworkStatus.waitForNetwork(_step)) {
          case NetworkWait.stillOffline:
            break;
          case NetworkWait.cameBack:
            retryNow();
          case NetworkWait.online:
            _retry(_waiting.where((failed) => failed.left <= Duration.zero).toList());
            if (_waiting.isEmpty) return;
            final next = _waiting.map((failed) => failed.left).reduce((a, b) => a < b ? a : b);
            await _pause(next < _step ? next : _step);
        }
      }
    } finally {
      _running = false;
    }
  }
}

class _Failed {
  _Failed(this.again, this._pause);

  final void Function() again;
  final Duration _pause;
  final _since = Stopwatch()..start();

  /// How long until it's tried again.
  Duration get left => _pause - _since.elapsed;
}

/// The outcome of [load], for a provider to give as its own. If the connection fails, [ref]'s provider loads again by
/// itself once there is one, for as long as anyone looks at it. To be called before the provider waits for anything.
Future<T> retryOnceConnected<T>(Ref ref, Future<T> Function() load) async {
  final repair = SelfRepair.instance;
  var disposed = false;
  _Failed? waiting;
  ref.onDispose(() {
    disposed = true;
    // Still waiting: it isn't the next try but the end of it, or someone asked for a new one.
    if (repair._remove(waiting)) repair._failures[ref] = null;
  });
  try {
    final result = await load();
    repair._failures[ref] = null;
    return result;
  } catch (error) {
    if (!disposed && SelfRepair.canPass(error)) {
      final failures = repair._failures[ref] ?? 0;
      repair._failures[ref] = failures + 1;
      final pause = SelfRepair.firstPause * pow(2, min(failures, 10));
      final failed = waiting = _Failed(
        ref.invalidateSelf,
        pause < SelfRepair.longestPause ? pause : SelfRepair.longestPause,
      );
      repair._waiting.add(failed);
      unawaited(repair._run());
    }
    rethrow;
  }
}
