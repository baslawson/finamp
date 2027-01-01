import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:collection/collection.dart';
import 'package:chopper/chopper.dart' show ChopperHttpException;
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/services/shuffle_randomness.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/artist_spacing.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/listening_preferences.dart';
import 'package:finamp/services/music_screen_provider.dart';
import 'package:finamp/services/queue_service.dart';
import 'package:finamp/services/safe_file.dart';
import 'package:finamp/services/skip_service.dart';
import 'package:finamp/services/played_recently.dart';
import 'package:finamp/services/server_health_guard.dart';
import 'package:finamp/services/settings_sync_service.dart';
import 'package:finamp/services/song_duplicates.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:get_it/get_it.dart';
import 'package:logging/logging.dart';
import 'package:path_provider/path_provider.dart';

/// How often a track has been played, as a smart playlist rule.
enum PlayCountRule { any, never, rarely, often }

enum SmartPlaylistOrder { random, mostPlayed, leastPlayed, newestRelease, oldestRelease, recentlyAdded }

/// Rules for a playlist that keeps itself up to date. Synced to a real Jellyfin playlist when [playlistId] is set.
class SmartPlaylist {
  SmartPlaylist({
    required this.id,
    required this.name,
    this.genres = const [],
    this.fromYear,
    this.toYear,
    this.playCount = PlayCountRule.any,
    this.favoritesOnly = false,
    this.leaveOutSkipped = true,
    this.order = SmartPlaylistOrder.random,
    this.size = 100,
    this.playlistId,
    this.userId,
    this.libraryId,
    this.lastSync,
  });

  final String id;
  String name;
  List<String> genres;
  int? fromYear;
  int? toYear;
  PlayCountRule playCount;
  bool favoritesOnly;
  bool leaveOutSkipped;
  SmartPlaylistOrder order;
  int size;
  String? playlistId;

  /// Whose it is, and [playlistId]: other accounts don't have that. Not known for those made before 1.6.110, or never
  /// filled in before 1.6.118.
  String? userId;

  /// The music library its songs come from. Not known until it's saved in 1.6.118 or later.
  String? libraryId;
  DateTime? lastSync;

  factory SmartPlaylist.fromJson(Map<String, dynamic> json) => SmartPlaylist(
    id: json["id"] as String,
    name: json["name"] as String,
    genres: (json["genres"] as List?)?.cast<String>() ?? const [],
    fromYear: json["fromYear"] as int?,
    toYear: json["toYear"] as int?,
    playCount: PlayCountRule.values.firstWhere(
      (rule) => rule.name == json["playCount"],
      orElse: () => PlayCountRule.any,
    ),
    favoritesOnly: json["favoritesOnly"] as bool? ?? false,
    leaveOutSkipped: json["leaveOutSkipped"] as bool? ?? true,
    order: SmartPlaylistOrder.values.firstWhere(
      (order) => order.name == json["order"],
      orElse: () => SmartPlaylistOrder.random,
    ),
    size: json["size"] as int? ?? 100,
    playlistId: json["playlistId"] as String?,
    userId: json["userId"] as String?,
    libraryId: json["libraryId"] as String?,
    lastSync: json["lastSync"] == null ? null : DateTime.fromMillisecondsSinceEpoch(json["lastSync"] as int),
  );

  Map<String, dynamic> toJson() => {
    "id": id,
    "name": name,
    "genres": genres,
    if (fromYear != null) "fromYear": fromYear,
    if (toYear != null) "toYear": toYear,
    "playCount": playCount.name,
    "favoritesOnly": favoritesOnly,
    "leaveOutSkipped": leaveOutSkipped,
    "order": order.name,
    "size": size,
    if (playlistId != null) "playlistId": playlistId,
    if (userId != null) "userId": userId,
    if (libraryId != null) "libraryId": libraryId,
    if (lastSync != null) "lastSync": lastSync!.millisecondsSinceEpoch,
  };

  /// Whether [user] has it as a real playlist.
  bool isSyncedFor(String? user) => playlistId != null && (userId == null || userId == user);

  void _takeSyncFrom(SmartPlaylist other) {
    playlistId = other.playlistId;
    userId = other.userId;
    lastSync = other.lastSync;
  }

