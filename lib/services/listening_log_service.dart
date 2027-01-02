import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:collection/collection.dart';
import 'package:finamp/services/artist_spacing.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/services/scrobble_service.dart';
import 'package:finamp/services/listening_preferences.dart';
import 'package:finamp/services/radio_preferences.dart';
import 'package:finamp/services/safe_file.dart';
import 'package:finamp/services/skip_service.dart';
import 'package:finamp/services/stats_widget_service.dart';
import 'package:logging/logging.dart';
import 'package:path_provider/path_provider.dart';

/// One listen of a track, as stored in the listening log.
class ListenEntry {
  ListenEntry({
    required this.time,
    required this.listened,
    required this.trackId,
    required this.track,
    String? artistId,
    String? artist,
    this.albumId,
    this.album,
    this.genres = const [],
    this.excludedFromLearning = false,
    this.account,
  }) : _artistId = artistId,
       _artist = artist;

  final DateTime time;
  final Duration listened;
  final String trackId;
  final String track;
  final String? _artistId;
  final String? _artist;
  final String? albumId;
  final String? album;
  final List<String> genres;
  final bool excludedFromLearning;

  /// Short for the server and account it was with. Unknown for listens from before that was kept.
  final String? account;

  /// Who it's by: the album's artist, or the song's own on a compilation. Listens from before that was told apart say
  /// "Various Artists", which is nobody.
  String? get artist => isVariousArtists(_artist) ? null : _artist;
  String? get artistId => isVariousArtists(_artist) ? null : _artistId;

  static bool isVariousArtists(String? name) => name?.trim().toLowerCase() == "various artists";

  /// Who [track] is logged by.
  static ({String? name, String? id}) artistOf(BaseItemDto track) {
    final album = track.albumArtists?.firstOrNull;
    if (!isVariousArtists(track.albumArtist ?? album?.name)) {
      return (
        name: track.albumArtist ?? track.artists?.firstOrNull,
        id: album?.id.raw ?? track.artistItems?.firstOrNull?.id.raw,
      );
    }
    final name = track.artists?.firstWhereOrNull((name) => name.trim().isNotEmpty && !isVariousArtists(name));
    return (name: name, id: track.artistItems?.firstWhereOrNull((artist) => artist.name == name)?.id.raw);
  }

  factory ListenEntry.fromJson(Map<String, dynamic> json) => ListenEntry(
    time: DateTime.fromMillisecondsSinceEpoch(json["t"] as int),
    listened: Duration(milliseconds: json["ms"] as int),
    trackId: json["id"] as String,
    track: json["n"] as String,
    artistId: json["arId"] as String?,
    artist: json["ar"] as String?,
    albumId: json["alId"] as String?,
    album: json["al"] as String?,
    genres: (json["g"] as List?)?.cast<String>() ?? const [],
    excludedFromLearning: json['excludeLearning'] == true,
    account: json["u"] as String?,
  );

  Map<String, dynamic> toJson() => {
    "t": time.millisecondsSinceEpoch,
    "ms": listened.inMilliseconds,
    "id": trackId,
    "n": track,
    if (_artistId != null) "arId": _artistId,
    if (_artist != null) "ar": _artist,
    if (albumId != null) "alId": albumId,
    if (album != null) "al": album,
    if (genres.isNotEmpty) "g": genres,
    if (excludedFromLearning) 'excludeLearning': true,
    if (account != null) "u": account,
  };
}

/// Keeps a permanent on-device log of listens, which powers the year in music recap.
/// Playback history only lives for the session, so this is the only long-term record of what was played when.
class ListeningLogService {
  ListeningLogService._();

  static final _logger = Logger("ListeningLogService");

  /// Listens shorter than this are skips and aren't logged.
  static const minimumListen = Duration(seconds: 30);

  static Future<File> get _file async => File("${(await getApplicationSupportDirectory()).path}/listening_log.jsonl");

  /// Serializes writes so concurrent listens can't interleave lines.
  static Future<void> _pending = Future.value();

  /// Logs [historyItem] if it was listened to long enough. [heard] is how much of it really sounded, leaving out
  /// pauses and waiting for a connection, which the time since its start includes.
  static void record(FinampHistoryItem historyItem, {Duration? heard}) {
    var played = historyItem.playDuration;
    if (played == null) return;
    if (heard != null && heard < played) played = heard;
    final base = historyItem.item.baseItem;
    final total = base.runTimeTicksDuration();
    final excluded = ListeningSession.excluded(historyItem);
    if (!excluded && SkipService.isSkip(played, total)) {
      unawaited(
        SkipService.recordSkip(
          trackId: base.id.raw,
          name: base.name ?? "",
          artist: base.albumArtist ?? base.artists?.firstOrNull,
          // Compilations show their album artist, but Radio tells artists apart by the track artist.
          artistKey: ArtistSpacing.artistKey(base),
        ),
      );
    }
    final entry = _entryOf(historyItem, played);
    if (entry == null) {
      // At a higher speed enough of it can have been heard to keep, in less time than it takes to count.
      _pending = _pending.then((_) => _forgetKept()).catchError((Object _) {});
      return;
    }
    unawaited(ScrobbleService.onListen(entry, total));
    _append(entry);
  }

