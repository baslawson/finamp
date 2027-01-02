import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:audio_service/audio_service.dart';
import 'package:finamp/services/streaming_quality.dart';
import 'package:finamp/services/listening_log_service.dart';
import 'package:finamp/services/listening_preferences.dart';
import 'package:finamp/services/discord_rpc.dart';
import 'package:finamp/services/missed_plays_service.dart';
import 'package:finamp/services/music_player_background_task.dart';
import 'package:finamp/services/playon_service.dart';
import 'package:finamp/services/queue_service.dart';
import 'package:finamp/utils/platform_helper.dart';
import 'package:flutter/foundation.dart';
import 'package:get_it/get_it.dart';
import 'package:logging/logging.dart';
import 'package:rxdart/rxdart.dart';
import 'package:window_manager/window_manager.dart';

import '../models/finamp_models.dart';
import '../models/jellyfin_models.dart' as jellyfin_models;
import 'package:finamp/services/played_recently.dart';
import 'package:finamp/services/scrobble_service.dart';
import 'finamp_settings_helper.dart';
import 'finamp_user_helper.dart';
import 'jellyfin_api_helper.dart';
import 'offline_listen_helper.dart';

/// One listen to a track, for the server's play count. Jellyfin counts a play when it's told that the track started, so
/// if that never arrives the play has to be sent afterwards.
class _Play {
  _Play(this.item);

  final FinampQueueItem item;
  final started = DateTime.now();
  final user = GetIt.instance<FinampUserHelper>().currentUser?.id;

  /// Telling the server that it started: true once that arrived, false if it certainly didn't, null if that's not
  /// clear. No future as long as that hasn't been tried; it can take minutes on a bad connection.
  Future<bool?>? told;

  /// Whether the server has it.
  bool counted = false;

  /// Whether it has been kept to send afterwards.
  bool kept = false;
}

/// A track queueing service for Finamp.
class PlaybackHistoryService {
  final _jellyfinApiHelper = GetIt.instance<JellyfinApiHelper>();
  final _audioService = GetIt.instance<MusicPlayerBackgroundTask>();
  final _queueService = GetIt.instance<QueueService>();
  final _offlineListenLogHelper = GetIt.instance<OfflineListenLogHelper>();
  final _playbackHistoryServiceLogger = Logger("PlaybackHistoryService");
  final _playOnService = GetIt.instance<PlayOnService>();

  // internal state

  final List<FinampHistoryItem> _history = []; // contains **all** items that have been played, including "next up"
  FinampHistoryItem? _currentTrack; // the currently playing track

  ({PlaybackState state, FinampQueueItem? item})? _previousPlayback;
  DateTime _lastPositionUpdate = DateTime.now();

  // How long the current track has actually played, without pauses: wall time from its start counts them.
  Duration _listened = Duration.zero;
  Duration _heardBeforeRewind = Duration.zero;
  DateTime? _playingSince;
  bool _audible = false;
  double _speed = 1;
  bool _heardRecorded = false;
  Timer? _heardTimer;

  _Play? _play; // the current listen to [_currentTrack]
  Timer? _missedTimer;

  /// How much of the current listen was last kept, in case the app is closed.
  Duration _keptListen = Duration.zero;
  Timer? _keepTimer;

  FinampQueueItem? _lastReportedTrackStopped; // used to prevent reporting a track as stopped multiple times

  /// The song that played to its end with nothing after it. Playing it again is a new listen.
  String? _ended;

  final _historyStream = BehaviorSubject<List<FinampHistoryItem>>.seeded(List.empty(growable: true));

  Timer? _periodicUpdateTimer;

  // config
  final int _maxQueueLengthToReport = 100;

