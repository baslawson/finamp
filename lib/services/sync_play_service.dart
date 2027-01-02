import 'dart:async';
import 'dart:convert';

import 'package:collection/collection.dart';

import 'package:finamp/components/global_snackbar.dart';
import 'package:finamp/extensions/localizations.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/music_player_background_task.dart';
import 'package:finamp/services/queue_service.dart';
import 'package:flutter/foundation.dart';
import 'package:get_it/get_it.dart';
import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';
import 'package:rxdart/rxdart.dart';

/// A SyncPlay group on the server.
typedef SyncPlayGroup = ({String id, String name, List<String> participants, String state});

/// The server refused a SyncPlay request.
class SyncPlayException implements Exception {
  const SyncPlayException(this.path, this.statusCode);
  final String path;
  final int statusCode;

  /// What the server answers to anything for a group from someone who isn't in one.
  bool get notInGroup => statusCode == 403;

  @override
  String toString() => "SyncPlay request $path failed ($statusCode)";
}

/// Listen together with other Jellyfin clients using SyncPlay.
///
/// Group changes and playback commands arrive over the PlayOn websocket, which forwards them to [handleMessage].
/// Playback commands carry a server timestamp, so every client starts and pauses at the same moment.
class SyncPlayService {
  SyncPlayService._();

  static final _logger = Logger("SyncPlayService");

  /// The group this device is in, or null.
  static final group = BehaviorSubject<SyncPlayGroup?>.seeded(null);

  /// Short status messages about the group, like people joining.
  static final events = PublishSubject<String>();

  /// Server clock minus device clock.
  static Duration _clockOffset = Duration.zero;

  /// How long a request to the server takes, there and back.
  static Duration _roundTrip = const Duration(milliseconds: 500);

  /// The server's playlist entry ids, in queue order, for next/previous commands.
  static List<String> _playlistItemIds = [];
  static int _playingIndex = 0;
  static bool _groupIsPlaying = false;

  /// Whether the group starts at the first song again after the last.
  static bool _groupRepeats = false;
  static Timer? _scheduledCommand;

  /// The group's queue as it plays here.
  static const _queueId = "syncPlay";
  static StreamSubscription<void>? _songs;

  /// Whether the group's queue or song is being taken over, so a change of song here is no news for the group.
  static bool _followingGroup = false;

  /// The playlist entry the group was told has ended here and where this device went on, so it's told once.
  static (String, int)? _ended;

  /// How long the next song has to have been on before the group is told: a skip of the group's own is done by then.
  @visibleForTesting
  static Duration settle = const Duration(milliseconds: 250);

  /// How long to wait before telling the group again when that failed; longer each time.
  @visibleForTesting
  static Duration tellAgain = const Duration(seconds: 2);

  /// How long a request may go without an answer. Finding out the server's clock is less important.
  static const _answerWait = Duration(seconds: 15), _clockWait = Duration(seconds: 5);

  static MusicPlayerBackgroundTask get _player => GetIt.instance<MusicPlayerBackgroundTask>();

  static Future<dynamic> _request(String method, String path, [Map<String, dynamic>? body]) async {
    final userHelper = GetIt.instance<FinampUserHelper>();
    final uri = Uri.parse("${userHelper.currentUser!.baseURL}$path");
    final headers = {"Authorization": userHelper.authorizationHeader, "Content-Type": "application/json"};
    final request = method == "GET"
        ? http.get(uri, headers: headers)
        : http.post(uri, headers: headers, body: jsonEncode(body ?? {}));
    final response = await request.timeout(_answerWait);
    if (response.statusCode >= 300) {
      throw SyncPlayException(path, response.statusCode);
    }
    return response.body.isEmpty ? null : jsonDecode(utf8.decode(response.bodyBytes));
  }

  static SyncPlayGroup _parseGroup(Map<String, dynamic> json) => (
    id: json["GroupId"] as String,
    name: json["GroupName"] as String? ?? "",
    participants: (json["Participants"] as List?)?.cast<String>() ?? const [],
    state: json["State"] as String? ?? "Idle",
  );

