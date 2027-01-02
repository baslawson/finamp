import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:collection/collection.dart';
import 'package:finamp/services/library_matcher.dart';
import 'package:finamp/services/listening_log_service.dart';
import 'package:finamp/services/safe_file.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// An upcoming show by an artist you listen to.
class Concert {
  Concert({
    required this.id,
    required this.artist,
    required this.name,
    required this.date,
    this.venue,
    this.city,
    this.url,
  });

  final String id;
  final String artist;
  final String name;
  final DateTime date;
  final String? venue;
  final String? city;
  final String? url;

  factory Concert.fromJson(Map<String, dynamic> json) => Concert(
    id: json["id"] as String,
    artist: json["artist"] as String,
    name: json["name"] as String,
    date: DateTime.parse(json["date"] as String),
    venue: json["venue"] as String?,
    city: json["city"] as String?,
    url: json["url"] as String?,
  );

  Map<String, dynamic> toJson() => {
    "id": id,
    "artist": artist,
    "name": name,
    "date": date.toIso8601String(),
    if (venue != null) "venue": venue,
    if (city != null) "city": city,
    if (url != null) "url": url,
  };
}

typedef ConcertSettings = ({String? apiKey, String countryCode, String? city, bool notify});

/// Concert alerts: looks up upcoming shows by the artists you play most (Ticketmaster), and sends a notification
/// when a new one is announced in your country or city. Needs a free Ticketmaster API key.
class ConcertService {
  ConcertService._();

  static final _logger = Logger("ConcertService");
  static const _channel = MethodChannel("com.unicornsonlsd.finamp/notify");
  static const _api = "https://app.ticketmaster.com/discovery/v2/events.json";
  static const _prefix = "concerts";
  static const checkEvery = Duration(hours: 12);
  static const _artistCount = 40;

  static Timer? _timer;

  static Future<ConcertSettings> loadSettings() async {
    final prefs = SharedPreferencesAsync();
    return (
      apiKey: await prefs.getString("${_prefix}ApiKey"),
      countryCode: await prefs.getString("${_prefix}Country") ?? _guessCountry(),
      city: await prefs.getString("${_prefix}City"),
      notify: await prefs.getBool("${_prefix}Notify") ?? true,
    );
  }

  static String _guessCountry() {
    final locale = Platform.localeName.split(RegExp("[_-]"));
    return locale.length > 1 ? locale[1].toUpperCase() : "US";
  }

  static Future<void> saveSettings(ConcertSettings settings) async {
    final prefs = SharedPreferencesAsync();
    final key = settings.apiKey?.trim();
    key == null || key.isEmpty
        ? await prefs.remove("${_prefix}ApiKey")
        : await prefs.setString("${_prefix}ApiKey", key);
    await prefs.setString("${_prefix}Country", settings.countryCode.trim().toUpperCase());
    final city = settings.city?.trim();
    city == null || city.isEmpty ? await prefs.remove("${_prefix}City") : await prefs.setString("${_prefix}City", city);
    await prefs.setBool("${_prefix}Notify", settings.notify);
    if (settings.notify && key != null && key.isNotEmpty) await Permission.notification.request();
  }

  static Future<File> get _file async => File("${(await getApplicationSupportDirectory()).path}/concerts.json");

  /// The concerts found by the last check, soonest first.
  static Future<List<Concert>> saved() async {
    try {
      final file = await _file;
      if (!await file.exists()) return [];
      final json = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      return [
        for (final concert in (json["concerts"] as List<dynamic>).cast<Map<String, dynamic>>())
          Concert.fromJson(concert),
      ].where((concert) => concert.date.isAfter(DateTime.now().subtract(const Duration(days: 1)))).toList();
    } catch (e) {
      return [];
    }
  }

