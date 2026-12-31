import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:finamp/services/radio_preferences.dart';
import 'package:finamp/services/safe_file.dart';
import 'package:logging/logging.dart';
import 'package:path_provider/path_provider.dart';
import 'package:finamp/services/listening_hour.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

/// Counts in one hour band, with their own decay clock.
class HourSkips {
  HourSkips(this.count, this.last);
  final double count;
  final DateTime last;

  double weightAt(DateTime now) =>
      count *
      pow(0.5, max(0, now.difference(last).inMilliseconds) / const Duration(days: 60).inMilliseconds).toDouble();
}

/// The skips of a track counted on one device.
class SkipCounts {
  SkipCounts({this.count = 0, required this.last, Map<ListeningHour, HourSkips>? hours, this.since})
    : hours = hours ?? {};

  SkipCounts.none() : this(last: DateTime.fromMillisecondsSinceEpoch(0));

  factory SkipCounts.fromJson(Map<String, dynamic> json, {int countIfMissing = 0}) => SkipCounts(
    count: json["c"] as int? ?? countIfMissing,
    last: DateTime.fromMillisecondsSinceEpoch(json["t"] as int? ?? 0),
    hours: {
      for (final band in ListeningHour.values)
        if (json['hours']?[band.name] case final Map<dynamic, dynamic> value)
          band: HourSkips((value['c'] as num).toDouble(), DateTime.fromMillisecondsSinceEpoch(value['t'] as int)),
    },
    since: json["s"] == null ? null : DateTime.fromMillisecondsSinceEpoch(json["s"] as int),
  );

  int count;
  DateTime last;

  /// When the song was last forgotten before these were counted, as far as their device knew.
  DateTime? since;
  final Map<ListeningHour, HourSkips> hours;

  Map<String, dynamic> toJson() => {
    "c": count,
    "t": last.millisecondsSinceEpoch,
    if (since != null) "s": since!.millisecondsSinceEpoch,
    if (hours.isNotEmpty)
      'hours': {
        for (final band in ListeningHour.values)
          if (hours[band] case final skips?) band.name: {'c': skips.count, 't': skips.last.millisecondsSinceEpoch},
      },
  };

  /// [count], faded by how long ago the last skip was.
  double weightAt(DateTime now) =>
      count * pow(0.5, now.difference(last).inMilliseconds / SkipService._halfLife.inMilliseconds).toDouble();

  /// Older files know only the latest skip's hour, not the hours of every skip.
  double hourWeight(ListeningHour band, DateTime now) {
    if (hours.isNotEmpty) return hours[band]?.weightAt(now) ?? 0;
    return count > 0 && listeningHour(last.hour) == band ? HourSkips(1, last).weightAt(now) : 0;
  }

  /// What's left of these once the song was forgotten at [time], null for nothing. When their device didn't know that
  /// yet, it isn't known how many came later, only that the last one did.
  SkipCounts? after(DateTime time) {
    if (!(since?.isBefore(time) ?? true)) return this;
    if (!last.isAfter(time)) return null;
    final later = {
      for (final MapEntry(:key, :value) in hours.entries)
        if (value.last.isAfter(time)) key: HourSkips(min(value.count, 1), value.last),
    };
    return SkipCounts(count: min(count, 1), last: last, hours: later, since: time);
  }
}

/// How often a track was skipped early, and when last. Each device counts its own skips, so that those of several
/// devices add up, however often they're exchanged.
class SkipRecord {
  SkipRecord({
    required this.trackId,
    required this.name,
    required this.artist,
    required int count,
    required DateTime last,
    this.artistKey,
    Map<ListeningHour, HourSkips>? hours,
    this.owner,
    Map<String, SkipCounts>? others,
    this.forgotten,
  }) : own = SkipCounts(count: count, last: last, hours: hours),
       others = others ?? {};

  final String trackId;
  String name;

  /// The artist as shown.
  String? artist;

  /// The artist as Radio and artist spacing tell artists apart (see ArtistSpacing.artistKey), so a skip counts
  /// against the same artist candidates are judged by. Unknown for skips recorded before it was kept.
  String? artistKey;