  SmartPlaylist copy() => SmartPlaylist.fromJson(jsonDecode(jsonEncode(toJson())) as Map<String, dynamic>);
}

/// Smart playlists: rule-based playlists ("rock from the nineties I rarely play") that refresh themselves.
class SmartPlaylistService {
  SmartPlaylistService._();

  static final _logger = Logger("SmartPlaylistService");
  static const sourceId = "smartPlaylist";
  static const refreshEvery = Duration(hours: 20);

  /// How long the server may take for one step of a refresh: the next ones wait for it.
  static const _answerWait = Duration(minutes: 1);

  /// Longer, as one that's made after all wouldn't be known here, and the next refresh would make another.
  static const _createWait = Duration(minutes: 3);

  static Future<File> get _file async => File("${(await getApplicationSupportDirectory()).path}/smart_playlists.json");

  /// Changes to the file, and refreshes, each one at a time.
  static Future<void> _changes = Future.value(), _syncs = Future.value();

  static Future<List<SmartPlaylist>> load() async {
    try {
      return await _read();
    } catch (e) {
      _logger.warning("Couldn't read smart playlists", e);
      return [];
    }
  }

  /// Those of the account in use, and from before whose they are was kept.
  static Future<List<SmartPlaylist>> own() async {
    final user = GetIt.instance<FinampUserHelper>().currentUserId;
    return [
      for (final playlist in await load())
        if (playlist.userId == null || playlist.userId == user) playlist,
    ];
  }

  static Future<List<SmartPlaylist>> _read() async =>
      await SafeFile.readJson(
        await _file,
        (json) => [for (final rules in json as List<dynamic>) SmartPlaylist.fromJson(rules as Map<String, dynamic>)],
      ) ??
      [];

  static Future<void> _change(void Function(List<SmartPlaylist> all) edit) {
    final change = _changes.then((_) async {
      final all = await _read();
      edit(all);
      await SafeFile.write(await _file, jsonEncode([for (final playlist in all) playlist.toJson()]));
    });
    _changes = change.catchError((Object _) {});
    return change;
  }

  static SmartPlaylist? _find(List<SmartPlaylist> all, SmartPlaylist playlist) =>
      all.where((existing) => existing.id == playlist.id).firstOrNull;

  /// Saves the rules. Which Jellyfin playlist they fill stays as it's known now: a refresh can have changed it.
  static Future<void> save(SmartPlaylist playlist) => _change((all) {
    final existing = _find(all, playlist);
    if (existing != null) playlist._takeSyncFrom(existing);
    final user = GetIt.instance.isRegistered<FinampUserHelper>()
        ? GetIt.instance<FinampUserHelper>().currentUser
        : null;
    if (playlist.playlistId == null) playlist.userId ??= user?.id;
    // Of one that's gone it can't be filled.
    if (user != null && _libraryOf(playlist, user) == null && (playlist.userId == null || playlist.userId == user.id)) {
      playlist.libraryId = user.currentViewId?.raw;
    }
    _put(all, playlist);
  });

  /// The library [playlist] was made in, null if [user] doesn't have it or it isn't known.
  static BaseItemDto? _libraryOf(SmartPlaylist playlist, FinampUser user) =>
      playlist.libraryId == null ? null : user.views[BaseItemId(playlist.libraryId!)];

  static void _put(List<SmartPlaylist> all, SmartPlaylist playlist) {
    final index = all.indexWhere((existing) => existing.id == playlist.id);
    index < 0 ? all.add(playlist) : all[index] = playlist;
  }

  /// Forgets the rules. The Jellyfin playlist, if any, stays as it is.
  static Future<void> delete(SmartPlaylist playlist) =>
      _change((all) => all.removeWhere((existing) => existing.id == playlist.id));

  static bool matchesPlayCount(PlayCountRule rule, int plays) => switch (rule) {
    PlayCountRule.any => true,
    PlayCountRule.never => plays == 0,
    PlayCountRule.rarely => plays <= 3,
    PlayCountRule.often => plays >= 10,
  };