  PlaybackHistoryService() {
    ListeningSession.excludeFromLearning.addListener(() {
      if (ListeningSession.excludeFromLearning.value) ListeningSession.exclude(_currentTrack);
    });
    var wasOffline = FinampSettingsHelper.finampSettings.isOffline;
    var reported = _reportedSettings;
    FinampSettingsHelper.finampSettingsListener.addListener(() {
      final isOffline = FinampSettingsHelper.finampSettings.isOffline;
      final now = _reportedSettings;
      if (reportsSettingsChange(wasOffline: wasOffline, isOffline: isOffline, before: reported, after: now)) {
        _updatePlaybackInfo();
      }
      if (wasOffline && !isOffline) unawaited(MissedPlaysService.send(now: true));
      wasOffline = isOffline;
      reported = now;
    });

    bool throttleRemoteSessionReporting = false;

    void onPlaybackStopped() {
      _playbackHistoryServiceLogger.info("Handling playback stop event");
      reportPlaybackStopped();
      // stop periodic background updates if playback has ended
      _periodicUpdateTimer?.cancel();
      if (isDesktop) {
        WindowManager.instance.setTitle("Finamp");
      }
      return;
    }

    _queueService.getQueueStream().listen((queueInfo) {
      if (queueInfo?.currentTrack == null && _currentTrack != null) {
        // playback stopped
        onPlaybackStopped();
      }
    });

    _audioService.playbackState.listen((event) {
      final prevPlayback = _previousPlayback;
      final prevState = prevPlayback?.state;
      final prevItem = _currentTrack?.item;
      final currentState = event;
      final currentIndex = currentState.queueIndex;
      try {
        // Sound is only heard while playing and not buffering. This can be the next track's sound already, so the
        // current one's clock stops first; the other's starts once it's the current one.
        final playing = currentIndex == null || currentIndex < 0
            ? null
            : _audioService.sequenceState.effectiveSequence.elementAtOrNull(currentIndex)?.tag;
        _setAudible(
          event.playing && event.processingState == AudioProcessingState.ready,
          event.speed,
          nextTrack: playing is FinampQueueItem && playing.id != prevItem?.id,
        );
        if (event.processingState == AudioProcessingState.completed &&
            prevState?.processingState != event.processingState) {
          onPlaybackStopped();
        }

        if (_playOnService.isControlled && !throttleRemoteSessionReporting) {
          _playbackHistoryServiceLogger.fine("Handling playbackState event as controlled by a remote session");
          throttleRemoteSessionReporting = true;
          Future.delayed(Duration(seconds: 1), () {
            throttleRemoteSessionReporting = false;
          });
          // If the session is being remote controlled, report playback aggressively
          _updatePlaybackInfo();
          return;
        }

        FinampQueueItem currentItem;
        if (currentIndex is! int ||
            currentIndex < 0 ||
            currentIndex >= _audioService.sequenceState.effectiveSequence.length) {
          if (isDesktop) {
            WindowManager.instance.setTitle("Finamp");
          }
          return;
        }
        if (_audioService.sequenceState.effectiveSequence[currentIndex].tag case FinampQueueItem item) {
          currentItem = item;
        } else {
          if (isDesktop) {
            WindowManager.instance.setTitle("Finamp");
          }
          return;
        }
        // The previous track's, before the next one starts counting.
        final heard = _heardInAll;
        if (currentState.processingState == AudioProcessingState.completed) _ended = currentItem.id;
        if (_ended == currentItem.id &&
            currentItem.id == prevItem?.id &&
            currentState.playing &&
            currentState.processingState == AudioProcessingState.ready &&
            currentState.position <= const Duration(seconds: 10)) {
          updateCurrentTrack(currentItem, forceNewTrack: true);
          // Its end was reported when it got there.
          onTrackChanged(currentItem, currentState, null, null, heard: heard);
        } else if (currentItem.id != prevItem?.id) {
          // After its end a song goes on only where the queue waits for more, not from its start.
          final again =
              _ended != null && _ended == prevItem?.id && currentState.position <= const Duration(seconds: 10);
          final reloaded = !again && _queueService.isReloadOf(prevItem?.id, currentItem.id);
          updateCurrentTrack(
            currentItem,
            // add to playback history if playback was stopped before
            forceNewTrack: currentState.playing != prevState?.playing,
            sameListen: reloaded,
          );
          if (currentState.queueIndex != prevState?.queueIndex || currentState.position != prevState?.position) {
            _playbackHistoryServiceLogger.fine(
              "Handling track change event from ${prevItem?.item.title} to ${currentItem.item.title}",
            );
            //TODO handle reporting track changes based on history changes, as that is more reliable
            onTrackChanged(currentItem, currentState, prevItem, prevState, heard: heard, reloaded: reloaded);
          }
        }
        // handle events that don't change the current track (e.g. loop, pause, seek, etc.)
        // handle play/pause events
        else if (currentState.playing != prevState?.playing) {
          _playbackHistoryServiceLogger.fine("Handling play/pause event for ${currentItem.item.title}");
          onPlaybackStateChanged(currentItem, currentState, prevState);
        }
        // handle seeking (changes updateTime (= last abnormal position change))
        else if (currentState.playing &&
            prevState != null &&
            // the previous event's item, not the current one: a jump across a track boundary is not a seek
            prevPlayback?.item?.id == currentItem.id &&
            // comparing the updateTime timestamps directly is unreliable, as they might just have different microsecond values
            // instead, compare the difference in milliseconds, with a small margin of error
            (currentState.position.inMilliseconds - prevState.position.inMilliseconds).abs() > 1500) {
          bool isSeekEvent = true;

          const nearTrackStart = Duration(seconds: 10);
          const nearTrackEnd = Duration(seconds: 10);

          // detect rewinding & looping a single track
          if (currentState.position.inMilliseconds <= nearTrackStart.inMilliseconds) {
            final duration = currentItem.item.duration;
            // a track cannot have looped before it has played through
            // elapsed time is required as well as position, which is unreliable across a track change
            // scale by speed so that faster playback still reaches the end of the track
            final playedFor = _currentTrack == null
                ? null
                : DateTime.now().difference(_currentTrack!.startTime) * currentState.speed;
            if (duration != null &&
                playedFor != null &&
                playedFor >= duration - _playedThroughSlack(duration) &&
                prevState.position >= duration - nearTrackEnd) {
              // looping a single track
              updateCurrentTrack(currentItem, forceNewTrack: true); // add to playback history
              //TODO handle reporting track changes based on history changes, as that is more reliable
              onTrackChanged(currentItem, currentState, prevItem, prevState, heard: heard);
              isSeekEvent = false; // don't report seek event
            } else {
              // rewinding
              // add to playback history, though it's still one listen as far as the server is concerned
              updateCurrentTrack(currentItem, forceNewTrack: true, sameListen: true);
              // don't return, report seek event
              isSeekEvent = true;
            }
          }

          if (isSeekEvent) {
            // rate limit updates (only send update after no changes for 3 seconds) and if the track is still the same
            Future.delayed(const Duration(seconds: 3, milliseconds: 500), () {
              var newCurrentTrack =
                  _audioService.queueIndex != null && _audioService.sequenceState.effectiveSequence.isNotEmpty
                  ? _audioService.sequenceState.effectiveSequence[_audioService.queueIndex!].tag as FinampQueueItem
                  : null;
              if (_lastPositionUpdate.add(const Duration(seconds: 3)).isBefore(DateTime.now()) &&
                  currentItem.item.id == newCurrentTrack?.item.id) {
                _playbackHistoryServiceLogger.fine("Handling seek event for ${currentItem.item.title}");
                onPlaybackStateChanged(currentItem, currentState, prevState);
              }
              _lastPositionUpdate = DateTime.now();
            });
          }
        }
        // maybe handle toggling shuffle when sending the queue? would result in duplicate entries in the activity log, so maybe it's not desirable
        // same for updating the queue / next up
      } finally {
        // on iOS the reported queue index advances before the position, so this state describes prevItem
        _previousPlayback = (state: currentState, item: prevItem);
      }
    });

    // initialize periodic session updates
    _resetPeriodicUpdates();

    //TODO update progress if queue should be reported and queue changed (e.g. changed shuffle order)

    //TODO Tell Jellyfin we're not / no longer playing audio on startup - doesn't currently work because an item ID is required, and we don't have one (yet)
    // if (!FinampSettingsHelper.finampSettings.isOffline) {
    // final playbackInfo = generatePlaybackProgressInfoFromState(const MediaItem(id: "", title: ""), _audioService.playbackState.valueOrNull ?? PlaybackState());
    // if (playbackInfo != null) {
    // _playbackHistoryServiceLogger.info("Stopping playback progress after startup");
    // _jellyfinApiHelper.stopPlaybackProgress(playbackInfo);
    // }
    // }
  }