  /// What's logged of [historyItem] once [played] of it was heard, or null when that's too short.
  static ListenEntry? _entryOf(FinampHistoryItem historyItem, Duration played) {
    if (played < minimumListen) return null;
    final base = historyItem.item.baseItem;
    final total = base.runTimeTicksDuration();
    final artist = ListenEntry.artistOf(base);
    return ListenEntry(
      time: historyItem.startTime,
      // Wall time includes pauses, so never count more than the track length.
      listened: total != null && played > total ? total : played,
      trackId: base.id.raw,
      track: base.name ?? "",
      artistId: artist.id,
      artist: artist.name,
      albumId: base.albumId?.raw,
      album: base.album,
      genres: base.genres ?? const [],
      excludedFromLearning: ListeningSession.excluded(historyItem),
      account: shortFor(account()),
    );
  }

  static Future<File> get _currentFile async =>
      File("${(await getApplicationSupportDirectory()).path}/listening_log_current.json");

  /// Keeps the listen that's still going on, [heard] so far: it's logged once another song starts, and the app can be
  /// closed before that.
  static void keep(FinampHistoryItem historyItem, Duration heard) {
    final entry = _entryOf(historyItem, heard);
    if (entry == null) return;
    final length = historyItem.item.baseItem.runTimeTicksDuration();
    _pending = _pending.then((_) async {
      try {
        await SafeFile.write(
          await _currentFile,
          jsonEncode({"listen": entry.toJson(), if (length != null) "length": length.inMilliseconds}),
        );
      } catch (e) {
        _logger.warning("Failed to keep the current listen", e);
      }
    });
  }

  /// Logs the listen that was going on when the app was closed, if there was one.
  static Future<void> logKept() => _pending = _pending.then((_) async {
    try {
      final kept = await _currentFile;
      final listen = await SafeFile.readJson(kept, (json) {
        final length = json["length"] as int?;
        return (
          entry: ListenEntry.fromJson(json["listen"] as Map<String, dynamic>),
          length: length == null ? null : Duration(milliseconds: length),
        );
      });
      if (listen == null) return;
      if (await _isLogged(listen.entry)) {
        await kept.delete();
        return;
      }
      // Queued first, as it's forgotten once logged. If the app is closed in between it's queued again, and the
      // services take two of the same moment as one.
      await ScrobbleService.onListen(listen.entry, listen.length);
      await _write(listen.entry);
    } catch (e) {
      _logger.warning("Failed to log the last listen", e);
    }
  });

  /// Whether [entry] is among the last ones logged: the app can be closed right between logging it and forgetting
  /// that it was going on.
  static Future<bool> _isLogged(ListenEntry entry) async {
    final file = await _file;
    if (!await file.exists()) return false;
    final length = await file.length();
    final bytes = await file.openRead(length > 65536 ? length - 65536 : 0).expand((part) => part).toList();
    final key = keyOf(entry.toJson());
    return const LineSplitter().convert(utf8.decode(bytes, allowMalformed: true)).any((line) {
      try {
        return keyOf(jsonDecode(line) as Map<String, dynamic>) == key;
      } catch (_) {
        return false;
      }
    });
  }

  /// Adds [entry] to the log, after which it's no longer the current one.
  static Future<void> _write(ListenEntry entry) async {
    final file = await _file, line = "${jsonEncode(entry.toJson())}\n";
    await file.writeAsString(line, mode: FileMode.append, flush: true);
    changes++;
    await _appendLoaded(file, entry, utf8.encode(line).length);
    await _forgetKept();
    StatsWidgetService.scheduleRefresh();
  }

  static Future<void> _forgetKept() async {
    final kept = await _currentFile;
    if (await kept.exists()) await kept.delete();
  }

  static void _append(ListenEntry entry) {
    _pending = _pending.then((_) async {
      try {
        await _write(entry);
      } catch (e) {
        _logger.warning("Failed to log listen of '${entry.track}'", e);
      }
    });
  }

  /// Goes up when a listen is added here or with [combine].
  static int changes = 0;

  /// Tells listens apart: the same one can come from another device and from a backup.
  static String keyOf(Map<String, dynamic> listen) => "${listen["t"]}:${listen["id"]}";