  /// Which device [own] was counted on. Unknown when that was before devices were told apart.
  String? owner;
  SkipCounts own;

  /// Those counted on other devices, by device.
  final Map<String, SkipCounts> others;

  /// When the user last had it forgotten: skips from before don't count, also when they only arrive later.
  DateTime? forgotten;

  int get count => own.count;
  set count(int value) => own.count = value;
  DateTime get last => own.last;
  set last(DateTime value) => own.last = value;
  Map<ListeningHour, HourSkips> get hours => own.hours;

  factory SkipRecord.fromJson(Map<String, dynamic> json) {
    final own = SkipCounts.fromJson(json, countIfMissing: 1);
    return SkipRecord(
      trackId: json["id"] as String,
      name: json["n"] as String? ?? "",
      artist: json["ar"] as String?,
      count: own.count,
      last: own.last,
      artistKey: json["ak"] as String?,
      owner: json["o"] as String?,
      others: {
        for (final MapEntry(:key, :value) in (json["d"] as Map<String, dynamic>? ?? const {}).entries)
          key: SkipCounts.fromJson(value as Map<String, dynamic>),
      },
      forgotten: json["f"] == null ? null : DateTime.fromMillisecondsSinceEpoch(json["f"] as int),
    )..own = own;
  }

  Map<String, dynamic> toJson() => {
    "id": trackId,
    "n": name,
    if (artist != null) "ar": artist,
    if (artistKey != null) "ak": artistKey,
    ...own.toJson(),
    if (owner != null) "o": owner,
    if (others.isNotEmpty) "d": {for (final MapEntry(:key, :value) in others.entries) key: value.toJson()},
    if (forgotten != null) "f": forgotten!.millisecondsSinceEpoch,
  };

  Iterable<SkipCounts> get _all => [own, ...others.values];

  double weightAt(DateTime now) => _all.fold(0, (sum, counts) => sum + counts.weightAt(now));

  double hourWeight(ListeningHour band, DateTime now) =>
      _all.fold(0, (sum, counts) => sum + counts.hourWeight(band, now));

  void addHourSkip(DateTime now) {
    if (hours.isEmpty && count > 0) hours[listeningHour(last.hour)] = HourSkips(1, last);
    final band = listeningHour(now.hour);
    hours[band] = HourSkips((hours[band]?.weightAt(now) ?? 0) + 1, now);
  }
}

/// Learns which songs get skipped early, so shuffles and mixes can play them less often.
/// Skips fade out over a few months, so a song skipped once in a bad mood comes back.
class SkipService {
  SkipService._();

  static final _logger = Logger("SkipService");
  static const _halfLife = Duration(days: 60);

  static const _deviceKey = "skipsDevice";

  static _Skips? _records;
  static Future<void>? _reading;
  static Future<void> _settled = Future.value();

  /// Tells this device's skips apart from those of others. Not in a backup, so that a device it's imported on goes on
  /// counting by itself.
  static String _id = "";

  /// Who the skips counted here are of: this device, with the account that's in use.
  static String _device = "";
  static Future<void> _pending = Future.value();

  /// The server and account in use. Skips count for the whole device, but only go to the same account's other devices.
  @visibleForTesting
  static String Function() account = () => RadioPreferencesStore.scope;

  static Future<File> get _file async => File("${(await getApplicationSupportDirectory()).path}/skips.json");

  static Future<_Skips> _load() async {
    if (_records == null) {
      // Once for all who ask at the same time.
      final reading = _reading ??= _read();
      await reading;
      if (identical(_reading, reading)) _reading = null;
    }
    final records = _records;
    // Couldn't be read: not kept, so nothing is saved over them and they're read again next time.
    if (records == null) return _Skips();
    final device = "$_id${_Skips.of(account())}";
    if (device != _device) {
      _device = device;
      if (records.countFor(device)) _settled = _save();
    }
    // Kept before anyone shares them: whose the older ones are is decided once.
    await _settled;
    return records;
  }

