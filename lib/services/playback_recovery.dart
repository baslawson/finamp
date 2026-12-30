import 'dart:async';

import 'package:audio_session/audio_session.dart';
import 'package:finamp/services/network_status.dart';
import 'package:just_audio/just_audio.dart';

/// Reload the next entry explicitly: Android ignores seeks after a source error,
/// and a bare load() starts the playlist at index zero again.
/// Without a connection every next entry would fail as well, so it stops at the first one that has none, and answers
/// with its index and the error, for the caller to wait there.
Future<({int index, Object error})?> recoverPlaybackAfterError({
  required AudioPlayer player,
  required bool Function() ownsQueue,
  required Future<void> Function(int index, Future<void> Function() reload) duringReload,
  ShuffleOrder? shuffleOrder,
  int maxSkips = 3,
  void Function(Object error)? onFailure,
}) async {
  final sources = List<AudioSource>.of(player.audioSources);
  final indices = player.shuffleModeEnabled
      ? List<int>.of(player.shuffleIndices)
      : List<int>.generate(sources.length, (index) => index);
  final failedIndex = player.currentIndex;
  var next = player.nextIndex;
  final visited = <int>{?failedIndex};
  final order = _RetainedShuffleOrder(shuffleOrder ?? DefaultShuffleOrder(), List<int>.of(player.shuffleIndices));

  for (var attempt = 0; attempt < maxSkips && next != null && visited.add(next); attempt++) {
    if (!ownsQueue()) return null;
    final index = next;
    final position = indices.indexOf(index);
    if (position < 0) break;
    try {
      await duringReload(position, () async {
        if (!ownsQueue()) return;
        // setAudioSources retains play/pause intent, including a pause made
        // while loading. Copying sources also avoids aliasing the live playlist.
        order.retainNextShuffle();
        await player.setAudioSources(sources, initialIndex: index, initialPosition: Duration.zero, shuffleOrder: order);
      });
      return null;
    } on PlayerInterruptedException {
      return null; // A newer selection owns playback now.
    } on PlayerException catch (error) {
      if (!ownsQueue()) return null;
      if (isConnectionFailure(error)) return (index: index, error: error);
      onFailure?.call(error);
      next = position + 1 < indices.length
          ? indices[position + 1]
          : player.loopMode == LoopMode.all && indices.isNotEmpty
          ? indices.first
          : null;
    }
  }
  // Keep the queue available for retry, but do not leave the UI "playing" when
  // the connection or several consecutive sources have failed.
  if (ownsQueue()) await player.pause();
  return null;
}

/// Whether [error] is the connection failing on the way to a song, rather than the server answering or the file itself.
bool isConnectionFailure(Object? error) =>
    error is PlayerException && (error.message?.contains('ERROR_CODE_IO_NETWORK_CONNECTION_') ?? false);

/// Whether [error] is the connection taking too long, which a server stuck on one song causes just as well.
bool isConnectionTimeout(Object? error) =>
    error is PlayerException && (error.message?.contains('ERROR_CODE_IO_NETWORK_CONNECTION_TIMEOUT') ?? false);

enum ConnectionWaitResult {
  /// The song loaded.
  resumed,

  /// The phone has a network all along, so it's this song: go on with the next one.
  notTheConnection,

  /// The connection is back, but the song fails for another reason: go on with the next one.
  unplayable,

  /// No connection in time. The place is kept, see [ConnectionWait.parked].
  gaveUp,

  /// Something else is to be played, or nothing.
  abandoned,
}

/// Keeps the place in the queue while there's no connection, and goes on from there once there is one, instead of
/// running through songs that would all fail. After an error the player has nothing loaded and ignores skips and
/// seeks, so those come here meanwhile: see [redirect].
class ConnectionWait {
  ConnectionWait({
    this.patience = const Duration(minutes: 5),
    this.firstPause = const Duration(seconds: 2),
    this.longestPause = const Duration(seconds: 30),
  });

  /// How long to wait; music starting by itself much later would only surprise.
  final Duration patience;

  /// Between tries while Android reports a network that doesn't get through; doubles up to [longestPause].
  final Duration firstPause, longestPause;