  /// A request for the group this device is in. When it turns out to be in none, the one shown is gone.
  static Future<dynamic> _groupRequest(String path, [Map<String, dynamic>? body]) async {
    try {
      return await _request("POST", path, body);
    } on SyncPlayException catch (e) {
      if (e.notInGroup) _leftGroup();
      rethrow;
    }
  }

  /// Groups this user can join.
  static Future<List<SyncPlayGroup>> listGroups() async {
    final groups = await _request("GET", "/SyncPlay/List") as List;
    return [for (final json in groups.cast<Map<String, dynamic>>()) _parseGroup(json)];
  }

  static Future<void> createGroup(String name) async {
    await _syncClock();
    await _request("POST", "/SyncPlay/New", {"GroupName": name});
  }

  static Future<void> joinGroup(String groupId) async {
    await _syncClock();
    await _request("POST", "/SyncPlay/Join", {"GroupId": groupId});
  }

  static Future<void> leaveGroup() async {
    try {
      await _groupRequest("/SyncPlay/Leave");
    } on SyncPlayException catch (e) {
      // Out of it already: the server lets go of devices it hasn't heard from for a while.
      if (!e.notInGroup) rethrow;
    } catch (_) {
      // In offline mode the connection the group needs is closed, so the server lets go of this device by itself.
      if (!FinampSettingsHelper.finampSettings.isOffline) rethrow;
    }
    _leftGroup();
  }

  /// After the connection was lost: the server may have let go of this device, or been restarted without the group.
  static Future<void> checkMembership() async {
    if (group.value == null) return;
    try {
      // Every member may send this. To others the server answers that they're in no group, one way or another.
      await _groupRequest("/SyncPlay/Ping", {"Ping": _roundTrip.inMilliseconds});
    } catch (e) {
      _logger.info("Checked whether this device is still in the group: $e");
    }
  }

  /// Makes the group play this device's current queue from the current track and position.
  static Future<void> shareCurrentQueue() async {
    final queue = GetIt.instance<QueueService>().getQueue();
    final tracks = [
      ...queue.previousTracks,
      if (queue.currentTrack != null) queue.currentTrack!,
      ...queue.nextUp,
      ...queue.queue,
    ];
    if (tracks.isEmpty) return;
    await _groupRequest("/SyncPlay/SetNewQueue", {
      "PlayingQueue": [for (final track in tracks) track.baseItemId.raw],
      "PlayingItemPosition": queue.previousTracks.length,
      "StartPositionTicks": _player.playbackPosition.inMicroseconds * 10,
    });
  }

  static Future<void> togglePlayback() => _groupRequest(_groupIsPlaying ? "/SyncPlay/Pause" : "/SyncPlay/Unpause");

  static Future<void> next() => _groupRequest("/SyncPlay/NextItem", {"PlaylistItemId": _currentPlaylistItemId});

  static Future<void> previous() => _groupRequest("/SyncPlay/PreviousItem", {"PlaylistItemId": _currentPlaylistItemId});

  static final _localKey = Object();

  /// Runs [action] for this device alone: what the group asks for, and what the app does by itself. Any other play,
  /// pause, seek or previous is the listener's own, and goes to the group.
  static T locally<T>(T Function() action) => runZoned(action, zoneValues: {_localKey: true});

  /// Whether the listener's own play, pause, seek and previous go to the group now: while its queue plays here.
  static bool get steersGroup =>
      group.value != null &&
      Zone.current[_localKey] != true &&
      !_followingGroup &&
      !FinampSettingsHelper.finampSettings.isOffline &&
      GetIt.instance.isRegistered<QueueService>() &&
      GetIt.instance<QueueService>().getQueue().source.id == _queueId;

  /// How long the listener waits for the group before it happens on this device alone.
  @visibleForTesting
  static Duration groupWait = const Duration(seconds: 5);

  /// Goes up with each request of the listener's and each command of the group's: one that fails late is no longer to
  /// be made up for here then.
  static int _asked = 0;
  static Future<void> _asking = Future.value();

  /// The group's commands and changes, which come over a connection of their own.
  static final _answers = StreamController<void>.broadcast(sync: true);
  static void _answered() {
    _asked++;
    _answers.add(null);
  }