  static Future<void> _read() async {
    try {
      final id = await _ownDevice();
      final records = await SafeFile.readJson(
        await _file,
        (json) => _Skips.fromJson([
          for (final skip in json as List<dynamic>) SkipRecord.fromJson(skip as Map<String, dynamic>),
        ]),
      );
      _id = id;
      _device = "";
      _records = records ?? _Skips();
    } catch (e) {
      _logger.warning("Couldn't read skips", e);
    }
  }

  static Future<String> _ownDevice() async {
    final prefs = SharedPreferencesAsync();
    var device = await prefs.getString(_deviceKey);
    if (device == null) {
      device = const Uuid().v4();
      await prefs.setString(_deviceKey, device);
    }
    return device;
  }

  static Future<void> _save() async {
    final records = _records;
    if (records == null) return;
    _pending = _pending.then((_) async {
      try {
        await SafeFile.write(await _file, jsonEncode(records.toJson()));
      } catch (e) {
        _logger.warning("Couldn't save skips", e);
      }
    });
    await _pending;
  }

  /// Whether listening for [played] of a track lasting [total] counts as skipping it.
  static bool isSkip(Duration played, Duration? total) {
    if (played < const Duration(seconds: 2)) return false; // Flicking through, or an error.
    if (total == null || total < const Duration(seconds: 45)) return false;
    final limit = Duration(milliseconds: min(30000, total.inMilliseconds * 0.4).round());
    return played < limit;
  }

  static Future<void> recordSkip({
    required String trackId,
    required String name,
    String? artist,
    String? artistKey,
  }) async {
    final skips = await _load(), records = skips.songs;
    final record = records[trackId];
    var now = DateTime.now();
    // Also when the clock was set back: other devices go by the latest they know.
    final forgotten = _latest(skips.allForgotten, record?.forgotten);
    for (final time in [forgotten, record?.last]) {
      if (time != null && !now.isAfter(time)) now = time.add(const Duration(milliseconds: 1));
    }
    if (record == null) {
      records[trackId] = SkipRecord(
        trackId: trackId,
        name: name,
        artist: artist,
        count: 1,
        last: now,
        artistKey: artistKey,
        hours: {listeningHour(now.hour): HourSkips(1, now)},
        owner: _device,
      )..own.since = forgotten;
    } else {
      record.addHourSkip(now);
      record
        // Unknown when all that's known is that it was forgotten elsewhere.
        ..name = record.name.isEmpty ? name : record.name
        ..artist ??= artist
        ..artistKey = artistKey ?? record.artistKey
        ..count = record.own.weightAt(now).round() + 1
        ..last = now
        ..own.since = forgotten;
    }
    changes++;
    await _save();
  }

  /// The skip count of [record], faded by how long ago the last skips were.
  static double weightOf(SkipRecord record, DateTime now) => record.weightAt(now);

  /// How likely a mix should still pick each track, from 1 (never skipped) down to 0.15.
  static Future<double Function(String trackId)> chanceToPlay() async {
    final records = (await _load()).songs;
    final now = DateTime.now();
    return (String trackId) {
      final record = records[trackId];
      if (record == null) return 1.0;
      return max(0.15, 1 / (1 + weightOf(record, now)));
    };
  }

  /// Tracks skipped in the last couple of months (a skip counts for half after [_halfLife]), most skipped first.
  static Future<List<SkipRecord>> often() async {
    final records = (await _load()).songs;
    final now = DateTime.now();
    return records.values.where((record) => weightOf(record, now) >= 0.5).toList()
      ..sort((a, b) => weightOf(b, now).compareTo(weightOf(a, now)));
  }

  /// A small snapshot for hour-aware Radio, including records whose other hours are newer.
  static Future<List<SkipRecord>> atHour(DateTime now) async {
    final band = listeningHour(now.hour);
    return (await _load()).songs.values.where((record) => record.hourWeight(band, now) >= 0.1).toList()
      ..sort((a, b) => b.hourWeight(band, now).compareTo(a.hourWeight(band, now)));
  }

  /// Goes up when the skips change here, by themselves or with [combine].
  static int changes = 0;

