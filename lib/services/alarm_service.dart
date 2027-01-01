import 'dart:async';
import 'dart:convert';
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

typedef AlarmMusic = ({AlarmSource source, String? playlistId, String? playlistName, String aiPrompt, int fadeMinutes});

/// One alarm. [days] is a bit mask with Monday as bit 0; 0 rings once.
@immutable
class Alarm {
  const Alarm({
    this.id = 0,
    this.enabled = false,
    this.hour = 7,
    this.minute = 0,
    this.days = 0,
    this.skipDay = 0,
    this.music,
  });

  factory Alarm.fromJson(Map<String, dynamic> json) {
    final music = json["music"] as Map<String, dynamic>?;
    return Alarm(
      id: json["id"] as int? ?? 1,
      enabled: json["enabled"] as bool? ?? false,
      hour: json["hour"] as int? ?? 7,
      minute: json["minute"] as int? ?? 0,
      days: json["days"] as int? ?? 0,
      skipDay: json["skipDay"] as int? ?? 0,
      music: music == null
          ? null
          : (
              source: AlarmSource.values.asNameMap()[music["source"]] ?? AlarmSource.favorites,
              playlistId: music["playlistId"] as String?,
              playlistName: music["playlistName"] as String?,
              aiPrompt: music["aiPrompt"] as String? ?? "",
              fadeMinutes: music["fadeMinutes"] as int? ?? 5,
            ),
    );
  }

  /// 0 for one that hasn't been saved yet.
  final int id;
  final bool enabled;
  final int hour;
  final int minute;
  final int days;

  /// The day it doesn't ring, like 20270131.
  final int skipDay;

  /// Null for the one alarm there was before 1.6.115, until it's changed.
  final AlarmMusic? music;

  // Another time or other days start afresh, without a day to skip.
  Alarm copyWith({bool? enabled, int? hour, int? minute, int? days, int? skipDay, AlarmMusic? music}) => Alarm(
    id: id,
    enabled: enabled ?? this.enabled,
    hour: hour ?? this.hour,
    minute: minute ?? this.minute,
    days: days ?? this.days,
    skipDay: skipDay ?? (enabled == null && hour == null && minute == null && days == null ? this.skipDay : 0),
    music: music ?? this.music,
  );

  Alarm skipping(DateTime day) => copyWith(skipDay: day.year * 10000 + day.month * 100 + day.day);

  Map<String, dynamic> toJson() => {
    "id": id,
    "enabled": enabled,
    "hour": hour,
    "minute": minute,
    "days": days,
    "skipDay": skipDay,
    if (music case final music?)
      "music": {
        "source": music.source.name,
        "playlistId": ?music.playlistId,
        "playlistName": ?music.playlistName,
        "aiPrompt": music.aiPrompt,
        "fadeMinutes": music.fadeMinutes,
      },
  };
}

/// All alarms, as Android keeps them (see MusicAlarm.kt).
class AlarmState {
  AlarmState(Map<String, dynamic> map)
    : alarms = [
        for (final alarm in jsonDecode(map["alarms"] as String? ?? "[]") as List<dynamic>)
          Alarm.fromJson(alarm as Map<String, dynamic>),
      ],
      snoozeMinutes = map["snoozeMinutes"] as int? ?? 10,
      volume = map["volume"] as int? ?? 50,
      snoozes = {for (final MapEntry(:key, :value) in _times(map["snoozes"]).entries) key: ?value},
      _next = _times(map["next"]),
      _skipped = _times(map["skipped"]);

  final List<Alarm> alarms;
  final int snoozeMinutes;

  /// How loud the phone's media volume is set when an alarm rings, in percent.
  final int volume;

  /// When each snoozed alarm rings again, by its id.
  final Map<int, DateTime> snoozes;
  final Map<int, DateTime?> _next;
  final Map<int, DateTime?> _skipped;

  /// When an alarm rings next, or null when it's off.
  DateTime? next(Alarm alarm) => _next[alarm.id];

  /// When it would have, if that wasn't skipped.
  DateTime? skipped(Alarm alarm) => _skipped[alarm.id];

  static DateTime? _time(Object? time) => time == null ? null : DateTime.fromMillisecondsSinceEpoch(time as int);