  /// Asks the group for what the listener does here. When that fails it says so, and does [alone] on this device; also
  /// when the group is told but nothing comes of it, as without the connection its commands come over.
  static Future<void> _ask(Future<dynamic> Function() request, [Future<void> Function()? alone]) async {
    final asked = ++_asked;
    final id = group.value?.id, queueId = _queueId;
    // The listener may have started something else here since.
    bool still() => asked == _asked && GetIt.instance<QueueService>().getQueue().source.id == queueId;
    // One at a time: a pause and a play sent together could arrive the other way round.
    var left = false;
    final told = _asking.then((_) async {
      left = group.value?.id != id;
      if (left) return false;
      try {
        await request().timeout(groupWait);
        return true;
      } catch (e) {
        _logger.warning("Couldn't pass it on to the group", e);
        return false;
      }
    });
    _asking = told;
    if (await told) {
      if (alone == null || !still()) return;
      await _answers.stream.first.timeout(groupWait, onTimeout: () {});
    }
    if (!still()) return;
    // Nothing to say after leaving: it's only here then anyway.
    if (!left) GlobalSnackbar.message((context) => context.l10n.listenTogetherOnlyHere);
    if (alone != null) await locally(alone);
  }

  static Future<void> askPlay(Future<void> Function() alone) => _ask(() => _groupRequest("/SyncPlay/Unpause"), alone);

  static Future<void> askPause() => _ask(() => _groupRequest("/SyncPlay/Pause"));

  static Future<void> askSeek(Duration position) =>
      _ask(() => _groupRequest("/SyncPlay/Seek", {"PositionTicks": position.inMicroseconds * 10}));

  static Future<void> askPrevious(Future<void> Function() alone) => _ask(previous, alone);

  static Future<void> _goTo(int index) =>
      _groupRequest("/SyncPlay/SetPlaylistItem", {"PlaylistItemId": _playlistItemIds[index]});

  static String? get _currentPlaylistItemId =>
      _playingIndex < _playlistItemIds.length ? _playlistItemIds[_playingIndex] : null;

  static bool get isPlaying => _groupIsPlaying;

  /// Estimates the server clock offset from a few round trips, keeping the fastest.
  static Future<void> _syncClock() async {
    final baseUrl = GetIt.instance<FinampUserHelper>().currentUser!.baseURL;
    Duration? bestRoundTrip;
    for (var i = 0; i < 3; i++) {
      try {
        final sent = DateTime.now().toUtc();
        final response = await http.get(Uri.parse("$baseUrl/GetUtcTime")).timeout(_clockWait);
        final received = DateTime.now().toUtc();
        final json = jsonDecode(response.body) as Map<String, dynamic>;
        final serverReceived = DateTime.parse(json["RequestReceptionTime"] as String);
        final serverSent = DateTime.parse(json["ResponseTransmissionTime"] as String);
        final roundTrip = received.difference(sent) - serverSent.difference(serverReceived);
        if (bestRoundTrip == null || roundTrip < bestRoundTrip) {
          bestRoundTrip = _roundTrip = roundTrip;
          _clockOffset = (serverReceived.difference(sent) + serverSent.difference(received)) ~/ 2;
        }
      } catch (e) {
        _logger.warning("Clock sync attempt failed", e);
        // Two more tries would only keep the user waiting.
        if (e is TimeoutException) break;
      }
    }
    _logger.info("SyncPlay clock offset: $_clockOffset");
  }

  static DateTime get _serverNow => DateTime.now().toUtc().add(_clockOffset);

  /// Handles a SyncPlay websocket message forwarded by the PlayOn service.
  /// Messages are handled one at a time, so a command can't overtake the queue load before it.
  static Future<void> handleMessage(Map<String, dynamic> message) => _messages = _messages
      .catchError((Object error, StackTrace stack) {
        _logger.warning('Resuming SyncPlay after a failed message', error, stack);
      })
      .then((_) => locally(() => _handle(message)));

  static Future<void> _messages = Future.value();

  static Future<void> _handle(Map<String, dynamic> message) async {
    final data = message["Data"];
    if (data is! Map<String, dynamic>) {
      _logger.warning('Ignoring a malformed SyncPlay message');
      return;
    }
    try {
      switch (message["MessageType"]) {
        case "SyncPlayGroupUpdate":
          await _handleGroupUpdate(data);
        case "SyncPlayCommand":
          await _handleCommand(data);
      }
    } catch (e) {
      _logger.severe("Failed to handle SyncPlay message", e);
      GlobalSnackbar.error(e);
    }
  }

