import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:chopper/chopper.dart' show ChopperHttpException;
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:flutter/foundation.dart';
import 'package:get_it/get_it.dart';
import 'package:logging/logging.dart';
import 'package:path_provider/path_provider.dart';

/// A song that was listened to without Jellyfin counting it.
class MissedPlay {
  MissedPlay({
    required this.user,
    required this.item,
    required this.name,
    required this.started,
    this.unsure = false,
    this.countBefore,
  });

  final String user;
  final String item;
  final String name;
  final DateTime started;

  /// Whether Jellyfin may have counted it after all: the report got lost on the way there or on the way back.
  bool unsure;

  /// Jellyfin's play count just before this was sent. A higher one later means it arrived, though no answer came back.
  int? countBefore;

  /// Whether a request that would count it is still on its way, which can take minutes on a bad connection. Not stored:
  /// it ends with the app.
  bool pending = false;

  factory MissedPlay.fromJson(Map<String, dynamic> json) => MissedPlay(
    user: json["u"] as String,
    item: json["i"] as String,
    name: json["n"] as String? ?? "",
    started: DateTime.fromMillisecondsSinceEpoch(json["t"] as int),
    unsure: json["m"] as bool? ?? false,
    countBefore: json["c"] as int?,
  );

  Map<String, dynamic> toJson() => {
    "u": user,
    "i": item,
    "n": name,
    "t": started.millisecondsSinceEpoch,
    if (unsure) "m": true,
    if (countBefore != null) "c": countBefore,
  };
}

/// Keeps the plays Jellyfin never heard about, for lack of a connection or in offline mode, and sends them once it can
/// be reached. In doubt a play isn't sent, rather than counted twice. ListenBrainz and Last.fm have their own queue for
/// this (ScrobbleService).
class MissedPlaysService {
  MissedPlaysService._();

  static final _logger = Logger("MissedPlaysService");

  /// How long to leave it after a failure, unless there's a reason to think it works now. By itself it's tried again
  /// after this long, then twice as long each time, up to 16 times.
  @visibleForTesting
  static Duration pause = const Duration(minutes: 1);

  /// How long an answer may take before the other plays go first.
  @visibleForTesting
  static Duration patience = const Duration(seconds: 30);

  /// Phone and server clocks can differ by this much.
  static const _clockSlack = Duration(minutes: 1);

  /// More than this and the oldest go: a phone that never reaches its server again shouldn't fill up.
  static const _most = 2000;

  static List<MissedPlay>? _plays;
  static Future<List<MissedPlay>>? _loading;
  static Future<void> _saving = Future.value();
  static bool _sending = false;
  static DateTime? _notBefore;
  static Timer? _retry;
  static int _failures = 0;

  /// When Jellyfin was last told that a song starts, since the app was opened.
  static final _starts = <String, DateTime>{};

  static Future<File> get _file async => File("${(await getApplicationSupportDirectory()).path}/missed_plays.jsonl");

  static Future<List<MissedPlay>> _load() => _loading ??= () async {
    final plays = <MissedPlay>[];
    try {
      final file = await _file;
      if (await file.exists()) {
        for (final line in await file.readAsLines()) {
          if (line.trim().isEmpty) continue;
          try {
            plays.add(MissedPlay.fromJson(jsonDecode(line) as Map<String, dynamic>));
          } catch (_) {
            // Not one of ours, or cut short.
          }
        }
      }
    } catch (e) {
      _logger.warning("Couldn't read the plays still to send: $e");
    }
    return _plays = plays;
  }();

  /// Whether that worked.
  static Future<bool> _save(List<MissedPlay> plays) {
    final saved = _saving.then((_) async {
      try {
        final file = await _file, temporary = File("${file.path}.part");
        await temporary.writeAsString(plays.map((play) => "${jsonEncode(play.toJson())}\n").join(), flush: true);
        await temporary.rename(file.path);
        return true;
      } catch (e) {
        _logger.warning("Couldn't store the plays still to send: $e");
        return false;
      }
    });
    _saving = saved;
    return saved;
  }

  @visibleForTesting
  static Future<List<MissedPlay>> waiting() async => List.of(await _load());

  /// Forgets what's in memory, as when the app starts again.
  @visibleForTesting
  static Future<void> restart() async {
    await _saving;
    _retry?.cancel();
    _plays = _loading = null;
    _sending = false;
    _notBefore = null;
    _failures = 0;
    _starts.clear();
  }

  /// Whether [error] means a request certainly never got to the server: there was no connection to send it over.
  static bool neverArrived(Object error) {
    if (error is HandshakeException) return true;
    if (error is! SocketException) return false;
    // Dart's messages for not getting a connection. "No route to host" and the like can also end one that was there.
    return const [
          "Failed host lookup",
          "Connection failed",
          "HTTP connection timed out",
        ].any((message) => error.message.startsWith(message)) ||
        // Connection refused, on Linux and Android, on Apple's and on Windows.
        const {111, 61, 10061}.contains(error.osError?.errorCode);
  }