  /// The server and account in use. The log is the whole device's, but listens only go to the same account's others.
  static String Function() account = () => RadioPreferencesStore.scope;
  static String shortFor(String account) => account.substring(0, 8);

  /// The listens with [account], as they're exchanged with the user's other devices. Those from before accounts were
  /// told apart count as the first one's that syncs, which [combine] settles.
  static Future<({List<Map<String, dynamic>> listens, bool unsettled})> ofAccount(String account) async {
    final short = shortFor(account), listens = <Map<String, dynamic>>[];
    var unsettled = false;
    for (final entry in await load()) {
      if (entry.account != null && entry.account != short) continue;
      unsettled |= entry.account == null;
      listens.add(entry.toJson()..remove("u"));
    }
    return (listens: listens, unsettled: unsettled);
  }

  /// Adds the listens in [others], from the other devices of [account], that aren't in the log yet.
  static Future<void> combine(List<Map<String, dynamic>> others, {required String account}) {
    final short = shortFor(account);
    final done = _pending.then((_) async {
      final file = await _file;
      if (!await Isolate.run(() => _combine(file, others, short))) return;
      changes++;
      StatsWidgetService.scheduleRefresh();
    });
    _pending = done.catchError((Object _) {});
    return done;
  }

  static Future<bool> _combine(File file, List<Map<String, dynamic>> others, String account) async {
    var changed = false;
    final listens = <String, ({int time, String line})>{};
    if (await file.exists()) {
      for (final line in const LineSplitter().convert(utf8.decode(await file.readAsBytes(), allowMalformed: true))) {
        try {
          final listen = jsonDecode(line) as Map<String, dynamic>;
          listens.putIfAbsent(keyOf(listen), () {
            if (listen["u"] != null) return (time: listen["t"] as int, line: line);
            changed = true;
            return (time: listen["t"] as int, line: jsonEncode({...listen, "u": account}));
          });
        } catch (_) {
          // Cut short by the app being killed mid-write.
        }
      }
    }
    for (final listen in others) {
      try {
        // Only what can be read back.
        ListenEntry.fromJson(listen);
      } catch (_) {
        continue;
      }
      listens.putIfAbsent(keyOf(listen), () {
        changed = true;
        return (time: listen["t"] as int, line: jsonEncode({...listen, "u": account}));
      });
    }
    if (!changed) return false;
    final lines = listens.values.toList();
    mergeSort(lines, compare: (a, b) => a.time.compareTo(b.time));
    await SafeFile.write(file, [for (final listen in lines) "${listen.line}\n"].join());
    return true;
  }

  /// The log as last read, with the file's path, size and time then: several features read the whole log, and
  /// parsing it each time is costly. Read again when the file has changed other than by [record].
  static ({String path, int size, DateTime modified, List<ListenEntry> entries})? _loaded;

  /// All logged listens, oldest first.
  static Future<List<ListenEntry>> load({bool forLearning = false}) async {
    await _pending;
    final file = await _file;
    final stat = await file.stat();
    if (stat.type == FileSystemEntityType.notFound) {
      _loaded = null;
      return [];
    }
    var loaded = _loaded;
    if (loaded == null || loaded.path != file.path || loaded.size != stat.size || loaded.modified != stat.modified) {
      // A year of listens is tens of thousands of lines, so parse them off the UI thread.
      final entries = await Isolate.run(() {
        final entries = <ListenEntry>[];
        // One cut short can end within a letter.
        for (final line in const LineSplitter().convert(utf8.decode(file.readAsBytesSync(), allowMalformed: true))) {
          if (line.trim().isEmpty) continue;
          try {
            entries.add(ListenEntry.fromJson(jsonDecode(line) as Map<String, dynamic>));
          } catch (_) {
            // Skip a line cut short by the app being killed mid-write.
          }
        }
        return entries;
      });
      _loaded = loaded = (path: file.path, size: stat.size, modified: stat.modified, entries: entries);
    }
    // A list of its own, so a caller changing it doesn't change what the next one gets.
    return [
      for (final entry in loaded.entries)
        if (!forLearning || !entry.excludedFromLearning) entry,
    ];
  }

  /// Adds [entry], just written to the end of [file] in [bytes], to the log as last read when that was all the file
  /// held before; otherwise the log is read again next time.
  static Future<void> _appendLoaded(File file, ListenEntry entry, int bytes) async {
    final loaded = _loaded;
    if (loaded == null) return;
    _loaded = null;
    if (loaded.path != file.path) return;
    final stat = await file.stat();
    if (stat.size != loaded.size + bytes) return;
    _loaded = (path: file.path, size: stat.size, modified: stat.modified, entries: [...loaded.entries, entry]);
  }
}