  static Future<void> _handleGroupUpdate(Map<String, dynamic> update) async {
    final payload = update["Data"];
    switch (update["Type"]) {
      case "GroupJoined":
        group.add(_parseGroup(payload as Map<String, dynamic>));
        _watchSongs();
      case "UserJoined":
        events.add("+ $payload");
        await _refreshGroup();
      case "UserLeft":
        events.add("− $payload");
        await _refreshGroup();
      case "GroupLeft":
      case "NotInGroup":
      case "GroupDoesNotExist":
        _leftGroup();
      case "StateUpdate":
        _answered();
        final state = (payload as Map<String, dynamic>)["State"] as String?;
        if (state == "Playing" || state == "Paused") _groupIsPlaying = state == "Playing";
        final current = group.value;
        if (current != null && state != null) {
          group.add((id: current.id, name: current.name, participants: current.participants, state: state));
        }
      case "PlayQueue":
        _answered();
        _followingGroup = true;
        try {
          await _loadPlayQueue(payload as Map<String, dynamic>);
        } finally {
          _followingGroup = false;
        }
    }
  }

  static Future<void> _refreshGroup() async {
    final current = group.value;
    if (current == null) return;
    final groups = await listGroups();
    final updated = groups.where((other) => other.id == current.id).firstOrNull;
    if (updated != null) group.add(updated);
  }

  /// The server doesn't know when a song ends: each player tells it, and the first to do so moves the group on.
  static void _watchSongs() {
    unawaited(_songs?.cancel());
    if (!GetIt.instance.isRegistered<QueueService>()) return;
    _songs = GetIt.instance<QueueService>()
        .getCurrentTrackStream()
        .map((track) => track?.id)
        .distinct()
        .debounceTime(settle)
        .listen((_) => unawaited(_tellSongEnded()));
  }

  /// Where this device is in the group's queue, or null when that's not what it follows or plays now.
  static int? get _ownIndex {
    final queue = GetIt.instance<QueueService>().getQueue();
    return _followingGroup || !_groupIsPlaying || queue.source.id != _queueId ? null : queue.previousTracks.length;
  }

  static Future<void> _tellSongEnded() async {
    final ended = _currentPlaylistItemId, index = _ownIndex;
    if (ended == null || index == null || index <= _playingIndex) return;
    await _tell(
      (ended, index),
      // The group missed more than one: bring it to the song playing here.
      index == _playingIndex + 1 || index >= _playlistItemIds.length ? next : () => _goTo(index),
      () => _ownIndex == index,
    );
  }

  /// The last song ended here. The server goes on from the first when the group repeats, and otherwise ignores it.
  static void queueEnded() {
    final ended = _currentPlaylistItemId, last = _ownIndex;
    if (group.value == null || ended == null || last == null || last < _playingIndex) return;
    // The group missed the songs before this one: then it can only be told where a repeating one goes on.
    final behind = last > _playingIndex;
    if (behind && !_groupRepeats) return;
    unawaited(
      _tell(
        (ended, _playlistItemIds.length),
        behind ? () => _goTo(0) : next,
        // The player goes back to the first song, and waits there.
        () => _ownIndex == 0 || _ownIndex == last,
      ),
    );
  }

  /// Sends what ended here, [what], until the server has heard it, the group went on, or this device isn't [still] there.
  static Future<void> _tell((String, int) what, Future<dynamic> Function() send, bool Function() still) async {
    if (_ended == what) return;
    _ended = what;
    const longest = Duration(seconds: 30);
    for (var wait = tellAgain; ; wait = wait * 2 > longest ? longest : wait * 2) {
      try {
        await send();
        return;
      } on SyncPlayException catch (e) {
        if (e.notInGroup) return;
        _logger.warning("Couldn't tell the group that a song ended", e);
      } catch (e) {
        _logger.warning("Couldn't tell the group that a song ended", e);
      }
      await Future<void>.delayed(wait);
      if (_ended != what) return;
      if (!still()) {
        _ended = null;
        return;
      }
    }
  }