  static Map<int, DateTime?> _times(Object? times) => {
    for (final MapEntry(:key, :value) in (times as Map<Object?, Object?>? ?? {}).entries) key! as int: _time(value),
  };
}

/// Wakes the user with music that fades in. The alarms are kept and scheduled natively (see MusicAlarm.kt); when one
/// rings, Android opens finamp://alarm and [ring] starts the music. Until that's heard, MusicAlarmService.kt sees to it
/// that the phone's own alarm sound plays if it takes too long.
class AlarmService {
  AlarmService._();

  static final _logger = Logger("AlarmService");
  static const _channel = MethodChannel("com.unicornsonlsd.finamp/alarm");
  static const _sourceKey = "alarmSource";
  static const _playlistIdKey = "alarmPlaylistId";
  static const _playlistNameKey = "alarmPlaylistName";
  static const _promptKey = "alarmAiPrompt";
  static const _fadeKey = "alarmFadeMinutes";

  static Timer? _fadeTimer;

  static bool get supported => Platform.isAndroid;

  static Future<AlarmState> _state(String method, [Object? argument]) async =>
      AlarmState(await _channel.invokeMapMethod<String, dynamic>(method, argument) ?? {});

  static Future<AlarmState> load() => _state("load");

  /// Saves one alarm and schedules it. A new one is added as the last.
  static Future<AlarmState> save(Alarm alarm, {bool wasEnabled = false}) async =>
      _keepForOlder(await _state("save", {"alarm": jsonEncode(alarm), "wasEnabled": wasEnabled}));

  static Future<AlarmState> delete(int id) async => _keepForOlder(await _state("delete", id));

  static Future<void>? _changing;

  /// Changes alarm [id] as it is now: Android turns a one-time alarm off once it has rung, whatever a page still shows.
  static Future<AlarmState> change(int id, Alarm Function(Alarm alarm) change) async {
    final before = _changing;
    final done = Completer<void>();
    _changing = done.future;
    try {
      // One after the other, or the second wouldn't know of the first.
      if (before != null) await before;
      final state = await load();
      final alarm = state.alarms.where((alarm) => alarm.id == id).firstOrNull;
      return alarm == null ? state : await save(change(alarm), wasEnabled: alarm.enabled);
    } finally {
      done.complete();
      if (identical(_changing, done.future)) _changing = null;
    }
  }

  /// Versions before 1.6.115 know one alarm, whose music is among the app's preferences. A backup has both.
  static Future<AlarmState> _keepForOlder(AlarmState state) async {
    final music = state.alarms.firstOrNull?.music;
    if (music == null) return state;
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
    return state;
  }

  static Future<void> saveOptions({int? snoozeMinutes, int? volume}) =>
      _channel.invokeMethod("saveOptions", {"snoozeMinutes": snoozeMinutes, "volume": volume});

  /// What [alarm] plays.
  static Future<AlarmMusic> musicOf(Alarm? alarm) async => alarm?.music ?? await _firstMusic();

