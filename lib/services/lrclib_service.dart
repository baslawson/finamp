import 'dart:convert';

import 'package:collection/collection.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/services/self_repair.dart';
import 'package:finamp/services/song_duplicates.dart';
import 'package:finamp/services/web_request_log.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';

/// LRCLIB lyrics for a track. Kept separate from the metadata so a slow LRCLIB never holds up playback info.
final lrclibLyricsProvider = FutureProvider.autoDispose.family<LyricDto?, BaseItemDto>((ref, item) async {
  final lyrics = await retryOnceConnected(ref, () => LrclibService.lookUp(item));
  // A failed lookup isn't kept, so playing the song again asks again.
  ref.keepAlive();
  return lyrics;
});

/// LRCLIB kept answering that it's too busy, even after the retries.
class _LrclibBusy implements Exception {
  const _LrclibBusy(this.statusCode);

  final int statusCode;

  @override
  String toString() => "LRCLIB returned $statusCode";
}

/// Fetches lyrics from LRCLIB (https://lrclib.net) for tracks the server has none for.
class LrclibService {
  LrclibService._();

  static final _logger = Logger("LrclibService");
  static const _headers = {"User-Agent": "Finamp+ (https://github.com/baslawson/finamp)"};

  /// The answers that mean LRCLIB is too busy right now, rather than that it has no lyrics.
  static const _busy = {502, 503, 504};

  /// How long to wait before each new try while LRCLIB is busy.
  @visibleForTesting
  static List<Duration> busyRetries = const [Duration(seconds: 2), Duration(seconds: 4)];

  /// Lyrics for [item], preferring synced ones, or null if LRCLIB has none. Throws if it couldn't be asked.
  static Future<LyricDto?> lookUp(BaseItemDto item) async {
    final title = item.name;
    final artists = artistsOf(item);
    if (title == null || artists.isEmpty) return null;

    try {
      final seconds = item.runTimeTicks == null ? null : item.runTimeTicks! ~/ 10000000;
      dynamic result;
      var artist = artists.first;
      try {
        for (artist in artists) {
          result = await _get("/api/get", {
            "track_name": title,
            "artist_name": artist,
            if (item.album != null) "album_name": item.album!,
            if (seconds != null) "duration": "$seconds",
          });
          if (result != null) break;
        }
      } on _LrclibBusy catch (e) {
        // A song LRCLIB hasn't cached can stay busy here while the search still answers.
        _logger.info("LRCLIB's exact match for '$title' stayed busy, searching instead: $e");
      }
      var sameTiming = true;
      if (result == null) {
        // The exact match needs the duration to be within a few seconds, so fall back to a search.
        for (artist in artists) {
          final matches = await _get("/api/search", {"track_name": title, "artist_name": artist});
          if (matches is! List || matches.isEmpty) continue;
          final best = bestMatch(matches.cast<Map<String, dynamic>>(), title, seconds);
          // Another artist's name can still have it timed.
          if (result != null && !best.sameTiming) continue;
          (match: result, :sameTiming) = best;
          if (sameTiming) break;
        }
      }
      if (result is! Map<String, dynamic> || result["instrumental"] == true) return null;

      final synced = sameTiming ? result["syncedLyrics"] as String? : null;
      final plain = result["plainLyrics"] as String?;
      final lines = synced != null && synced.trim().isNotEmpty
          ? parseLrc(synced)
          : plain?.split("\n").map((line) => LyricLine(text: line.trim())).toList();
      if (lines == null || lines.isEmpty) return null;
      _logger.fine("Got ${synced != null ? "synced" : "plain"} LRCLIB lyrics for '$title'");
      return LyricDto(
        metadata: LyricMetadata(title: title, artist: artist, isSynced: synced != null),
        lyrics: lines,
      );
    } catch (e) {
      _logger.warning("Failed to fetch LRCLIB lyrics for '$title'", e);
      rethrow;
    }
  }

  /// Who to look [item] up by: its own artist, then the album's, which can be a compilation's "Various Artists".
  @visibleForTesting
  static List<String> artistsOf(BaseItemDto item) => {
    ?item.artists?.firstOrNull,
    if (item.albumArtist case final artist? when artist.toLowerCase() != "various artists") artist,
  }.where((artist) => artist.trim().isNotEmpty).toList();

  /// Longer or shorter than this, and it's another recording: a live version, say, whose lines come at other times.
  static const _sameLength = 3;