  static String? _sortBy(SmartPlaylistOrder order) => switch (order) {
    SmartPlaylistOrder.random => "Random",
    SmartPlaylistOrder.mostPlayed || SmartPlaylistOrder.leastPlayed => "PlayCount,SortName",
    SmartPlaylistOrder.newestRelease || SmartPlaylistOrder.oldestRelease => "PremiereDate,ProductionYear,SortName",
    SmartPlaylistOrder.recentlyAdded => "DateCreated,SortName",
  };

  static String _sortOrder(SmartPlaylistOrder order) => switch (order) {
    SmartPlaylistOrder.mostPlayed ||
    SmartPlaylistOrder.newestRelease ||
    SmartPlaylistOrder.recentlyAdded => "Descending",
    _ => "Ascending",
  };

  /// At most [limit] songs matching [playlist]'s play count, which takes asking on: in a large library the first ones
  /// may all be others.
  static Future<List<BaseItemDto>> _askOn(
    Future<List<BaseItemDto>> Function({int start, int? count}) ask,
    SmartPlaylist playlist,
    int limit,
  ) async {
    final count = max(limit, 500);
    final seen = <BaseItemId>{}, matching = <BaseItemDto>[];
    // At random each page is a new draw, which brings ever fewer new songs.
    for (var page = 0; page < 10 || playlist.order != SmartPlaylistOrder.random; page++) {
      final tracks = await ask(start: page * count, count: count);
      final known = seen.length;
      for (final track in tracks) {
        if (seen.add(track.id) && matchesPlayCount(playlist.playCount, track.userData?.playCount ?? 0)) {
          matching.add(track);
        }
      }
      if (tracks.length < count || seen.length == known || matching.length >= playlist.size * 2) break;
    }
    return matching.take(limit).toList();
  }

  /// All that's played often: the server can't pick those, but it can put them first.
  static Future<List<BaseItemDto>> _oftenPlayed(
    Future<List<BaseItemDto>> Function({int start, int? count, String? sortBy, String? sortOrder}) ask,
  ) async {
    const count = 500;
    final found = <BaseItemId, BaseItemDto>{};
    for (var page = 0; ; page++) {
      final known = found.length;
      final tracks = await ask(
        start: page * count,
        count: count,
        sortBy: _sortBy(SmartPlaylistOrder.mostPlayed),
        sortOrder: _sortOrder(SmartPlaylistOrder.mostPlayed),
      );
      for (final track in tracks) {
        if (matchesPlayCount(PlayCountRule.often, track.userData?.playCount ?? 0)) found[track.id] = track;
      }
      if (tracks.length < count || found.length == known) break;
      if (!matchesPlayCount(PlayCountRule.often, tracks.last.userData?.playCount ?? 0)) break;
    }
    return found.values.toList();
  }

  /// The most played [tracks] in another [order], as the server would give them.
  static List<BaseItemDto> _ordered(List<BaseItemDto> tracks, SmartPlaylistOrder order) => switch (order) {
    SmartPlaylistOrder.mostPlayed => tracks,
    SmartPlaylistOrder.leastPlayed => tracks.reversed.toList(),
    SmartPlaylistOrder.random => [...tracks]..shuffle(),
    SmartPlaylistOrder.oldestRelease => _byRelease(tracks),
    SmartPlaylistOrder.newestRelease => _byRelease(tracks).reversed.toList(),
    SmartPlaylistOrder.recentlyAdded => sortItems(tracks, SortBy.dateCreated, SortOrder.descending),
  };

  /// Oldest first. Many songs only have the year of their release.
  static List<BaseItemDto> _byRelease(List<BaseItemDto> tracks) {
    DateTime released(BaseItemDto track) =>
        DateTime.tryParse(track.premiereDate ?? "") ?? DateTime.utc(track.productionYear ?? 1);
    return tracks.sorted((a, b) {
      final time = released(a).compareTo(released(b));
      return time != 0 ? time : (a.nameForSorting ?? a.name ?? "").compareTo(b.nameForSorting ?? b.name ?? "");
    });
  }

