import 'package:collection/collection.dart';
import 'package:diacritic/diacritic.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/network_status.dart';
import 'package:flutter/foundation.dart';
import 'package:get_it/get_it.dart';
import 'package:logging/logging.dart';

/// A song from outside the library, e.g. from another service's playlist.
class SongRef {
  const SongRef({required this.title, required this.artist});

  final String title;

  /// One or more artists, as the source wrote them ("A, B" or "A & B feat. C").
  final String artist;

  @override
  String toString() => "$artist – $title";
}

/// Finds songs from elsewhere in the Jellyfin library, tolerating the usual differences in how titles and artists
/// are written ("(feat. X)", "- Remastered 2011", "&" versus ",").
class LibraryMatcher {
  LibraryMatcher._();

  static final _logger = Logger("LibraryMatcher");

  /// Lower-cased [title] without accents, featured artists, version suffixes, brackets and punctuation.
  static String normalizeTitle(String title) => _clean(_plain(title), and: " and ", apostrophe: "");

  /// [text] without accents, to compare. Not to search with: Jellyfin does that itself, and keeps an "ß".
  static String _plain(String text) => removeDiacritics(text.replaceAll("ß", "ss").replaceAll("ẞ", "SS"));

  static String _clean(String title, {required String and, required String apostrophe}) => title
      // Accents written as characters of their own.
      .replaceAll(RegExp(r"[\u0300-\u036f]"), "")
      .toLowerCase()
      .replaceAll(RegExp(r"[(\[].*?[)\]]"), " ")
      .replaceAll(
        RegExp(r"\s+-\s+.*(remaster|version|edit|mix|live|mono|stereo|demo|acoustic|feat).*$", caseSensitive: false),
        " ",
      )
      .replaceAll(RegExp(r"\b(feat|ft|featuring)\b.*$"), " ")
      .replaceAll("&", and)
      .replaceAll(RegExp(r"[’'`]"), apostrophe)
      .replaceAll(RegExp(r"[^\p{L}\p{N}]+", unicode: true), " ")
      .trim();

  /// What to search Jellyfin for to find [title], one after the other until something fits. Jellyfin keeps names with
  /// spaces for punctuation ("don t stop me now", "rock roll"), and a search has to be written the same.
  @visibleForTesting
  static List<String> searchTerms(String title) {
    final [asStored, ...others] = spellings(title);
    // Jellyfin matches the start of words, so fall back to fewer words for long titles.
    return {asStored, asStored.split(" ").take(3).join(" "), ...others}.toList();
  }

  /// The ways Jellyfin may have kept [name]: "&" here may be "and" there, and the other way round.
  static List<String> spellings(String name) {
    final withAnd = _clean(name, and: " and ", apostrophe: " ");
    final withoutAnd = withAnd.split(" ").where((word) => word != "and").join(" ");
    final all = {
      _clean(name, and: " ", apostrophe: " "),
      withAnd,
      withoutAnd,
    }.where((term) => term.isNotEmpty).toList();
    return all.isEmpty ? [name] : all;
  }

  /// The individual artists in [artist], normalized.
  static Set<String> splitArtists(String artist) => _plain(artist)
      .toLowerCase()
      .split(RegExp(r",|;|&|\band\b|\bx\b|\bfeat\.?|\bft\.?|\bfeaturing\b|\bwith\b|/"))
      .map((name) => name.replaceAll(RegExp(r"^the\s+"), "").replaceAll(RegExp(r"[^\p{L}\p{N}]+", unicode: true), ""))
      .where((name) => name.isNotEmpty)
      .toSet();

  /// How well [track] fits [song], from 0 (no match) up; 0 unless both title and an artist match.
  static double score(SongRef song, BaseItemDto track) {
    final wanted = normalizeTitle(song.title);
    final title = normalizeTitle(track.name ?? "");
    if (wanted.isEmpty || title.isEmpty) return 0;
    final double titleScore = title == wanted
        ? 1.0
        : (title.startsWith(wanted) || wanted.startsWith(title))
        ? 0.7
        : 0.0;
    if (titleScore == 0) return 0;

    final wantedArtists = splitArtists(song.artist);
    final trackArtists = {
      ...splitArtists(track.albumArtist ?? ""),
      for (final artist in track.artists ?? <String>[]) ...splitArtists(artist),
    };
    if (wantedArtists.isEmpty) return titleScore * 0.8;
    if (wantedArtists.intersection(trackArtists).isEmpty) return 0;
    // Prefer studio versions over live recordings and remixes when there's a choice.
    final variant = RegExp(r"\b(live|remix|karaoke|instrumental|demo)\b", caseSensitive: false);
    final penalty = variant.hasMatch(track.name ?? "") && !variant.hasMatch(song.title) ? 0.2 : 0.0;
    return titleScore - penalty;
  }

  /// How long a search waits before trying once more without a connection.
  @visibleForTesting
  static Duration retryAfter = const Duration(seconds: 2);

  /// The best library track for [song], or null when the library has none. Throws when there's no connection, as that
  /// says nothing about the library.
  static Future<BaseItemDto?> find(SongRef song) async {
    final api = GetIt.instance<JellyfinApiHelper>();
    final library = GetIt.instance<FinampUserHelper>().currentUser?.currentView;
    final cleaned = normalizeTitle(song.title);
    if (cleaned.isEmpty) return null;
    Future<List<BaseItemDto>> search(String term) async =>
        await api.getItems(
          parentItem: library,
          includeItemTypes: BaseItemDtoType.track.jellyfinName,
          searchTerm: term,
          recursive: true,
          limit: 40,
        ) ??
        [];
    for (final term in searchTerms(song.title)) {
      try {
        List<BaseItemDto> results;
        try {
          results = await search(term);
        } catch (e) {
          if (!NetworkStatus.isNetworkFailure(e)) rethrow;
          await Future<void>.delayed(retryAfter);
          results = await search(term);
        }
        final best = results
            .map((track) => (track: track, score: score(song, track)))
            .where((candidate) => candidate.score >= 0.5)
            .sortedBy<num>((candidate) => -candidate.score)
            .firstOrNull;
        if (best != null) return best.track;
      } catch (e) {
        if (NetworkStatus.isNetworkFailure(e)) rethrow;
        _logger.info("Searching for $song failed: $e");
      }
    }
    return null;
  }

  /// Matches [songs] in parallel, keeping their order. [onProgress] gets the number done so far.
  static Future<List<BaseItemDto?>> findAll(List<SongRef> songs, {void Function(int done)? onProgress}) async {
    final results = List<BaseItemDto?>.filled(songs.length, null);
    var done = 0;
    for (final batch in songs.indexed.slices(6)) {
      await Future.wait([
        for (final (index, song) in batch)
          find(song).then((track) {
            results[index] = track;
            onProgress?.call(++done);
          }),
      ]);
    }
    return results;
  }
}
