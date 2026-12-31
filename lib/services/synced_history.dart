import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:finamp/services/listening_log_service.dart';
import 'package:finamp/services/played_recently.dart';
import 'package:finamp/services/skip_service.dart';

/// All the listens of a month, in a file of their own.
typedef HistoryMonth = ({String name, int count});

typedef Listens = Map<String, Map<String, dynamic>>;

/// What the user listened to, as synced between their devices along with the settings.
///
/// Nothing in it is ever changed, only added, so what devices have is simply put together. The last listens are kept
/// with the settings, and the many before them in a file for each month.
class SyncedHistory {
  const SyncedHistory({this.listens = const [], this.months = const {}, this.skips = const [], this.heard = const {}});

  factory SyncedHistory.fromJson(Map<String, dynamic>? json) => json == null
      ? const SyncedHistory()
      : SyncedHistory(
          listens: [for (final listen in json["listens"] as List<dynamic>) listen as Map<String, dynamic>],
          months: {
            for (final MapEntry(:key, :value) in (json["months"] as Map<String, dynamic>).entries)
              key: (name: (value as List)[0] as String, count: value[1] as int),
          },
          skips: json["skips"] as List<dynamic>,
          heard: json["heard"] as Map<String, dynamic>,
        );

  /// More than these go into their months' files, which are then sent anew.
  static const mostListens = 100;

  /// Those not in a file yet.
  final List<Map<String, dynamic>> listens;
  final Map<String, HistoryMonth> months;

  /// As [SkipService.combine] and [PlayedRecently.combine] have them.
  final List<dynamic> skips;
  final Map<String, dynamic> heard;

  Map<String, Object> toJson() => {
    "listens": listens,
    "months": {
      for (final MapEntry(:key, :value) in months.entries) key: [value.name, value.count],
    },
    "skips": skips,
    "heard": heard,
  };

  SyncedHistory copyWith({
    List<Map<String, dynamic>>? listens,
    Map<String, HistoryMonth>? months,
    List<dynamic>? skips,
    Map<String, dynamic>? heard,
  }) => SyncedHistory(
    listens: listens ?? this.listens,
    months: months ?? this.months,
    skips: skips ?? this.skips,
    heard: heard ?? this.heard,
  );

  Set<String> get fileNames => {for (final month in months.values) month.name};

  /// The same everywhere, whatever the time zone.
  static String monthOf(Map<String, dynamic> listen) =>
      DateTime.fromMillisecondsSinceEpoch(listen["t"] as int, isUtc: true).toIso8601String().substring(0, 7);

  static Listens byKey(Iterable<Map<String, dynamic>> listens) => {
    for (final listen in listens) ListeningLogService.keyOf(listen): listen,
  };

  static Map<String, Listens> byMonth(Listens listens) {
    final months = <String, Listens>{};
    for (final MapEntry(:key, :value) in listens.entries) {
      (months[monthOf(value)] ??= {})[key] = value;
    }
    return months;
  }

  /// A month's file: the same for the same listens.
  static Future<Uint8List> pack(Listens listens) => Isolate.run(() {
    final keys = listens.keys.toList()..sort();
    return Uint8List.fromList(gzip.encode(utf8.encode(jsonEncode([for (final key in keys) listens[key]]))));
  });

  static Future<Listens> unpack(Uint8List file) => Isolate.run(
    () => byKey([
      for (final listen in jsonDecode(utf8.decode(gzip.decode(file))) as List<dynamic>) listen as Map<String, dynamic>,
    ]),
  );
}