  /// The tracks that currently match [playlist]'s rules, in its order.
  static Future<List<BaseItemDto>> tracks(SmartPlaylist playlist) async {
    final api = GetIt.instance<JellyfinApiHelper>();
    final user = GetIt.instance<FinampUserHelper>().currentUser;
    final library = user == null ? null : _libraryOf(playlist, user) ?? user.currentView;

    List<BaseItemId>? genreIds;
    if (playlist.genres.isNotEmpty) {
      final genres =
          await api.getItems(parentItem: library, includeItemTypes: BaseItemDtoType.genre.jellyfinName) ?? [];
      final wanted = playlist.genres.map((genre) => genre.toLowerCase()).toSet();
      genreIds = [
        for (final genre in genres)
          if (wanted.contains(genre.name?.toLowerCase())) genre.id,
      ];
      if (genreIds.isEmpty) return [];
    }
    final years = playlist.fromYear == null && playlist.toYear == null
        ? null
        : [for (var year = playlist.fromYear ?? 1900; year <= (playlist.toYear ?? DateTime.now().year); year++) year];

    // Play counts and skips are filtered here, so ask for more when they'll thin the results out.
    final filtered = playlist.playCount != PlayCountRule.any || playlist.leaveOutSkipped;
    final limit = filtered ? min(playlist.size * 4, 2000) : playlist.size;
    Future<List<BaseItemDto>> ask({
      int start = 0,
      int? count,
      String? sortBy,
      String? sortOrder,
      String? filters,
    }) async =>
        await api.getItems(
          parentItem: library,
          includeItemTypes: BaseItemDtoType.track.jellyfinName,
          recursive: true,
          genreFilters: genreIds,
          years: years,
          isFavorite: playlist.favoritesOnly ? true : null,
          filters: filters,
          sortBy: sortBy ?? _sortBy(playlist.order),
          sortOrder: sortOrder ?? _sortOrder(playlist.order),
          startIndex: start,
          limit: count ?? limit,
        ) ??
        [];
    final pool = switch (playlist.playCount) {
      PlayCountRule.any => await ask(),
      PlayCountRule.never => await ask(filters: "IsUnplayed"),
      PlayCountRule.rarely => await _askOn(ask, playlist, limit),
      PlayCountRule.often => _ordered(await _oftenPlayed(ask), playlist.order).take(limit).toList(),
    };
    final chance = playlist.leaveOutSkipped ? await SkipService.chanceToPlay() : null;
    await ListeningPreferences.ensureLoaded();
    await PlayedRecently.ensureLoaded();
    // One version of each song, chosen among the ones that may play, after leaving out heard ones: a left-out version
    // can link a heard one to another. Unplayable recordings go first, so whether all were heard counts playable ones.
    final matching = withoutDuplicateSongs(
      PlayedRecently.filter(
        await ServerHealthGuard.filter(
          pool
              .where(ListeningPreferences.permits)
              .where((track) => matchesPlayCount(playlist.playCount, track.userData?.playCount ?? 0))
              // Songs skipped again and again (less than a coin flip's chance in mixes) are left out.
              .where((track) => chance == null || chance(track.id.raw) >= 0.5)
              .toList(),
        ),
        // What was left out still links a heard song's versions.
        through: pool,
      ).tracks,
      through: pool,
    );
    return ArtistSpacing.order(
      ShuffleRandomness.order(
        playlist.order == SmartPlaylistOrder.random ? ShuffleRandomness.libraryOrder(matching) : matching,
        FinampSettingsHelper.finampSettings.shuffleRandomness,
      ),
      ArtistSpacing.artistKey,
      keepFirst: false,
      // Few artists, or one who dominates: their songs match all the same.
      dropUnavoidable: false,
    ).take(playlist.size).toList();
  }

  static Future<void> play(SmartPlaylist playlist, {List<BaseItemDto>? tracks}) async {
    final items = tracks ?? await SmartPlaylistService.tracks(playlist);
    if (items.isEmpty) return;
    await GetIt.instance<QueueService>().startPlayback(
      items: items,
      randomizeGenerated: false,
      source: QueueItemSource.rawId(
        type: QueueItemSourceType.unknown,
        name: QueueItemSourceName(type: QueueItemSourceNameType.preTranslated, pretranslatedName: playlist.name),
        id: sourceId,
      ),
      order: FinampPlaybackOrder.linear,
    );
  }

