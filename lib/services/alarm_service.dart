import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/screens/alarm_ringing_screen.dart';
import 'package:finamp/services/ai_dj_service.dart';
import 'package:finamp/services/downloads_service.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/mood_notes.dart';
import 'package:finamp/services/music_player_background_task.dart';
import 'package:finamp/services/queue_service.dart';
import 'package:finamp/services/self_repair.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:get_it/get_it.dart';
import 'package:logging/logging.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// What the alarm wakes the user up to.
enum AlarmSource { favorites, shuffleAll, playlist, aiDj }

/// When the alarm rings. [days] is a bit mask with Monday as bit 0; 0 rings once.
typedef AlarmTime = ({bool enabled, int hour, int minute, int days});

typedef AlarmMusic = ({AlarmSource source, String? playlistId, String? playlistName, String aiPrompt, int fadeMinutes});

/// Wakes the user with music that fades in. The time is scheduled natively (see MusicAlarm.kt); when it rings,
/// Android opens finamp://alarm and [ring] starts the music.
class AlarmService {
  AlarmService._();

  static final _logger = Logger("AlarmService");
  static const _channel = MethodChannel("com.unicornsonlsd.finamp/alarm");
  static const _sourceKey = "alarmSource";
  static const _playlistIdKey = "alarmPlaylistId";
  static const _playlistNameKey = "alarmPlaylistName";
  static const _promptKey = "alarmAiPrompt";
  static const _fadeKey = "alarmFadeMinutes";
  static const snoozeMinutes = 10;

  static Timer? _fadeTimer;

  static bool get supported => Platform.isAndroid;

  static Future<AlarmTime> loadTime() async {
    final map = await _channel.invokeMapMethod<String, dynamic>("get") ?? {};
    return (
      enabled: map["enabled"] as bool? ?? false,
      hour: map["hour"] as int? ?? 7,
      minute: map["minute"] as int? ?? 0,
      days: map["days"] as int? ?? 0,
    );
  }

  /// Saves and schedules the alarm. Returns when it rings next, or null when it's off.
  static Future<DateTime?> saveTime(AlarmTime time) async {
    final next = await _channel.invokeMethod<int>("save", {
      "enabled": time.enabled,
      "hour": time.hour,
      "minute": time.minute,
      "days": time.days,
    });
    return next == null ? null : DateTime.fromMillisecondsSinceEpoch(next);
  }

  static Future<AlarmMusic> loadMusic() async {
    final prefs = SharedPreferencesAsync();
    final source = await prefs.getString(_sourceKey);
    return (
      source: AlarmSource.values.where((value) => value.name == source).firstOrNull ?? AlarmSource.favorites,
      playlistId: await prefs.getString(_playlistIdKey),
      playlistName: await prefs.getString(_playlistNameKey),
      aiPrompt: await prefs.getString(_promptKey) ?? "",
      fadeMinutes: await prefs.getInt(_fadeKey) ?? 5,
    );
  }

  static Future<void> saveMusic(AlarmMusic music) async {
    final prefs = SharedPreferencesAsync();
    await prefs.setString(_sourceKey, music.source.name);
    if (music.playlistId == null) {
      await prefs.remove(_playlistIdKey);
      await prefs.remove(_playlistNameKey);
    } else {
      await prefs.setString(_playlistIdKey, music.playlistId!);
      await prefs.setString(_playlistNameKey, music.playlistName ?? "");
    }
    await prefs.setString(_promptKey, music.aiPrompt);
    await prefs.setInt(_fadeKey, music.fadeMinutes);
  }

  /// Whether Android lets the alarm open the app over the lock screen (Android 14 asks the user).
  static Future<bool> canUseFullScreenIntent() async =>
      await _channel.invokeMethod<bool>("canUseFullScreenIntent") ?? true;

  static Future<void> openFullScreenIntentSettings() => _channel.invokeMethod("openFullScreenIntentSettings");

  /// Volume during the fade: slow at first, since hearing is logarithmic.
  static double fadeCurve(double progress) {
    final clamped = progress.clamp(0.0, 1.0);
    return 0.03 + 0.97 * clamped * clamped;
  }

  /// The alarm that rang last.
  static _Ringing? _ringing;

  /// How long the server gets before the downloads are played instead. An AI needs a while to think.
  static Duration _patience(AlarmMusic music) =>
      music.source == AlarmSource.aiDj ? const Duration(minutes: 1) : const Duration(seconds: 15);

  static bool _sounds(PlaybackState state) => state.playing && state.processingState == AudioProcessingState.ready;

  /// Shows the alarm screen and starts the music, fading in.
  static Future<void> ring(NavigatorState navigator) async {
    _logger.info("Alarm ringing");
    unawaited(navigator.pushNamed(AlarmRingingScreen.routeName));
    await wake();
  }