  /// Keeps [play]. With [told], Jellyfin is still being told about it: true once that arrived, false if it certainly
  /// didn't, null if that's not clear.
  static Future<void> add(MissedPlay play, {Future<bool?>? told}) async {
    play.pending = told != null;
    final plays = await _load();
    plays.add(play);
    if (plays.length > _most) plays.removeRange(0, plays.length - _most);
    await _save(plays);
    if (told != null) {
      final arrived = await told;
      if (arrived ?? false) plays.remove(play);
      if (arrived == false) play.unsure = false;
      play.pending = false;
      await _save(plays);
    }
    if (plays.contains(play)) _logger.info("Jellyfin didn't hear about '${play.name}', keeping the play to send later");
    unawaited(send());
  }

  /// Notes that Jellyfin is being told that [item] starts now, which dates it.
  static void starting(BaseItemId item) => _starts[item.raw] = DateTime.now();

  /// Notes that this never got there.
  static void notStarted(BaseItemId item) => _starts.remove(item.raw);

  /// Sends what's waiting. Called whenever Jellyfin has just answered, so it's quick when there's nothing. [now]
  /// doesn't wait after an earlier failure.
  static Future<void> send({bool now = false}) async {
    if (_sending || (_plays?.isEmpty ?? false)) return;
    if (!now && (_notBefore?.isAfter(DateTime.now()) ?? false)) return;
    _sending = true;
    _retry?.cancel();
    var sent = 0;
    try {
      final plays = await _load();
      // Looked up each time: others can be added meanwhile, or no longer be on their way.
      MissedPlay? next() => plays.where((play) => _mine(play) && !play.pending).firstOrNull;
      for (var play = next(); play != null; play = next()) {
        try {
          if (await _sendOne(play, plays)) sent++;
          plays.remove(play);
        } catch (e) {
          // Perhaps only this one gives trouble: the others go first next time.
          if (!neverArrived(e)) {
            plays
              ..remove(play)
              ..add(play);
          }
          rethrow;
        } finally {
          await _save(plays);
        }
      }
      _notBefore = null;
      _failures = 0;
    } catch (e) {
      _notBefore = DateTime.now().add(pause);
      _retry = Timer(pause * (1 << min(_failures++, 4)), () => send(now: true));
      _logger.info("Couldn't send plays to Jellyfin, will retry later: $e");
    } finally {
      _sending = false;
      if (sent > 0) _logger.info("Sent $sent plays to Jellyfin that it hadn't heard about");
    }
  }

  /// Whether [play] can be sent as things are. Another account's stays until it's used again.
  static bool _mine(MissedPlay play) =>
      !FinampSettingsHelper.finampSettings.isOffline && GetIt.instance<FinampUserHelper>().currentUser?.id == play.user;

  static void _checkMine(MissedPlay play) {
    if (!_mine(play)) throw StateError("offline, or another account, since");
  }

  /// Whether [play] was sent. False if there's no need: Jellyfin has it already, or no longer has the song. Throws if
  /// it has to be tried again.
  static Future<bool> _sendOne(MissedPlay play, List<MissedPlay> plays) async {
    final api = GetIt.instance<JellyfinApiHelper>(), id = BaseItemId(play.item);
    UserItemDataDto? data;
    for (var reachable = false; ; reachable = true) {
      try {
        data = (await api.getItemById(id).timeout(patience)).userData;
        _checkMine(play);
        break;
      } on ChopperHttpException catch (e) {
        _checkMine(play);
        if (!const {HttpStatus.notFound, HttpStatus.badRequest}.contains(e.response.statusCode)) rethrow;
        if (reachable) {
          _logger.info("Jellyfin doesn't know '${play.name}' (anymore), so its play isn't sent");
          return false;
        }
        // A proxy can say so too, while Jellyfin is down: asked again once Jellyfin itself has answered.
        if ((await api.loadServerPublicInfo(timeout: patience))?.version == null) rethrow;
      }
    }
    final count = data?.playCount ?? 0, last = DateTime.tryParse(data?.lastPlayedDate ?? "");
    if (play.countBefore case final before? when count > before) return false;
    // Jellyfin counts a play, and dates it, when it's told the song started.
    if (play.unsure && last != null && !last.isBefore(play.started.subtract(_clockSlack))) return false;
    play
      ..unsure = false
      ..countBefore = count;
    // Without that, a play sent just before the app closes would be sent again.
    if (!await _save(plays)) throw const FileSystemException("nothing can be stored");
    _checkMine(play);

    // Never back in time, if it has been played since.
    final date = [play.started, ?last, ?_starts[play.item]].reduce((a, b) => a.isAfter(b) ? a : b);
    play.pending = true;
    final sending = () async {
      try {
        await api.markPlayed(id, date);
        // The higher count is this one's, not theirs.
        for (final other in plays) {
          if (other != play && other.item == play.item && other.user == play.user) {
            if (other.countBefore case final before?) other.countBefore = before + 1;
          }
        }
      } catch (e) {
        // Certainly not counted, so a higher count later is from something else.
        if (neverArrived(e) || (e is ChopperHttpException && e.response.statusCode < 500)) play.countBefore = null;
        rethrow;
      } finally {
        play.pending = false;
      }
    }();
    try {
      await sending.timeout(patience);
    } on TimeoutException {
      // It can still arrive, so not again until that's clear.
      unawaited(
        sending.then((_) => plays.remove(play), onError: (_) => false).then((_) => _save(plays)).then((_) => send()),
      );
      rethrow;
    }
    return true;
  }
}