  /// The one of LRCLIB's [matches] for a song of [seconds], and whether its lyrics are timed for that recording.
  @visibleForTesting
  static ({Map<String, dynamic> match, bool sameTiming}) bestMatch(
    List<Map<String, dynamic>> matches,
    String title,
    int? seconds,
  ) {
    bool synced(Map<String, dynamic> match) => (match["syncedLyrics"] as String?)?.trim().isNotEmpty ?? false;
    num off(Map<String, dynamic> match) =>
        seconds == null ? 0 : ((match["duration"] as num? ?? double.infinity) - seconds).abs();
    String titleOf(Map<String, dynamic> match) => (match["trackName"] ?? match["name"]) as String? ?? "";
    // "Hello" also finds "Hello Goodbye", which could be just as long.
    final wanted = versionlessTitle(title);
    bool otherTitle(Map<String, dynamic> match) => versionlessTitle(titleOf(match)) != wanted;
    // In LRCLIB's own order where there's no difference.
    final sorted = matches.sorted((a, b) {
      final byTitle = (otherTitle(a) ? 1 : 0) - (otherTitle(b) ? 1 : 0);
      return byTitle != 0 ? byTitle : off(a).compareTo(off(b));
    });
    final timed = sorted.where((match) => synced(match) && !otherTitle(match) && off(match) <= _sameLength).firstOrNull;
    if (timed != null) return (match: timed, sameTiming: true);
    final plain = sorted.where((match) => (match["plainLyrics"] as String?)?.trim().isNotEmpty ?? false).firstOrNull;
    return (match: plain ?? sorted.first, sameTiming: false);
  }

  /// The plain lyrics LRCLIB has for a song, or null.
  static Future<String?> plainLyrics(String title, String artist) async {
    try {
      final matches = await _get("/api/search", {"track_name": title, "artist_name": artist});
      if (matches is! List) return null;
      return matches.cast<Map<String, dynamic>>().map((match) => match["plainLyrics"] as String?).nonNulls.firstOrNull;
    } catch (e) {
      _logger.info("LRCLIB lookup of '$title' failed: $e");
      return null;
    }
  }

  static Future<dynamic> _get(String path, Map<String, String> query, {int retries = 0}) async {
    final url = Uri.https("lrclib.net", path, query);
    final response = await loggedWebRequest(
      _logger,
      "GET",
      url,
      () => http.get(url, headers: _headers).timeout(const Duration(seconds: 8)),
    );
    if (response.statusCode == 404) return null;
    if (_busy.contains(response.statusCode)) {
      if (retries >= busyRetries.length) throw _LrclibBusy(response.statusCode);
      // LRCLIB sheds load now and then; a delayed retry sometimes gets through.
      await Future<void>.delayed(busyRetries[retries]);
      return _get(path, query, retries: retries + 1);
    }
    if (response.statusCode != 200) throw Exception("LRCLIB returned ${response.statusCode}");
    return jsonDecode(utf8.decode(response.bodyBytes));
  }

  static final _lineTag = RegExp(r"\[(\d+):(\d+(?:\.\d+)?)\]");
  static final _wordTag = RegExp(r"<(\d+):(\d+(?:\.\d+)?)>");

  static int _ticks(String minutes, String seconds) =>
      ((int.parse(minutes) * 60 + double.parse(seconds)) * 10000000).round();

  /// Parses LRC, including enhanced LRC word timings (`<mm:ss.xx>`), into lyric lines with cues.
  static List<LyricLine> parseLrc(String lrc) {
    final lines = <LyricLine>[];
    for (final raw in lrc.split("\n")) {
      final tags = _lineTag.allMatches(raw).toList();
      if (tags.isEmpty) continue;
      final body = raw.substring(tags.last.end);

      final text = StringBuffer();
      final cues = <LyricLineCue>[];
      var position = 0;
      for (final word in _wordTag.allMatches(body)) {
        text.write(body.substring(position, word.start));
        if (cues.isNotEmpty) cues.last.endPosition = text.length;
        cues.add(LyricLineCue(position: text.length, start: _ticks(word.group(1)!, word.group(2)!)));
        position = word.end;
      }
      text.write(body.substring(position));
      final line = text.toString().trim();
      final leading = text.toString().length - text.toString().trimLeft().length;
      final shifted = [
        for (final cue in cues)
          if (cue.position - leading < line.length)
            LyricLineCue(
              position: (cue.position - leading).clamp(0, line.length),
              start: cue.start,
              endPosition: cue.endPosition == null ? null : (cue.endPosition! - leading).clamp(0, line.length),
            ),
      ];

      // A line can carry several timestamps when it repeats.
      for (final tag in tags) {
        lines.add(
          LyricLine(text: line, start: _ticks(tag.group(1)!, tag.group(2)!), cues: shifted.isEmpty ? null : shifted),
        );
      }
    }
    return lines..sort((a, b) => a.start!.compareTo(b.start!));
  }
}