  /// Starts the music, fading in. Without a connection that's what is downloaded, and if there's nothing to hear at all,
  /// the phone's own alarm sound.
  @visibleForTesting
  static Future<void> wake() async {
    _ringing?.over = true;
    final ringing = _ringing = _Ringing();
    final player = GetIt.instance<MusicPlayerBackgroundTask>();
    final music = await loadMusic();
    if (ringing.over) return;
    _snoozeChanges.add(null);
    await player.setAlarmVolume(music.fadeMinutes > 0 && !ringing.awake ? fadeCurve(0) : 1.0);
    // Whatever happens below: music that was found can still not play.
    ringing.silent = Timer(_patience(music) + const Duration(seconds: 15), () => unawaited(_playSound(ringing)));
    final started = await _startAnything(music, ringing);
    if (ringing.over) return;
    if (started) {
      // It was heard: if it pauses now, that's the listener or a call.
      ringing.silent?.cancel();
    } else {
      await _playSound(ringing);
    }
    if (!ringing.over && !ringing.awake) _startFade(music.fadeMinutes);
  }

  /// Whether any music plays (or it isn't needed any more).
  static Future<bool> _startAnything(AlarmMusic music, _Ringing ringing) async {
    // What was started can still fail to load.
    Future<void> heard(Future<void> Function(AlarmMusic, _Ringing) start, Duration limit) => () async {
      await start(music, ringing);
      if (ringing.over) return;
      await GetIt.instance<MusicPlayerBackgroundTask>().playbackState.firstWhere(_sounds);
    }().timeout(limit);
    var unreachable = FinampSettingsHelper.finampSettings.isOffline;
    if (!unreachable) {
      try {
        await heard(_startMusic, _patience(music));
        return true;
      } catch (e) {
        _logger.warning("Couldn't start the alarm music", e);
        unreachable = SelfRepair.canPass(e);
      }
    }
    final others = [_startDownloads, _resumeLastQueue];
    for (final start in unreachable ? others : others.reversed) {
      if (ringing.over || ringing.awake) return true;
      try {
        await heard(start, const Duration(seconds: 15));
        return true;
      } catch (e) {
        _logger.warning("Couldn't wake up to anything else either", e);
      }
    }
    return ringing.over;
  }

  static Future<void> _play(
    List<BaseItemDto>? tracks,
    _Ringing ringing, {
    required int attempt,
    bool shuffle = true,
  }) async {
    if (tracks == null || tracks.isEmpty) throw Exception("No tracks for the alarm");
    if (!_wanted(ringing, attempt)) return;
    await GetIt.instance<QueueService>().startPlayback(
      items: tracks,
      source: QueueItemSource.rawId(
        type: QueueItemSourceType.unknown,
        name: const QueueItemSourceName(type: QueueItemSourceNameType.preTranslated, pretranslatedName: "Alarm"),
        id: _sourceId,
      ),
      order: shuffle ? FinampPlaybackOrder.shuffled : FinampPlaybackOrder.linear,
    );
    await _pauseIfOver(ringing);
  }

  static const _sourceId = "alarm";

  /// Whether music that's ready may still start: not after the alarm was stopped, something else was started because it
  /// took too long, or the listener got up and plays something.
  static bool _wanted(_Ringing ringing, int attempt) =>
      !ringing.over &&
      ringing.attempt == attempt &&
      !(ringing.awake && _sounds(GetIt.instance<MusicPlayerBackgroundTask>().playbackState.value));

  /// Stopped while its music was being started, unless something else was put on since.
  static Future<void> _pauseIfOver(_Ringing ringing) async {
    if (!ringing.over || !identical(_ringing, ringing)) return;
    final source = GetIt.instance<QueueService>().getQueue().source;
    if (source.id == _sourceId || source.id == MoodNotes.aiDjSourceId) {
      await GetIt.instance<MusicPlayerBackgroundTask>().pause();
    }
  }

  static Future<void> _startDownloads(AlarmMusic music, _Ringing ringing) async {
    final attempt = ++ringing.attempt;
    final downloads = GetIt.instance<DownloadsService>();
    if (music.source == AlarmSource.playlist && music.playlistId != null) {
      final playlist = (await downloads.getCollectionInfo(id: BaseItemId(music.playlistId!)))?.baseItem;
      final tracks = playlist == null ? null : await downloads.getCollectionTracks(playlist, playable: true);
      if (tracks != null && tracks.isNotEmpty) return _play(tracks, ringing, attempt: attempt, shuffle: false);
    }
    var stubs = music.source == AlarmSource.favorites ? await downloads.getAllTracks(onlyFavorites: true) : null;
    if (stubs == null || stubs.isEmpty) stubs = await downloads.getAllTracks();
    final tracks = stubs.map((stub) => stub.baseItem).nonNulls.toList()..shuffle();
    await _play(tracks.take(100).toList(), ringing, attempt: attempt);
  }

  static Future<void> _resumeLastQueue(AlarmMusic music, _Ringing ringing) async {
    ringing.attempt++;
    final player = GetIt.instance<MusicPlayerBackgroundTask>();
    // Playing lasts until it stops, so that isn't waited for.
    unawaited(player.play().catchError((Object e) => _logger.warning("Couldn't resume the last queue", e)));
  }