  /// The longest single wait for a network, so one that's no longer needed doesn't keep checking for long.
  static const _step = Duration(seconds: 15);

  static const _hangs = Object();

  Object? _run;
  bool _parked = false, _redirected = false, _trying = false;
  Completer<void> _wake = Completer<void>();
  String? _item;
  Duration _position = Duration.zero;

  /// Waiting, or [parked].
  bool get active => _run != null || _parked;

  /// It took too long: the place is kept, for [run] to go on from when the listener presses play.
  bool get parked => _parked;

  /// The song to go on with, and where in it.
  String? get item => _item;
  Duration get position => _position;

  /// The listener chose another song or place meanwhile: it's tried at once, as it may be on the phone.
  void redirect(String item, Duration position) {
    if (!active) return;
    _item = item;
    _position = position;
    _redirected = true;
    if (!_wake.isCompleted) _wake.complete();
  }

  /// The listener wants to hear it now: no more waiting before the next try.
  void hurry() {
    if (_run != null && !_trying) redirect(_item!, _position);
  }

  /// The player has a song loaded. If that wasn't done here, it was told to play by something else (a call that ended,
  /// say) and got through, so there's nothing left to wait for.
  void playerReady() {
    if (active && !_trying) abandon();
  }

  /// Another queue takes over, or playback stops.
  void abandon() {
    _run = null;
    _parked = false;
    if (!_wake.isCompleted) _wake.complete();
  }

  /// Waits for a connection and then has [load] load [item] at [position]; it answers with what went wrong, or null.
  /// With [maybeServer], a phone that has a network means the wait is pointless. [tryFirst] is for the listener
  /// asking: that's worth a try before any waiting.
  Future<ConnectionWaitResult> run({
    required String item,
    required Duration position,
    required Future<Object?> Function(String item, Duration position) load,
    bool maybeServer = false,
    bool tryFirst = false,
  }) async {
    final run = _run = Object();
    _parked = false;
    _item = item;
    _position = position;
    _redirected = tryFirst;
    bool abandoned() => !identical(_run, run);
    final waited = Stopwatch()..start();
    Duration left() => waited.elapsed >= patience ? Duration.zero : patience - waited.elapsed;
    var pause = firstPause;
    var wasOffline = false, tried = false;
    _trying = false;
    ConnectionWaitResult giveUp() {
      _parked = true;
      return ConnectionWaitResult.gaveUp;
    }

    try {
      while (true) {
        _wake = Completer<void>();
        if (!_redirected) {
          final wait = await _unlessWoken(NetworkStatus.waitForNetwork(left() < _step ? left() : _step));
          if (abandoned()) return ConnectionWaitResult.abandoned;
          if (wait == null) continue;
          if (wait.value == NetworkWait.stillOffline) {
            wasOffline = true;
            if (left() == Duration.zero) return giveUp();
            continue;
          }
          final cameBack = wait.value == NetworkWait.cameBack;
          if (cameBack) wasOffline = true;
          if (maybeServer && !wasOffline) return ConnectionWaitResult.notTheConnection;
          // A network that's reported but doesn't get through is tried again now and then.
          if (!cameBack && (tried || !wasOffline)) {
            if (left() == Duration.zero) return giveUp();
            await _unlessWoken(Future<void>.delayed(pause < left() ? pause : left()));
            if (abandoned()) return ConnectionWaitResult.abandoned;
            pause = pause * 2 < longestPause ? pause * 2 : longestPause;
            if (_redirected) continue;
          }
        } else {
          _redirected = false;
          wasOffline = true;
          waited.reset();
          pause = firstPause;
        }
        tried = true;
        _trying = true;
        final ({Object? value})? loaded;
        try {
          // A load that hangs doesn't get more time than there is, though always enough for a real try.
          loaded = await _unlessWoken(
            load(_item!, _position).timeout(left() > longestPause ? left() : longestPause, onTimeout: () => _hangs),
          );
        } finally {
          if (!abandoned()) _trying = false;
        }
        if (abandoned()) return ConnectionWaitResult.abandoned;
        if (loaded == null || _redirected) continue;
        final error = loaded.value;
        if (error == null) return ConnectionWaitResult.resumed;
        if (identical(error, _hangs)) return giveUp();
        // Neither a try that something else got in the way of, nor a queue edited during it, says anything about the song.
        if (!isConnectionFailure(error) && error is! PlayerInterruptedException && error is! _QueueChanged) {
          return ConnectionWaitResult.unplayable;
        }
      }
    } finally {
      if (!abandoned()) _run = null;
    }
  }