  /// Saves [playlist]'s rules, then creates or refreshes its Jellyfin playlist with the tracks matching now.
  /// Returns the track count, or null if it was deleted before its turn came.
  static Future<int?> sync(SmartPlaylist playlist) async {
    // As it is now: it can still be edited while this waits.
    final rules = playlist.copy();
    await save(rules);
    return _oneByOne(() async {
      // A refresh may have made another one since, or it's deleted.
      final existing = _find(await _read(), rules);
      if (existing == null) return null;
      rules._takeSyncFrom(existing);
      final count = await syncStep(rules);
      await _saveSync(rules);
      return count;
    });
  }

  /// Saves which Jellyfin playlist [playlist] fills. Rules edited or deleted meanwhile stay that way.
  static Future<void> _saveSync(SmartPlaylist playlist) =>
      _change((all) => _find(all, playlist)?._takeSyncFrom(playlist));

  static Future<T> _oneByOne<T>(Future<T> Function() action) {
    final result = _syncs.then((_) => action());
    _syncs = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  /// Without anyone asking ([automatic]), a playlist isn't emptied when nothing matches, nor made again when it may be
  /// another account's.
  @visibleForTesting
  static Future<int> syncStep(SmartPlaylist playlist, {bool automatic = false}) async {
    final api = GetIt.instance<JellyfinApiHelper>();
    final users = GetIt.instance<FinampUserHelper>();
    final user = users.currentUserId;
    final ids = [for (final track in await tracks(playlist).timeout(_answerWait)) track.id];
    if (automatic && ids.isEmpty) {
      _logger.info("Nothing matches a smart playlist now, so its songs stay");
      return 0;
    }
    void checkUser() {
      if (users.currentUserId != user) throw StateError("The active account changed.");
    }

    checkUser();
    var updated = false;
    if (playlist.isSyncedFor(user)) {
      try {
        await api
            .updatePlaylist(
              itemId: BaseItemId(playlist.playlistId!),
              newPlaylist: NewPlaylist(name: playlist.name, ids: ids),
            )
            .timeout(_answerWait);
        updated = true;
      } on ChopperHttpException catch (e) {
        // Anything else, like a lost connection, says nothing about whether it's still there.
        if (e.response.statusCode != 404 || (automatic && playlist.userId == null)) rethrow;
        _logger.info("A smart playlist was deleted on the server, making a new one");
      }
    }
    if (!updated) {
      checkUser();
      final created = await api
          .createNewPlaylist(
            NewPlaylist(name: playlist.name, userId: user, mediaType: "Audio", ids: ids, isPublic: false),
          )
          .timeout(_createWait);
      playlist.playlistId = created.id?.raw;
    }
    playlist
      ..userId = user
      ..lastSync = DateTime.now();
    return ids.length;
  }

  /// Refreshes the synced playlists that weren't refreshed for a while. Called at startup.
  static Future<void> refreshDue() async {
    for (final listed in await load()) {
      try {
        await _oneByOne(() async {
          // The rules as they are by now, not from before the other refreshes.
          final playlist = _find(await _read(), listed);
          final user = GetIt.instance<FinampUserHelper>().currentUserId;
          if (playlist == null || user == null || FinampSettingsHelper.finampSettings.isOffline) return;
          // Otherwise the name and songs from before would go back in, or a playlist that was deleted be made again.
          if (SettingsSyncService.instance.isPlaylistOutdated(playlist.id)) return;
          // The library it was made in is gone, or isn't known: the one selected now may be another.
          final account = GetIt.instance<FinampUserHelper>().currentUser!;
          if (_libraryOf(playlist, account) == null && (playlist.libraryId != null || account.views.length > 1)) return;
          final lastSync = playlist.lastSync;
          if (!playlist.isSyncedFor(user) || (lastSync != null && DateTime.now().difference(lastSync) < refreshEvery)) {
            return;
          }
          if (await syncStep(playlist, automatic: true) == 0) return;
          await _saveSync(playlist);
          _logger.info("Refreshed a smart playlist");
        });
      } catch (e) {
        _logger.warning("Couldn't refresh a smart playlist", e);
      }
    }
  }
}