  static Future<void> forget(String trackId) async {
    final record = (await _load()).songs[trackId];
    if (record == null) return;
    record
      ..forgotten = _notBefore(DateTime.now(), [record])
      ..own = SkipCounts.none()
      ..others.clear();
    changes++;
    await _save();
  }

  static Future<void> forgetAll() async {
    final skips = await _load();
    skips
      ..allForgotten = _notBefore(DateTime.now(), skips.songs.values)
      ..songs.clear();
    changes++;
    await _save();
  }

  /// [now], or the last skip of [records] when that's later: the clock of the device it's from can be ahead.
  static DateTime _notBefore(DateTime now, Iterable<SkipRecord> records) => records
      .expand((record) => record._all)
      .fold(now, (latest, counts) => counts.last.isAfter(latest) ? counts.last : latest);

  static DateTime? _latest(DateTime? a, DateTime? b) => a == null || (b != null && b.isAfter(a)) ? b : a;

  /// Adds the skips from the user's other devices, given as an earlier call returned them there. Returns all those of
  /// [ofAccount], whether that's more than was given, and what [changes] was by then. Null when this device's can't be
  /// read, or when another account is in use.
  static Future<({List<Object> all, bool more, int changes})?> combine(
    List<dynamic> theirs, {
    required String ofAccount,
    required DateTime now,
  }) async {
    final records = await _load();
    if (!identical(records, _records) || account() != ofAccount) return null;
    final other = _Skips.shared(theirs);
    final before = jsonEncode(records.toJson());
    records
      ..add(other, _device)
      ..tidy(now);
    final changed = jsonEncode(records.toJson()) != before;
    if (changed) changes++;
    final all = records.toShare(ofAccount);
    final result = (
      all: all,
      more: jsonEncode(all) != jsonEncode((other..tidy(now)).toShare(ofAccount)),
      changes: changes,
    );
    if (changed) await _save();
    return result;
  }

  @visibleForTesting
  static void reset() {
    _records = null;
    _reading = null;
    _settled = Future.value();
    _pending = Future.value();
  }

  /// Drops tracks from [items] at random, in proportion to how often they get skipped.
  static Future<List<T>> thinOut<T>(List<T> items, String Function(T item) id, {Random? random}) async {
    final chance = await chanceToPlay();
    final dice = random ?? Random();
    return items.where((item) => dice.nextDouble() < chance(id(item))).toList();
  }
}

/// The skips of all songs, by song.
class _Skips {
  _Skips();

  _Skips.fromJson(List<SkipRecord> records) {
    for (final record in records) {
      record.trackId == _everySong ? allForgotten = record.forgotten : songs[record.trackId] = record;
    }
  }

  /// The end of what stands for a device with [account].
  static String of(String account) => ":${account.substring(0, 8)}";

  /// Has new skips counted for this [device]. Those that weren't, as after importing a backup or with another account,
  /// go with those of others.
  /// Returns whether there were any.
  bool countFor(String device) {
    var changed = false;
    for (final record in songs.values) {
      if (record.owner == device) continue;
      changed = true;
      if (record.count > 0) {
        final from = record.owner ?? "${_unknown(record)}${device.substring(device.lastIndexOf(":"))}";
        if (record.others[from]?.last.isBefore(record.last) ?? true) record.others[from] = record.own;
      }
      record
        ..owner = device
        ..own = record.others.remove(device) ?? SkipCounts.none();
    }
    return changed;
  }

  /// As exchanged between devices, where they're all counted by "others".
  factory _Skips.shared(List<dynamic> json) {
    final skips = _Skips();
    for (final song in json) {
      final record = SkipRecord.fromJson(song as Map<String, dynamic>)..own = SkipCounts.none();
      record.trackId == _everySong ? skips.allForgotten = record.forgotten : skips.songs[record.trackId] = record;
    }
    return skips;
  }

  /// In place of a song's ID, for what goes for all of them.
  static const _everySong = "";