  List<FinampHistoryItem> get history => _history;

  /// What a playback report takes from the settings and the player's modes.
  Object get _reportedSettings =>
      (FinampSettingsHelper.finampSettings.currentVolume, _queueService.loopMode, _queueService.playbackOrder);

  /// A settings change is reported on coming back online, or when it changes what a report says (volume, loop,
  /// order); not on every other setting saved, many of them while playing.
  @visibleForTesting
  static bool reportsSettingsChange({
    required bool wasOffline,
    required bool isOffline,
    required Object before,
    required Object after,
  }) => !isOffline && (wasOffline || before != after);

  BehaviorSubject<List<FinampHistoryItem>> get historyStream => _historyStream;

  void _resetPeriodicUpdates() {
    _periodicUpdateTimer?.cancel(); // remove old timer

    _periodicUpdateTimer = Timer.periodic(
      Duration(seconds: FinampSettingsHelper.finampSettings.periodicPlaybackSessionUpdateFrequencySeconds),
      (timer) {
        _reportPeriodicSessionStatus();
      },
    );
  }

  /// method that converts history into a list grouped by date
  List<MapEntry<DateTime, List<FinampHistoryItem>>> getHistoryGroupedDynamically() {
    DateTime byDateGroupingConstructor(FinampHistoryItem element) {
      final now = DateTime.now();
      if (now.year == element.startTime.year &&
          now.month == element.startTime.month &&
          now.day == element.startTime.day &&
          now.hour == element.startTime.hour) {
        // group by minute
        return DateTime(
          element.startTime.year,
          element.startTime.month,
          element.startTime.day,
          element.startTime.hour,
          element.startTime.minute,
        );
      } else if (now.year == element.startTime.year &&
          now.month == element.startTime.month &&
          now.day == element.startTime.day) {
        // group by hour
        return DateTime(element.startTime.year, element.startTime.month, element.startTime.day, element.startTime.hour);
      }
      // group by date
      return DateTime(element.startTime.year, element.startTime.month, element.startTime.day);
    }

    return getHistoryGrouped(byDateGroupingConstructor);
  }