  /// The artists you listened to most in the last half year, most first.
  static List<String> topArtists(List<ListenEntry> listens, DateTime now, {int count = _artistCount}) {
    final since = now.subtract(const Duration(days: 183));
    final time = <String, Duration>{};
    final names = <String, String>{};
    for (final listen in listens) {
      final artist = listen.artist;
      if (artist == null || artist.isEmpty || listen.time.isBefore(since)) continue;
      final key = artist.toLowerCase();
      names.putIfAbsent(key, () => artist);
      time.update(key, (total) => total + listen.listened, ifAbsent: () => listen.listened);
    }
    return time.entries.sortedBy<num>((entry) => -entry.value.inSeconds).take(count).map((e) => names[e.key]!).toList();
  }

  /// Turns a Ticketmaster search result into concerts actually by [artist] (searches also match other words).
  static List<Concert> parse(Map<String, dynamic> json, String artist) {
    final events = (json["_embedded"] as Map<String, dynamic>?)?["events"] as List<dynamic>? ?? const [];
    final wanted = LibraryMatcher.splitArtists(artist);
    return [
      for (final event in events.cast<Map<String, dynamic>>())
        if (() {
          final attractions =
              (event["_embedded"] as Map<String, dynamic>?)?["attractions"] as List<dynamic>? ?? const [];
          return attractions.any((attraction) {
            final names = LibraryMatcher.splitArtists((attraction as Map<String, dynamic>)["name"] as String? ?? "");
            return names.isNotEmpty && wanted.containsAll(names);
          });
        }())
          if (DateTime.tryParse(
                ((event["dates"] as Map<String, dynamic>?)?["start"] as Map<String, dynamic>?)?["localDate"]
                        as String? ??
                    "",
              )
              case final date?)
            Concert(
              id: event["id"] as String,
              artist: artist,
              name: event["name"] as String? ?? artist,
              date: date,
              venue:
                  (((event["_embedded"] as Map<String, dynamic>?)?["venues"] as List<dynamic>?)?.firstOrNull
                          as Map<String, dynamic>?)?["name"]
                      as String?,
              city:
                  ((((event["_embedded"] as Map<String, dynamic>?)?["venues"] as List<dynamic>?)?.firstOrNull
                              as Map<String, dynamic>?)?["city"]
                          as Map<String, dynamic>?)?["name"]
                      as String?,
              url: event["url"] as String?,
            ),
    ];
  }

  /// Ticketmaster allows 5 requests a second.
  @visibleForTesting
  static Duration betweenArtists = const Duration(milliseconds: 250);

  /// How long to wait before asking again when over that limit anyway.
  @visibleForTesting
  static Duration busyRetry = const Duration(seconds: 2);

  /// The most notifications one check sends; the rest come with the next ones.
  static const _mostAtOnce = 5;

  /// The concerts already announced or seen, with their dates, so none is announced twice or never. Null when there was
  /// no check yet, or only by a version that didn't keep these and didn't find artists with a space in their name.
  static Future<Map<String, String>?> _seen() async {
    try {
      final json = jsonDecode(await (await _file).readAsString()) as Map<String, dynamic>;
      if (json["seen"] case final Map<String, dynamic> seen) return seen.cast<String, String>();
    } catch (_) {
      // None yet.
    }
    return null;
  }