  /// What [future] gives, or null once [redirect] or [abandon] is called first.
  Future<({T value})?> _unlessWoken<T>(Future<T> future) =>
      Future.any<({T value})?>([future.then((value) => (value: value)), _wake.future.then((_) => null)]);
}

/// Loads the entry at [index] in the queue, keeping the queue and the play/pause state. Answers with what went wrong,
/// or null once it's loaded.
Future<Object?> loadEntry({
  required AudioPlayer player,
  required int index,
  required Duration position,
  required Future<void> Function(int index, Future<void> Function() reload) duringReload,
  ShuffleOrder? shuffleOrder,
}) async {
  final sources = List<AudioSource>.of(player.audioSources);
  if (sources.isEmpty) return null;
  bool loaded() => player.processingState != ProcessingState.idle && player.processingState != ProcessingState.loading;
  final indices = List<int>.of(player.shuffleIndices);
  final order = _RetainedShuffleOrder(shuffleOrder ?? DefaultShuffleOrder(), indices);
  try {
    await duringReload(
      player.shuffleModeEnabled ? indices.indexOf(index) : index,
      () => player.setAudioSources(sources, initialIndex: index, initialPosition: position, shuffleOrder: order),
    );
    return loaded() ? null : PlayerInterruptedException('Unloaded again');
  } on PlayerInterruptedException catch (error) {
    return loaded() && player.currentIndex == index ? null : error;
  } catch (error) {
    return error;
  }
}

/// Whether [error] is the phone's audio decoder giving up. It happens to tracks that play fine, as Android moves the
/// sound to another output (a Bluetooth speaker disconnecting), so the track is worth loading again; a damaged file
/// fails the same way, but then fails again.
bool isDecoderFailure(Object error) =>
    error is PlayerException && (error.message?.contains('ERROR_CODE_DECODING_FAILED') ?? false);

/// Whether [error] is a downloaded song's file not being there.
bool isFileMissing(Object error) =>
    error is PlayerException && (error.message?.contains('ERROR_CODE_IO_FILE_NOT_FOUND') ?? false);

/// A track gets one more try after a decoder failure; failing again within [window], it's taken to be damaged.
class DecoderRetries {
  DecoderRetries({this.window = const Duration(minutes: 1)});
  final Duration window;
  String? _item;
  DateTime? _at;

  bool allow(String item, DateTime now) {
    if (item == _item && _at != null && now.difference(_at!) < window) return false;
    _item = item;
    _at = now;
    return true;
  }
}

/// A play press with nothing loaded yet, as when a Bluetooth button starts the app in the background: Android may keep
/// the network from the app for a while, so loading the saved queue keeps trying until the listener pauses.
class SavedQueueResume {
  Future<bool>? _running;
  int _pauses = 0;
  int _pausesAtPress = 0;

  /// The listener paused or stopped: they no longer want the press still waiting to start anything.
  void paused() => _pauses++;

  /// Treats losing the sound as a pause, so a press still waiting can't start the music on the phone's speaker. With
  /// ducking on, the player handles these by itself and they never reach [paused]. Android only reports [becomingNoisy]
  /// while the app holds the audio focus, which it may not yet while waiting, hence the removed devices as well.
  void watch({
    required Stream<AudioInterruptionEvent> interruptions,
    required Stream<void> becomingNoisy,
    required Stream<AudioDevicesChangedEvent> devicesChanged,
  }) {
    interruptions.listen((event) {
      if (event.begin && event.type != AudioInterruptionType.duck) paused();
    });
    becomingNoisy.listen((_) => paused());
    devicesChanged.listen((event) {
      if (event.devicesRemoved.any((device) => device.isOutput)) paused();
    });
  }