  /// method that converts history into a list grouped by date
  List<MapEntry<DateTime, List<FinampHistoryItem>>> getHistoryGroupedByDate() {
    DateTime byDateGroupingConstructor(FinampHistoryItem element) {
      return DateTime(element.startTime.year, element.startTime.month, element.startTime.day);
    }

    return getHistoryGrouped(byDateGroupingConstructor);
  }

  /// method that converts history into a list grouped by hour
  List<MapEntry<DateTime, List<FinampHistoryItem>>> getHistoryGroupedByHour() {
    DateTime byHourGroupingConstructor(FinampHistoryItem element) {
      return DateTime(element.startTime.year, element.startTime.month, element.startTime.day, element.startTime.hour);
    }

    return getHistoryGrouped(byHourGroupingConstructor);
  }

  /// method that converts history into a list grouped by a custom date constructor controlling the granularity of the grouping
  List<MapEntry<DateTime, List<FinampHistoryItem>>> getHistoryGrouped(
    DateTime Function(FinampHistoryItem) dateTimeConstructor,
  ) {
    final groupedHistory = <MapEntry<DateTime, List<FinampHistoryItem>>>[];

    final groupedHistoryMap = <DateTime, List<FinampHistoryItem>>{};

    for (var element in _history) {
      // ignore "skipped" tracks
      if (
      // not still playing
      element.endTime != null &&
          !(
          // played less than 30 seconds
          (element.playDuration ?? Duration.zero) >= const Duration(seconds: 30) ||
              // played less than 20% of the track duration
              (element.playPercentage ?? 0.0) >= 0.2)) {
        continue;
      }

      final date = dateTimeConstructor(element);

      if (groupedHistoryMap.containsKey(date)) {
        groupedHistoryMap[date]!.add(element);
      } else {
        groupedHistoryMap[date] = [element];
      }
    }

    groupedHistoryMap.forEach((key, value) {
      groupedHistory.add(MapEntry(key, value));
    });

    // sort by minute (most recent first)
    groupedHistory.sort((a, b) => b.key.compareTo(a.key));

    return groupedHistory;
  }

  /// How far short of the end a track can stop and still count as having played through.
  static Duration _playedThroughSlack(Duration duration) {
    const minimumSlack = Duration(seconds: 30);
    final proportionalSlack = duration * 0.1;
    return proportionalSlack > minimumSlack ? proportionalSlack : minimumSlack;
  }

  /// Whether [heard] of a song lasting [total] is a listen to keep while offline, rather than a skip: as much as the
  /// listening log asks, or half of a very short one.
  @visibleForTesting
  static bool countsOffline(Duration heard, Duration? total) => heard >= _neededOffline(total);

  static Duration _neededOffline(Duration? total) =>
      total != null && total > Duration.zero && total < ListeningLogService.minimumListen * 2
      ? total ~/ 2
      : ListeningLogService.minimumListen;

  Future<void> _logOfflineListen(MediaItem item, Duration heard, [DateTime? stoppedAt]) async {
    if (countsOffline(heard, item.duration)) await _offlineListenLogHelper.logOfflineListen(item, stoppedAt);
  }

  void _notePlaying(bool playing) {
    if (playing) {
      _playingSince ??= DateTime.now();
    } else if (_playingSince case final since?) {
      _listened += _scaled(DateTime.now().difference(since));
      _playingSince = null;
    }
  }

  /// [elapsed] of playing at the current speed, in the song's own time: at 2x, a minute plays two of it.
  Duration _scaled(Duration elapsed) => Duration(microseconds: (elapsed.inMicroseconds * _speed).round());

  /// How much of the current track was actually heard.
  Duration get _heard =>
      _listened + (_playingSince == null ? Duration.zero : _scaled(DateTime.now().difference(_playingSince!)));

  /// Including what was heard before going back to the start.
  Duration get _heardInAll => _heardBeforeRewind + _heard;

  void _setAudible(bool audible, double speed, {bool nextTrack = false}) {
    if (nextTrack) {
      _notePlaying(false);
      _speed = speed;
      _audible = audible && speed > 0;
      return;
    }
    if (speed != _speed) {
      // What played so far counts at the speed it played at.
      _notePlaying(false);
      _speed = speed;
    }
    audible = audible && speed > 0;
    final stopped = _audible && !audible;
    _audible = audible;
    _notePlaying(audible);
    if (stopped) _keepListen();
    _scheduleHeard();
  }