  /// The phone's own alarm sound, until there's music or the alarm is dealt with.
  static Future<void> _playSound(_Ringing ringing) async {
    ringing.silent?.cancel();
    final player = GetIt.instance<MusicPlayerBackgroundTask>();
    if (ringing.over || ringing.awake || ringing.music != null || _sounds(player.playbackState.value)) return;
    _logger.warning("No music for the alarm, playing the phone's own alarm sound");
    ringing.music = player.playbackState.where(_sounds).listen((_) => unawaited(_channel.invokeMethod("stopSound")));
    await _channel.invokeMethod("playSound");
  }

  static Future<void> _startMusic(AlarmMusic music, _Ringing ringing) async {
    final attempt = ++ringing.attempt;
    final api = GetIt.instance<JellyfinApiHelper>();
    final library = GetIt.instance<FinampUserHelper>().currentUser?.currentView;
    Future<void> play(List<BaseItemDto>? tracks, {bool shuffle = true}) =>
        _play(tracks, ringing, attempt: attempt, shuffle: shuffle);

    switch (music.source) {
      case AlarmSource.favorites:
        await play(
          await api.getItems(
            parentItem: library,
            includeItemTypes: BaseItemDtoType.track.jellyfinName,
            filters: "IsFavorite",
            sortBy: "Random",
            recursive: true,
            limit: 100,
          ),
        );
      case AlarmSource.shuffleAll:
        await play(
          await api.getItems(
            parentItem: library,
            includeItemTypes: BaseItemDtoType.track.jellyfinName,
            sortBy: "Random",
            recursive: true,
            limit: 100,
          ),
        );
      case AlarmSource.playlist when music.playlistId != null:
        final playlist = await api.getItemById(BaseItemId(music.playlistId!));
        await play(await api.getItems(parentItem: playlist), shuffle: false);
      case AlarmSource.aiDj when music.aiPrompt.trim().isNotEmpty:
        var started = false;
        await AiDjService.playMix(music.aiPrompt, trackCount: 20, wanted: () => started = _wanted(ringing, attempt));
        // Otherwise a mix that plays is one the listener asked for.
        if (started) await _pauseIfOver(ringing);
      case AlarmSource.playlist || AlarmSource.aiDj:
        throw Exception("The alarm has no playlist or Ai DJ request set");
    }
  }

  static void _startFade(int minutes) {
    _fadeTimer?.cancel();
    if (minutes <= 0) return;
    final player = GetIt.instance<MusicPlayerBackgroundTask>();
    final started = DateTime.now();
    final length = Duration(minutes: minutes);
    _fadeTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      final progress = DateTime.now().difference(started).inMilliseconds / length.inMilliseconds;
      unawaited(player.setAlarmVolume(fadeCurve(progress)));
      if (progress >= 1) timer.cancel();
    });
  }

  static Future<void> _finish() async {
    _fadeTimer?.cancel();
    _ringing?.silent?.cancel();
    unawaited(_ringing?.music?.cancel());
    await GetIt.instance<MusicPlayerBackgroundTask>().setAlarmVolume(1.0);
    await _channel.invokeMethod("finish");
  }

  /// "I'm up": keeps the music playing at full volume.
  static Future<void> wakeUp() {
    _ringing?.awake = true;
    return _finish();
  }

  static Future<void> stop() async {
    _ringing?.over = true;
    await GetIt.instance<MusicPlayerBackgroundTask>().pause();
    await _finish();
  }

  /// Pauses and rings again in [snoozeMinutes]. Returns when.
  static Future<DateTime> snooze() async {
    _ringing?.over = true;
    await GetIt.instance<MusicPlayerBackgroundTask>().pause();
    await _finish();
    final time = await _channel.invokeMethod<int>("snooze", {"minutes": snoozeMinutes});
    _snoozeChanges.add(null);
    return DateTime.fromMillisecondsSinceEpoch(time!);
  }

  static final _snoozeChanges = StreamController<void>.broadcast();

  /// When the alarm was snoozed, or rings (again).
  static Stream<void> get snoozeChanges => _snoozeChanges.stream;

  /// When a snoozed alarm rings again, or null when none is.
  static Future<DateTime?> snoozedUntil() async {
    final time = await _channel.invokeMethod<int>("snoozedUntil");
    return time == null ? null : DateTime.fromMillisecondsSinceEpoch(time);
  }

  static Future<void> cancelSnooze() => _channel.invokeMethod("cancelSnooze");
}

/// One time the alarm rings.
class _Ringing {
  /// Stopped or snoozed: nothing may start any more.
  bool over = false;

  /// The user is up: the music may still start, but no alarm sound.
  bool awake = false;

  /// Which way to start music is being tried. An earlier one that's answered late doesn't count.
  int attempt = 0;

  /// Rings the phone's alarm sound if nothing is heard by then.
  Timer? silent;

  /// Set while the phone's alarm sound plays, to stop it once there's music.
  StreamSubscription<PlaybackState>? music;
}