  /// Looks for shows by your top artists. New ones get a notification (if enabled). Returns all found, soonest first.
  static Future<List<Concert>> check({bool notify = true}) async {
    final settings = await loadSettings();
    final key = settings.apiKey;
    if (key == null) return [];
    final artists = topArtists(await ListeningLogService.load(forLearning: true), DateTime.now());
    final before = await saved();
    final found = <Concert>[];
    var failures = 0, answers = 0;
    for (final artist in artists) {
      final uri = Uri.parse(_api).replace(
        queryParameters: {
          "apikey": key,
          "keyword": artist,
          "classificationName": "music",
          "countryCode": settings.countryCode,
          if (settings.city != null) "city": settings.city!,
          "sort": "date,asc",
          "size": "20",
        },
      );
      List<Concert>? concerts;
      var refused = false;
      try {
        var response = await http.get(uri).timeout(const Duration(seconds: 15));
        if (response.statusCode == 429) {
          await Future<void>.delayed(busyRetry);
          response = await http.get(uri).timeout(const Duration(seconds: 15));
        }
        refused = response.statusCode == 401;
        if (response.statusCode == 200) {
          concerts = parse(jsonDecode(utf8.decode(response.bodyBytes)) as Map<String, dynamic>, artist);
        } else {
          _logger.info("Ticketmaster answered ${response.statusCode} for $artist");
        }
        answers++;
        failures = 0;
      } catch (e) {
        _logger.info("Couldn't look up $artist", e);
        // Several in a row, or everyone, is the connection: then there was no check.
        if (++failures == 3 || answers == 0 && failures == artists.length) rethrow;
      }
      if (refused) throw Exception("Ticketmaster didn't accept the API key");
      // What was found before still counts.
      found.addAll(concerts ?? before.where((concert) => concert.artist == artist));
      await Future<void>.delayed(betweenArtists);
    }
    final concerts = {for (final concert in found) concert.id: concert}.values.sortedBy((concert) => concert.date);

    final known = await _seen();
    final seen = {...?known};
    final file = await _file;
    // The very first check would announce everything at once; only later announcements are news.
    final announces = notify && settings.notify && known != null;
    final news = concerts.where((concert) => !seen.containsKey(concert.id)).toList();
    final announced = announces ? news.take(_mostAtOnce).toList() : <Concert>[];
    for (final concert in concerts) {
      // Also a new date for one that was postponed, so it isn't forgotten after the old one.
      if (!announces || seen.containsKey(concert.id)) seen[concert.id] = concert.date.toIso8601String();
    }
    final yesterday = DateTime.now().subtract(const Duration(days: 1)).toIso8601String();
    seen.removeWhere((id, date) => date.compareTo(yesterday) < 0);
    final checked = DateTime.now().millisecondsSinceEpoch;
    Future<void> save() => SafeFile.write(
      file,
      jsonEncode({
        "checked": checked,
        "concerts": [for (final concert in concerts) concert.toJson()],
        "seen": seen,
      }),
    );
    await save();
    for (final concert in announced) {
      // Only then: one that couldn't be announced comes with the next check.
      if (!await _notify(concert)) continue;
      seen[concert.id] = concert.date.toIso8601String();
      await save();
    }
    return concerts;
  }

  static Future<bool> _notify(Concert concert) async {
    try {
      final shown = await _channel.invokeMethod<bool>("concert", {
        "id": concert.id.hashCode & 0x7fffffff,
        "title": concert.artist,
        "text": [
          concert.name,
          [concert.venue, concert.city].nonNulls.join(", "),
          "${concert.date.day}-${concert.date.month}-${concert.date.year}",
        ].where((part) => part.isNotEmpty).join(" · "),
        "url": concert.url,
      });
      // Not while notifications are off: it's news once they're on.
      return shown ?? true;
    } catch (e) {
      _logger.warning("Couldn't announce ${concert.name}", e);
      return false;
    }
  }

  static Future<DateTime?> lastCheck() async {
    try {
      final file = await _file;
      if (!await file.exists()) return null;
      final json = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      return DateTime.fromMillisecondsSinceEpoch(json["checked"] as int);
    } catch (e) {
      return null;
    }
  }

  /// Checks now if it's been a while, and then every [checkEvery] while the app runs.
  static Future<void> initialize() async {
    Future<void> checkIfDue() async {
      final last = await lastCheck();
      if (last != null && DateTime.now().difference(last) < checkEvery) return;
      if ((await loadSettings()).apiKey == null) return;
      try {
        await check();
      } catch (e) {
        _logger.info("Concert check failed: $e");
      }
    }

    _timer?.cancel();
    _timer = Timer.periodic(const Duration(hours: 1), (_) => unawaited(checkIfDue()));
    await checkIfDue();
  }
}