  /// What the one alarm there was before 1.6.115 plays, or what a new one starts with.
  static Future<AlarmMusic> _firstMusic() async {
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

  /// The time of the alarm that rang last, as Android set it.
  static int? _rangAt;

  /// Shows the alarm screen and starts the music of alarm [id], fading in. Android can open the app more than once for
  /// the same alarm, which has the same [at].
  static Future<void> ring(NavigatorState navigator, {int? id, int? at}) async {
    if (at != null && at == _rangAt) return;
    _rangAt = at;
    _logger.info("Alarm ringing");
    // The screen of one that wasn't answered.
    _dealtWith.add(null);
    unawaited(navigator.pushNamed(AlarmRingingScreen.routeName));
    await wake(id: id, at: at);
  }

  /// Starts the music, fading in. Without a connection that's what is downloaded, and if there's nothing to hear at all,
  /// the phone's own alarm sound.
  @visibleForTesting
  static Future<void> wake({int? id, int? at}) async {
    _fadeTimer?.cancel();
    _ringing?.over = true;
    _ringing?.end();
    final ringing = _ringing = _Ringing(id ?? 1, at);
    _channel.setMethodCallHandler(_onCall);
    final state = await load().onError((e, trace) {
      _logger.severe("Couldn't read the alarms", e, trace);
      return AlarmState({});
    });
    final alarm = state.alarms.where((alarm) => alarm.id == id).firstOrNull ?? state.alarms.firstOrNull;
    ringing.id = alarm?.id ?? 1;
    final player = GetIt.instance<MusicPlayerBackgroundTask>();
    final music = await musicOf(alarm);
    if (ringing.over) return;
    _changes.add(null);
    await player.setAlarmVolume(music.fadeMinutes > 0 && !ringing.awake ? fadeCurve(0) : 1.0);
    // Only now, or what played before would be loud for a moment.
    await _channel
        .invokeMethod<void>("waking", {"at": at, "slow": music.source == AlarmSource.aiDj})
        .onError((e, trace) => _logger.warning("Couldn't set the volume", e, trace));
    if (ringing.over) return;
    // Whatever happens below: music that was found can still not play.
    ringing.silent = Timer(_patience(music) + const Duration(seconds: 15), () => unawaited(_playSound(ringing)));
    final started = await _startAnything(music, ringing);
    if (ringing.over) return;
    if (started) {
      // It was heard: if it pauses now, that's the listener or a call.
      ringing.silent?.cancel();
      await _channel.invokeMethod("heard", {"at": at});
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
    ringing.music = player.playbackState
        .where(_sounds)
        .listen((_) => unawaited(_channel.invokeMethod("heard", {"at": ringing.at})));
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

  /// [ringing] is heard or dealt with. Another one may ring by now, which goes on.
  static Future<void> _finish(_Ringing? ringing, {bool awake = false}) async {
    ringing?.end();
    // The volume is the other one's by now.
    if (!identical(ringing, _ringing)) return;
    _fadeTimer?.cancel();
    // Android puts the phone's volume back first, unless the music goes on.
    await _channel.invokeMethod("finish", {"at": ringing?.at, "awake": awake});
    if (identical(ringing, _ringing)) await GetIt.instance<MusicPlayerBackgroundTask>().setAlarmVolume(1.0);
  }

  /// "I'm up": keeps the music playing at full volume.
  static Future<void> wakeUp() {
    _ringing?.awake = true;
    return _finish(_ringing, awake: true);
  }

  static Future<void> stop() async {
    final ringing = _ringing;
    ringing?.over = true;
    await GetIt.instance<MusicPlayerBackgroundTask>().pause();
    await _finish(ringing);
  }

  /// Pauses and rings again after the snooze time. Returns when.
  static Future<DateTime> snooze() async {
    final ringing = _ringing;
    ringing?.over = true;
    // First: whatever goes wrong with the rest, it has to ring again.
    final time = await _channel.invokeMethod<int>("snooze", ringing?.id ?? 1);
    await GetIt.instance<MusicPlayerBackgroundTask>().pause();
    await _finish(ringing);
    _changes.add(null);
    return DateTime.fromMillisecondsSinceEpoch(time!);
  }

  static Future<void> _onCall(MethodCall call) async {
    _changes.add(null);
    final ringing = _ringing;
    // Flutter keeps a call from before this was listening, so it can be about an earlier one.
    if (call.method != "handled" || ringing == null || ringing.at != call.arguments) return;
    if (ringing.over || ringing.awake) return;
    ringing.over = true;
    _dealtWith.add(null);
    await GetIt.instance<MusicPlayerBackgroundTask>().pause();
    await _finish(ringing);
  }

  static final _changes = StreamController<void>.broadcast();

  /// When an alarm rings, or was snoozed or stopped.
  static Stream<void> get changes {
    _channel.setMethodCallHandler(_onCall);
    return _changes.stream;
  }

  static final _dealtWith = StreamController<void>.broadcast();

  /// When the alarm was stopped or snoozed from its notification, or rings again: its screen can go.
  static Stream<void> get dealtWith => _dealtWith.stream;

  static Future<void> cancelSnooze(int id) => _channel.invokeMethod("cancelSnooze", id);
}

/// One time the alarm rings.
class _Ringing {
  _Ringing(this.id, this.at);

  /// Which alarm.
  int id;

  /// The time Android rang it for, or null when it's only tried out.
  final int? at;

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

  void end() {
    silent?.cancel();
    unawaited(music?.cancel());
  }
}