  /// Loads the queue with [load], and answers whether there's anything to play. [load] is told how to check that the
  /// press still stands. Presses during a load share it, and [onNoConnection] is called once if it never got through.
  Future<bool> resume(
    Future<bool> Function(bool Function() stillWanted) load, {
    Duration patience = const Duration(minutes: 1),
    Duration firstPause = const Duration(seconds: 2),
    void Function()? onNoConnection,
  }) {
    _pausesAtPress = _pauses;
    return _running ??= _load(load, patience, firstPause, onNoConnection).whenComplete(() => _running = null);
  }

  Future<bool> _load(
    Future<bool> Function(bool Function() stillWanted) load,
    Duration patience,
    Duration firstPause,
    void Function()? onNoConnection,
  ) async {
    try {
      bool stillWanted() => _pauses == _pausesAtPress;
      return await NetworkStatus.retryWhileOffline(
            () => load(stillWanted),
            patience: patience,
            firstPause: firstPause,
            stop: () => !stillWanted(),
          ) ??
          false;
    } catch (error) {
      if (NetworkStatus.isNetworkFailure(error)) onNoConnection?.call();
      rethrow;
    }
  }
}

/// Where the playing track got to, kept by the track itself, as its place in the queue can change while paused.
class LastPlayed {
  String? _item;
  Duration _position = Duration.zero;

  void note(String? item, Duration position) {
    _item = item;
    _position = position;
  }

  /// Where [item] got to; the start if another track played since.
  Duration of(String item) => item == _item ? _position : Duration.zero;
}

/// Load the failed entry again where it was, keeping the queue and the play/pause state. Returns false when it
/// failed again, so the caller can go on to the next one; true also when a newer queue took over.
Future<bool> reloadAfterError({
  required AudioPlayer player,
  required bool Function() ownsQueue,
  required Future<void> Function(int index, Future<void> Function() reload) duringReload,
  required Duration position,
  ShuffleOrder? shuffleOrder,
}) async {
  final index = player.currentIndex;
  if (index == null) return false;
  final sources = List<AudioSource>.of(player.audioSources);
  final indices = player.shuffleModeEnabled
      ? List<int>.of(player.shuffleIndices)
      : List<int>.generate(sources.length, (index) => index);
  final queuePosition = indices.indexOf(index);
  if (queuePosition < 0) return false;
  final order = _RetainedShuffleOrder(shuffleOrder ?? DefaultShuffleOrder(), List<int>.of(player.shuffleIndices));
  try {
    await duringReload(queuePosition, () async {
      if (!ownsQueue()) return;
      await player.setAudioSources(sources, initialIndex: index, initialPosition: position, shuffleOrder: order);
    });
    return true;
  } on PlayerInterruptedException {
    return true; // A newer selection owns playback now.
  } catch (_) {
    // Also the queue changing as it reloads. A queue that changed meanwhile isn't this failure's to skip on; otherwise
    // the caller skips, which also leaves playback paused rather than stuck if that fails too.
    return !ownsQueue();
  }
}

/// The queue was edited while it was loading again.
class _QueueChanged extends StateError {
  _QueueChanged() : super('Playback recovery queue changed');
}

/// Retain the exact queue order for recovery, then delegate later shuffle/edit
/// operations to the queue's usual policy (including artist spacing and Next Up).
class _RetainedShuffleOrder extends ShuffleOrder {
  _RetainedShuffleOrder(this.delegate, this.savedIndices);
  final ShuffleOrder delegate;
  final List<int> savedIndices;
  bool _retain = true;
  void retainNextShuffle() => _retain = true;
  @override
  List<int> get indices => delegate.indices;
  @override
  void shuffle({int? initialIndex}) {
    if (!_retain) {
      delegate.shuffle(initialIndex: initialIndex);
      return;
    }
    if (savedIndices.length != indices.length) throw _QueueChanged();
    indices
      ..clear()
      ..addAll(savedIndices);
    _retain = false;
  }

  @override
  void insert(int index, int count) {
    if (_retain && indices.isEmpty && count == savedIndices.length) {
      // The queue going back in: in its own order from the start, as skips during the reload already count from it.
      indices.addAll(savedIndices);
    } else {
      delegate.insert(index, count);
    }
  }

  @override
  void removeRange(int start, int end) => delegate.removeRange(start, end);
  @override
  void clear() => delegate.clear();
}