  /// Notes the current track as heard (so it can be left out of new queues for a day) as soon as half of it has
  /// played, not once another starts: a new list started meanwhile, or closing the app, would miss it.
  void _scheduleHeard() {
    _scheduleMissed();
    _scheduleKeeping();
    _heardTimer?.cancel();
    final track = _currentTrack;
    final since = _playingSince;
    if (track == null || since == null || _heardRecorded) return;
    final base = track.item.baseItem;
    final total = base.runTimeTicksDuration();
    final listened = _heard;
    if (PlayedRecently.heard(listened, total)) {
      _heardRecorded = true;
      unawaited(PlayedRecently.record(base, played: listened, total: total));
      return;
    }
    final half = total == null || total <= Duration.zero ? PlayedRecently.unknownLength : total ~/ 2;
    final wait = Duration(microseconds: ((half - listened).inMicroseconds / _speed).round());
    _heardTimer = Timer(wait + const Duration(milliseconds: 50), _scheduleHeard);
  }

  /// Keeps the current listen every half minute, and as soon as it counts for Last.fm and ListenBrainz, so it's still
  /// logged when the app is closed before another song starts.
  void _scheduleKeeping() {
    _keepTimer?.cancel();
    final track = _currentTrack;
    if (track == null || _playingSince == null) return;
    var due = _keptListen + ListeningLogService.minimumListen;
    final counts = ScrobbleService.neededOf(track.item.baseItem.runTimeTicksDuration());
    if (counts != null && counts > _keptListen && counts < due && counts >= ListeningLogService.minimumListen) {
      due = counts;
    }
    final left = due - _heardForLog;
    if (left <= Duration.zero) {
      _keepListen();
      return _scheduleKeeping();
    }
    final wait = Duration(microseconds: (left.inMicroseconds / min(_speed, 1)).round());
    _keepTimer = Timer(wait + const Duration(milliseconds: 50), _scheduleKeeping);
  }

  /// As it's logged: at a higher speed no more than the time it took.
  Duration get _heardForLog {
    final heard = _heard, took = DateTime.now().difference(_currentTrack!.startTime);
    return heard < took ? heard : took;
  }

  void _keepListen() {
    final track = _currentTrack;
    final heard = track == null ? Duration.zero : _heardForLog;
    if (track == null || heard <= _keptListen || heard < ListeningLogService.minimumListen) return;
    _keptListen = heard;
    ListeningLogService.keep(track, heard);
  }

  /// Keeps the current listen to send afterwards if the server doesn't have it, as soon as enough was heard: later the
  /// app may be closed.
  void _scheduleMissed() {
    _missedTimer?.cancel();
    final play = _play;
    if (play == null || play.counted || play.kept) return;
    final left = _neededOffline(play.item.item.duration) - _heardInAll;
    if (left <= Duration.zero) {
      play.kept = true;
      if (play.user case final user?) {
        unawaited(
          MissedPlaysService.add(
            MissedPlay(
              user: user,
              item: play.item.baseItem.id.raw,
              name: play.item.item.title,
              started: play.started,
              unsure: play.told != null,
            ),
            told: play.told,
          ),
        );
      }
    } else if (_playingSince != null) {
      final wait = Duration(microseconds: (left.inMicroseconds / _speed).round());
      _missedTimer = Timer(wait + const Duration(milliseconds: 50), _scheduleMissed);
    }
  }

  /// How long to wait for an answer about the previous track before the next one is reported.
  @visibleForTesting
  static Duration stopWithin = const Duration(minutes: 1);

  /// Tells the server that [play] has started, once [before] is done.
  Future<void> _reportStart(
    _Play? play,
    jellyfin_models.PlaybackProgressInfo info, {
    Future<void> Function()? before,
  }) async {
    Future<void> previous() async => await before?.call().timeout(stopWithin, onTimeout: () {});
    if (play != null && (play.told != null || play.kept)) {
      // A second start would count it twice.
      await previous();
      await _jellyfinApiHelper.updatePlaybackProgress(info);
      unawaited(MissedPlaysService.send());
      return;
    }
    // Noted before anything is awaited, so nothing else reports it meanwhile.
    final told = Completer<bool?>();
    play?.told = told.future;
    try {
      await previous();
      MissedPlaysService.starting(info.itemId);
      await _jellyfinApiHelper.reportPlaybackStart(info);
      play?.counted = true;
      told.complete(true);
      unawaited(MissedPlaysService.send());
    } catch (e) {
      final neverArrived = MissedPlaysService.neverArrived(e);
      if (neverArrived) MissedPlaysService.notStarted(info.itemId);
      told.complete(neverArrived ? false : null);
      rethrow;
    }
  }