  static void _leftGroup() {
    unawaited(_songs?.cancel());
    _songs = null;
    _ended = null;
    _scheduledCommand?.cancel();
    _playlistItemIds = [];
    _groupIsPlaying = false;
    group.add(null);
  }

  static Future<void> _loadPlayQueue(Map<String, dynamic> queue) async {
    final playlist = (queue["Playlist"] as List).cast<Map<String, dynamic>>();
    final ids = [for (final entry in playlist) BaseItemId(entry["ItemId"] as String)];
    final previousIds = _playlistItemIds;
    _ended = null;
    _playlistItemIds = [for (final entry in playlist) entry["PlaylistItemId"] as String];
    _playingIndex = queue["PlayingItemIndex"] as int? ?? 0;
    _groupIsPlaying = queue["IsPlaying"] as bool? ?? false;
    _groupRepeats = queue["RepeatMode"] == "RepeatAll";
    if (ids.isEmpty) return;
    final position = Duration(microseconds: (queue["StartPositionTicks"] as int? ?? 0) ~/ 10);
    final queueService = GetIt.instance<QueueService>();

    final sameQueue = const ListEquality<String>().equals(previousIds, _playlistItemIds);
    if (sameQueue) {
      // Only the playing item changed (next/previous), so skip within the existing queue.
      final currentIndex = queueService.getQueue().previousTracks.length;
      if (_playingIndex > currentIndex) {
        for (var i = currentIndex; i < _playingIndex; i++) {
          await _player.skipToNext();
        }
      } else {
        for (var i = currentIndex; i > _playingIndex; i--) {
          await _player.skipToPrevious(forceSkip: true);
        }
      }
    } else {
      final items = await GetIt.instance<JellyfinApiHelper>().getItems(itemIds: ids) ?? [];
      final byId = {for (final item in items) item.id: item};
      final ordered = [for (final id in ids) ?byId[id]];
      if (ordered.isEmpty) return;
      await queueService.startPlayback(
        items: ordered,
        source: QueueItemSource.rawId(
          type: QueueItemSourceType.remoteClient,
          name: QueueItemSourceName(
            type: QueueItemSourceNameType.preTranslated,
            pretranslatedName: group.value?.name ?? "SyncPlay",
          ),
          id: _queueId,
        ),
        order: FinampPlaybackOrder.linear,
        startingIndex: _playingIndex.clamp(0, ordered.length - 1),
        beginPlaying: false,
      );
    }
    await _player.pause(disableFade: true);
    await _player.seek(position);
    await _reportReady(position);
  }

  static Future<void> _reportReady(Duration position) => _groupRequest("/SyncPlay/Ready", {
    "When": _serverNow.toIso8601String(),
    "PositionTicks": position.inMicroseconds * 10,
    "IsPlaying": _groupIsPlaying,
    "PlaylistItemId": _currentPlaylistItemId,
  });

  static Future<void> _handleCommand(Map<String, dynamic> command) async {
    final when = DateTime.parse(command["When"] as String);
    final position = Duration(microseconds: (command["PositionTicks"] as int? ?? 0) ~/ 10);
    final delay = when.difference(_serverNow);
    _answered();
    _scheduledCommand?.cancel();

    switch (command["Command"]) {
      case "Unpause":
        _groupIsPlaying = true;
        if (delay > Duration.zero) {
          await _player.seek(position, userInitiated: false);
          _scheduledCommand = Timer(delay, () => _player.play(disableFade: true));
        } else {
          // We're late, so jump ahead by however late we are.
          await _player.seek(position - delay, userInitiated: false);
          await _player.play(disableFade: true);
        }
      case "Pause":
        _groupIsPlaying = false;
        _scheduledCommand = Timer(delay.isNegative ? Duration.zero : delay, () async {
          await _player.pause(disableFade: true);
          await _player.seek(position, userInitiated: false);
        });
      case "Seek":
        await _player.pause(disableFade: true);
        await _player.seek(position);
        await _reportReady(position);
      case "Stop":
        _groupIsPlaying = false;
        await _player.stop();
    }
    group.add(group.value);
  }
}
