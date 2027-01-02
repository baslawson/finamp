import 'package:diacritic/diacritic.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/services/radio_preferences.dart';
import 'package:flutter/foundation.dart';
import 'package:logging/logging.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The playlists songs were last added to, to offer those first.
class RecentPlaylists {
  RecentPlaylists._();

  static const kept = 4;
  static const _key = "recentPlaylists_";

  /// The server and account they belong to: each keeps its own.
  @visibleForTesting
  static String Function() scope = () => RadioPreferencesStore.scope;

  /// Their ids, the last one first.
  static Future<List<String>> load() async {
    try {
      return await SharedPreferencesAsync().getStringList("$_key${scope()}") ?? [];
    } catch (e) {
      Logger("RecentPlaylists").warning("Couldn't read the recent playlists", e);
      return [];
    }
  }

  static Future<void> note(BaseItemId playlist) async {
    try {
      final others = (await load()).where((id) => id != playlist.raw);
      await SharedPreferencesAsync().setStringList("$_key${scope()}", [playlist.raw, ...others].take(kept).toList());
    } catch (e) {
      Logger("RecentPlaylists").warning("Couldn't keep the recent playlists", e);
    }
  }

  /// [playlists] split in those last used, the last one first, and the others as they were.
  static (List<BaseItemDto> recent, List<BaseItemDto> others) split(List<BaseItemDto> playlists, List<String> ids) {
    final byId = {for (final playlist in playlists) playlist.id.raw: playlist};
    final recent = [for (final id in ids) ?byId[id]];
    return (
      recent,
      [
        for (final playlist in playlists)
          if (!ids.contains(playlist.id.raw)) playlist,
      ],
    );
  }
}

/// Whether every word of [query] starts a word in one of [texts], whatever their accents and capitals.
bool findsWords(String query, Iterable<String?> texts) {
  final words = _words(texts.nonNulls.join(" "));
  return _words(query).every((wanted) => words.any((word) => word.startsWith(wanted)));
}

List<String> _words(String text) => removeDiacritics(text)
    .toLowerCase()
    .replaceAll(RegExp(r"[’'`]"), "")
    .split(RegExp(r"[^\p{L}\p{N}]+", unicode: true))
    .where((word) => word.isNotEmpty)
    .toList();