  /// Stands for the device of skips from before devices were told apart. It comes from what was counted, so that the
  /// same backup imported on two devices counts once.
  static String _unknown(SkipRecord record) =>
      "before-${sha256.convert(utf8.encode(jsonEncode([record.trackId, record.own.toJson()]))).toString().substring(0, 16)}";

  final songs = <String, SkipRecord>{};

  /// When all songs were last forgotten.
  DateTime? allForgotten;

  Map<String, dynamic>? get _forgottenJson =>
      allForgotten == null ? null : {"id": _everySong, "c": 0, "f": allForgotten!.millisecondsSinceEpoch};

  List<Object> toJson() => [?_forgottenJson, for (final record in songs.values) record.toJson()];

  /// Those of [account]: the same on every device that has the same ones.
  List<Object> toShare(String account) {
    final end = of(account);
    return [
      ?_forgottenJson,
      for (final id in songs.keys.toList()..sort())
        if (songs[id]! case final record)
          if ({if (record.count > 0) record.owner!: record.own, ...record.others}
                ..removeWhere((device, _) => !device.endsWith(end))
              case final counts when counts.isNotEmpty || record.forgotten != null)
            {
              "id": id,
              // Only that it was forgotten: it may not even have been skipped with this account.
              "n": counts.isEmpty ? "" : record.name,
              if (record.artist != null && counts.isNotEmpty) "ar": record.artist,
              if (record.artistKey != null && counts.isNotEmpty) "ak": record.artistKey,
              if (record.forgotten != null) "f": record.forgotten!.millisecondsSinceEpoch,
              "d": {for (final device in counts.keys.toList()..sort()) device: counts[device]!.toJson()},
            },
    ];
  }

  /// Adds the skips that [other] has, as this [device].
  void add(_Skips other, String device) {
    allForgotten = SkipService._latest(allForgotten, other.allForgotten);
    for (final MapEntry(key: id, value: theirs) in other.songs.entries) {
      final record = songs.putIfAbsent(
        id,
        () => SkipRecord(
          trackId: id,
          name: theirs.name,
          artist: theirs.artist,
          artistKey: theirs.artistKey,
          count: 0,
          last: DateTime.fromMillisecondsSinceEpoch(0),
          owner: device,
        ),
      );
      record
        ..name = _either(record.name, theirs.name)!
        ..artist = _either(record.artist, theirs.artist)
        ..artistKey = _either(record.artistKey, theirs.artistKey)
        ..forgotten = SkipService._latest(record.forgotten, theirs.forgotten);
      for (final MapEntry(key: from, value: counts) in theirs.others.entries) {
        // Each device only adds to its own, so the latest has them all.
        if (from == device) {
          if (counts.last.isAfter(record.last)) record.own = counts;
        } else if (record.others[from]?.last.isBefore(counts.last) ?? true) {
          record.others[from] = counts;
        }
      }
    }
  }

  /// The same one on every device when a song was given another name since.
  static String? _either(String? a, String? b) => a == null || (b != null && b.compareTo(a) > 0) ? b : a;

  /// A skip counts for this little after 10 months.
  static const _faded = 0.03;

  /// Leaves out what was forgotten, and what has faded until it no longer matters.
  void tidy(DateTime now) {
    for (final record in songs.values) {
      final forgotten = SkipService._latest(record.forgotten, allForgotten);
      SkipCounts? left(SkipCounts counts) {
        final after = forgotten == null ? counts : counts.after(forgotten);
        return after == null || after.weightAt(now) < _faded ? null : after;
      }

      record.own = left(record.own) ?? SkipCounts.none();
      for (final MapEntry(key: from, value: counts) in record.others.entries.toList()) {
        final after = left(counts);
        after == null ? record.others.remove(from) : record.others[from] = after;
      }
    }
    songs.removeWhere((_, record) {
      if (record.count > 0 || record.others.isNotEmpty) return false;
      final forgotten = record.forgotten;
      // Kept until the skips it's about would have faded by themselves.
      return forgotten == null ||
          !forgotten.isAfter(allForgotten ?? DateTime.fromMillisecondsSinceEpoch(0)) ||
          now.difference(forgotten) > SkipService._halfLife * 10;
    });
  }
}