  /// [sameListen] is for going back to the start of the track, and for the same track in a reloaded queue.
  void updateCurrentTrack(FinampQueueItem? currentTrack, {bool forceNewTrack = false, bool sameListen = false}) {
    if (currentTrack == null ||
        !forceNewTrack &&
            (currentTrack == _currentTrack?.item ||
                currentTrack.item.id == "" ||
                currentTrack.id == _currentTrack?.item.id ||
                !_audioService.playbackState.value.playing)) {
      // current track hasn't changed
      return;
    }

    // The last chance to keep the previous listen.
    if (!sameListen) _scheduleMissed();
    _ended = null;
    // This one still has an end to report.
    if (!sameListen && _lastReportedTrackStopped?.id == currentTrack.id) _lastReportedTrackStopped = null;

    int previousTrackTotalPlayTimeInMilliseconds = 0;
    // if there is a **previous** track
    if (_currentTrack != null) {
      // update end time of previous track
      _currentTrack!.endTime = DateTime.now();
      previousTrackTotalPlayTimeInMilliseconds = _currentTrack!.endTime!
          .difference(_currentTrack!.startTime)
          .inMilliseconds;
      // Never heard, as without a connection: neither a listen nor a song they skipped.
      if (_heard > Duration.zero) ListeningLogService.record(_currentTrack!, heard: _heard);
    }

    if (previousTrackTotalPlayTimeInMilliseconds < 1000) {
      // replace history item with current track
      if (_history.isNotEmpty) {
        _history.removeLast();
      }
    }

    // if there is a **current** track
    _currentTrack = FinampHistoryItem(item: currentTrack, startTime: DateTime.now());
    _heardBeforeRewind = sameListen ? _heardInAll : Duration.zero;
    if (!sameListen || _play == null) _play = _Play(currentTrack);
    _listened = _keptListen = Duration.zero;
    _playingSince = _audible ? DateTime.now() : null;
    _heardRecorded = false;
    _scheduleHeard();
    ListeningSession.begin(_currentTrack!);
    _history.add(_currentTrack!); // current track is always the last item in the history

    _historyStream.add(_history);

    if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
      WindowManager.instance.setTitle(
        "${_currentTrack?.item.item.artist != null ? '${_currentTrack?.item.item.artist} - ' : ''}${_currentTrack!.item.item.title} - Finamp",
      );
    }
  }

  /// Report track changes to the Jellyfin Server if the user is not offline.
  /// If offline, log the track to the offline listen log.
  Future<void> onTrackChanged(
    FinampQueueItem currentItem,
    PlaybackState currentState,
    FinampQueueItem? previousItem,
    PlaybackState? previousState, {
    required Duration heard,
    bool reloaded = false,
  }) async {
    final shouldReportPreviousTrack =
        previousItem != null &&
        previousState != null &&
        // don't submit stop events for idle tracks (at position 0 and not playing)
        (previousState.playing || previousState.updatePosition != Duration.zero);

    if (FinampSettingsHelper.finampSettings.isOffline) {
      // In a reloaded queue it goes on, and is logged once it's over. The last one of a queue was logged at its end.
      if (shouldReportPreviousTrack && !reloaded && _lastReportedTrackStopped?.id != previousItem.id) {
        await _logOfflineListen(previousItem.item, heard);
      }
      return;
    }

    jellyfin_models.PlaybackProgressInfo? previousTrackPlaybackData;
    if (shouldReportPreviousTrack) {
      previousTrackPlaybackData = generatePlaybackProgressInfoFromState(previousItem, previousState);
    }

    // prevent reporting the same track twice if playback hasn't started yet
    if (!currentState.playing) {
      return;
    }

    final newTrackplaybackData = generatePlaybackProgressInfoFromState(
      currentItem,
      currentState,
      atTrackStart: previousItem != null,
    );

    //!!! always submit a "start" **AFTER** a "stop" to that Jellyfin knows there's still something playing
    Future<void> stopPrevious() async {
      if (previousTrackPlaybackData == null) return;
      _playbackHistoryServiceLogger.info(
        "Stopping playback progress for ${previousItem?.item.title} at ${(previousTrackPlaybackData.positionTicks ?? 0) ~/ 10000} ms",
      );
      final playbackStopTime = DateTime.now();
      try {
        _resetPeriodicUpdates(); // delay next periodic update to avoid race conditions with old data
        //!!! allow reporting the same track here so that skipping after looping a single track is reported correctly
        _lastReportedTrackStopped = previousItem?.id == currentItem.id ? null : previousItem;
        await _jellyfinApiHelper.stopPlaybackProgress(previousTrackPlaybackData);
        //TODO also mark the track as played in the user data: https://api.jellyfin.org/openapi/api.html#tag/Playstate/operation/MarkPlayedItem
      } catch (e) {
        _playbackHistoryServiceLogger.warning(e);
        if (previousItem != null) {
          await _logOfflineListen(previousItem.item, heard, playbackStopTime);
        }
      }
    }

    if (newTrackplaybackData != null) {
      try {
        //!!! allow reporting the same track here to ensure loop one reports correctly
        await _reportStart(
          _currentTrack?.item.id == currentItem.id ? _play : null,
          newTrackplaybackData,
          before: () async {
            await stopPrevious();
            _playbackHistoryServiceLogger.info(
              "Starting playback progress for ${currentItem.item.title} at ${(newTrackplaybackData.positionTicks ?? 0) ~/ 10000} ms",
            );
            _resetPeriodicUpdates(); // delay next periodic update to avoid race conditions with old data
          },
        );
      } catch (e) {
        _playbackHistoryServiceLogger.warning(e);
        // don't log start event to offline listen log helper, as only stop events are logged
      }
    } else {
      await stopPrevious();
    }
    await DiscordRpc.updateRPC();
  }

  /// Report track changes to the Jellyfin Server if the user is not offline.
  Future<void> onPlaybackStateChanged(
    FinampQueueItem currentItem,
    PlaybackState currentState,
    PlaybackState? previousState,
  ) async {
    if (FinampSettingsHelper.finampSettings.isOffline) {
      return;
    }

    final playbackData = generatePlaybackProgressInfoFromState(currentItem, currentState);

    if (playbackData != null) {
      if (![AudioProcessingState.completed, AudioProcessingState.idle].contains(currentState.processingState)) {
        _playbackHistoryServiceLogger.info("Updating playback state for ${currentItem.item.title}");
        await _updatePlaybackInfo(playbackData: playbackData);
      } else {
        _playbackHistoryServiceLogger.info("Stopping playback progress for ${currentItem.item.title}");
        final playbackStopTime = DateTime.now();
        final heard = _heardInAll;
        try {
          _resetPeriodicUpdates(); // delay next periodic update to avoid race conditions with old data
          if (_lastReportedTrackStopped?.id != currentItem.id) {
            _lastReportedTrackStopped = currentItem;
            await _jellyfinApiHelper.stopPlaybackProgress(playbackData);
          }
        } catch (e) {
          _playbackHistoryServiceLogger.warning(e);
          await _logOfflineListen(currentItem.item, heard, playbackStopTime);
        }
      }
    }
  }

  /// Generates PlaybackProgressInfo for the supplied item and playback state.
  jellyfin_models.PlaybackProgressInfo? generatePlaybackProgressInfoFromState(
    FinampQueueItem item,
    PlaybackState state, {
    bool atTrackStart = false,
  }) {
    final duration = item.item.duration;
    return generatePlaybackProgressInfo(
      item,
      isPaused: !state.playing,
      // always consider as unmuted
      isMuted: false,
      // a track that has just become current starts at zero, whatever position the state carries
      // otherwise ensure the (extrapolated) position doesn't exceed the duration
      playerPosition: atTrackStart
          ? Duration.zero
          : (duration != null && state.position > duration ? duration : state.position),
      includeNowPlayingQueue:
          FinampSettingsHelper.finampSettings.enablePlayon || FinampSettingsHelper.finampSettings.reportQueueToServer,
    );
  }

  Future<void> reportPlaybackStopped() async {
    final playbackInfo = generateGenericPlaybackProgressInfo();
    if (playbackInfo != null) {
      final playbackStopTime = DateTime.now();
      // Another track can have started by the time the server answers.
      final heard = _heardInAll, stopped = _currentTrack?.item;
      // In a queue that's being reloaded it goes on, and is logged once it's over.
      final goesOn = stopped != null && _queueService.wasReloaded(stopped.id);
      try {
        _resetPeriodicUpdates(); // delay next periodic update to avoid race conditions with old data
        if (_lastReportedTrackStopped?.id != stopped?.id) {
          _lastReportedTrackStopped = stopped;
          if (FinampSettingsHelper.finampSettings.isOffline) {
            if (!goesOn) await _logOfflineListen(stopped!.item, heard);
          } else {
            await _jellyfinApiHelper.stopPlaybackProgress(playbackInfo);
          }
        }
      } catch (e) {
        _playbackHistoryServiceLogger.warning(e);
        if (stopped != null && !goesOn) await _logOfflineListen(stopped.item, heard, playbackStopTime);
      }
      await DiscordRpc.updateRPC();
    }
  }

  Future<void> _updatePlaybackInfo({jellyfin_models.PlaybackProgressInfo? playbackData}) async {
    if (FinampSettingsHelper.finampSettings.isOffline) {
      return;
    }
    final playbackInfo = playbackData ?? generateGenericPlaybackProgressInfo();
    if (playbackInfo != null) {
      try {
        _resetPeriodicUpdates(); // delay next periodic update to avoid race conditions with old data
        final play = _play;
        if (play != null) {
          await _reportStart(play, playbackInfo);
        } else {
          await _jellyfinApiHelper.updatePlaybackProgress(playbackInfo);
          unawaited(MissedPlaysService.send());
        }
      } catch (e) {
        _playbackHistoryServiceLogger.warning(e);
      }
      await DiscordRpc.updateRPC();
    }
  }

  Future<void> _updateQueueInfo() async {
    if (FinampSettingsHelper.finampSettings.isOffline) {
      return;
    }
    final playbackInfo = generateGenericPlaybackProgressInfo(includeNowPlayingQueue: true, force: true);
    if (playbackInfo != null) {
      try {
        await _jellyfinApiHelper.updatePlaybackProgress(playbackInfo);
      } catch (e) {
        _playbackHistoryServiceLogger.warning(e);
      }
    }
  }

  Future<void> _reportPeriodicSessionStatus() async {
    await _updatePlaybackInfo();
  }

  Future<void> reportRestoredSessionStatus() async {
    await _updateQueueInfo();
  }

  Future<void> reportQueueStatus() async {
    await _updateQueueInfo();
  }

  /// Generates PlaybackProgressInfo for the supplied item and player info.
  jellyfin_models.PlaybackProgressInfo? generatePlaybackProgressInfo(
    FinampQueueItem item, {
    required bool isPaused,
    required bool isMuted,
    required Duration playerPosition,
    required bool includeNowPlayingQueue,
  }) {
    try {
      return jellyfin_models.PlaybackProgressInfo(
        itemId: item.baseItem.id,
        playSessionId: item.item.extras?["playSessionId"] as String? ?? "",
        sessionId: _queueService.getQueue().id,
        isPaused: isPaused,
        isMuted: isMuted,
        positionTicks: playerPosition.inMicroseconds * 10,
        playbackStartTimeTicks: _currentTrack != null
            ? _currentTrack!.startTime.millisecondsSinceEpoch * 1000 * 10
            : null,
        volumeLevel: (FinampSettingsHelper.finampSettings.currentVolume * 100).round(),
        repeatMode: _toJellyfinRepeatMode(_queueService.loopMode),
        playMethod: StreamingQuality.transcoded(item) ? "Transcode" : "DirectPlay",
        playbackOrder: _queueService.playbackOrder == FinampPlaybackOrder.shuffled ? "Shuffle" : "Default",
        nowPlayingQueue: getQueueToReport(includeNowPlayingQueue: includeNowPlayingQueue),
        playlistItemId: _queueService.getQueue().source.id,
      );
    } catch (e) {
      _playbackHistoryServiceLogger.warning(e);
      return null;
      // rethrow;
    }
  }

  /// Generates PlaybackProgressInfo from current player info.
  jellyfin_models.PlaybackProgressInfo? generateGenericPlaybackProgressInfo({
    bool includeNowPlayingQueue = false,
    bool force = false,
  }) {
    final currentTrack = _currentTrack?.item ?? _queueService.getCurrentTrack();
    if (currentTrack == null) {
      return null;
    }
    if (!force && (_history.isEmpty || _currentTrack == null)) {
      // This function relies on _history having items
      return null;
    }

    try {
      return jellyfin_models.PlaybackProgressInfo(
        itemId: currentTrack.baseItem.id,
        playSessionId: currentTrack.item.extras?["playSessionId"] as String? ?? "",
        sessionId: _queueService.getQueue().id,
        canSeek: true,
        isPaused: _audioService.paused,
        isMuted: _audioService.volume == 0.0,
        positionTicks: _audioService.playbackPosition.inMicroseconds * 10,
        playbackStartTimeTicks: _currentTrack != null
            ? _currentTrack!.startTime.millisecondsSinceEpoch * 1000 * 10
            : null,
        volumeLevel: (FinampSettingsHelper.finampSettings.currentVolume * 100).round(),
        playMethod: StreamingQuality.transcoded(currentTrack) ? "Transcode" : "DirectPlay",
        playbackOrder: _queueService.playbackOrder == FinampPlaybackOrder.shuffled ? "Shuffle" : "Default",
        repeatMode: _toJellyfinRepeatMode(_queueService.loopMode),
        nowPlayingQueue: getQueueToReport(includeNowPlayingQueue: includeNowPlayingQueue),
        playlistItemId: _queueService.getQueue().source.id,
      );
    } catch (e) {
      _playbackHistoryServiceLogger.warning(e);
      rethrow;
    }
  }

  List<jellyfin_models.QueueItem>? getQueueToReport({bool? includeNowPlayingQueue}) {
    if ((includeNowPlayingQueue ?? false) &&
        (FinampSettingsHelper.finampSettings.enablePlayon || FinampSettingsHelper.finampSettings.reportQueueToServer)) {
      final queue = _queueService
          .peekQueue(next: _maxQueueLengthToReport)
          .map((e) => jellyfin_models.QueueItem(id: e.baseItem.id.raw, playlistItemId: e.type.name))
          .toList();
      return queue;
    } else {
      return null;
    }
  }

  String _toJellyfinRepeatMode(FinampLoopMode loopMode) {
    switch (loopMode) {
      case FinampLoopMode.all:
        return "RepeatAll";
      case FinampLoopMode.one:
        return "RepeatOne";
      case FinampLoopMode.none:
        return "RepeatNone";
    }
  }
}
