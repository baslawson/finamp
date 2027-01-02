import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/services/analyzer_service.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/listening_log_service.dart';
import 'package:finamp/services/queue_service.dart';
import 'package:finamp/services/radio_preferences.dart';
import 'package:finamp/services/radio_tuning.dart';
import 'package:finamp/services/safe_file.dart';
import 'package:finamp/services/self_repair.dart';
import 'package:finamp/services/skip_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:get_it/get_it.dart';
import 'package:logging/logging.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The mixes in the "For you" row on Home.
enum ForYouMix {
  /// Songs played a lot once, but not for a while.
  oldFavorites,

  /// Songs never played, that fit what's played now.
  newToYou,
}

/// Two mixes made for the listener, new ones each week.
class ForYouService {
  ForYouService._();

  static const sourceId = "forYou";
  static const mixSize = 40;

  /// With fewer songs than this, a mix isn't shown.
  static const atLeast = 15;

  /// How long ago an old favorite was last played, at least.
  static const forgottenAfter = Duration(days: 60);

  static final _logger = Logger("ForYouService");

  static const _shownKey = "forYouOnHome";

  /// Whether the row is on Home. Null until it's known.
  static final shown = ValueNotifier<bool?>(null);

  static Future<void> loadShown() async {
    try {
      shown.value ??= await SharedPreferencesAsync().getBool(_shownKey) ?? true;
    } catch (e) {
      _logger.info("Couldn't read whether For you is shown: $e");
      shown.value ??= true;
    }
  }

  static Future<void> show(bool show) async {
    shown.value = show;
    await SharedPreferencesAsync().setBool(_shownKey, show);
  }

  /// The Monday of the week [day] is in, which the mixes are kept under.
  static String weekOf(DateTime day) {
    final monday = DateTime(day.year, day.month, day.day - (day.weekday - DateTime.monday));
    return "${monday.year}-${"${monday.month}".padLeft(2, "0")}-${"${monday.day}".padLeft(2, "0")}";
  }

  @visibleForTesting
  static Future<File> Function() file = () async =>
      File("${(await getApplicationSupportDirectory()).path}/for_you.json");

  /// This week's mixes, made the first time they're asked for. When that fails, last week's do.
  static Future<Map<ForYouMix, List<BaseItemDto>>> load({DateTime? now}) async {
    final account = RadioPreferencesStore.scope;
    final week = weekOf(now ?? DateTime.now());
    final saved = await _read(account);
    if (saved != null && saved.week == week) {
      final mixes = await _tracks(saved.mixes);
      // Without any, there may be enough to make them from by now.
      if (mixes.isNotEmpty) return mixes;
    }
    try {
      final made = await _make(now ?? DateTime.now());
      // Of someone else, who logged in meanwhile.
      if (account != RadioPreferencesStore.scope) return {};
      final others = await _readAll();
      await SafeFile.write(
        await file(),
        jsonEncode({
          ...others,
          account: {
            "week": week,
            "mixes": {
              for (final MapEntry(:key, :value) in made.entries) key.name: [for (final track in value) track.id.raw],
            },
          },
        }),
      );
      return made;
    } catch (e) {
      if (saved == null || saved.mixes.isEmpty) rethrow;
      _logger.info("Couldn't make this week's mixes, so last time's are shown: $e");
      return _tracks(saved.mixes);
    }
  }

  static Future<({String week, Map<ForYouMix, List<String>> mixes})?> _read(String account) async {
    final saved = (await _readAll())[account];
    if (saved is! Map || saved["week"] is! String || saved["mixes"] is! Map) return null;
    final mixes = saved["mixes"] as Map;
    return (
      week: saved["week"] as String,
      mixes: {
        for (final mix in ForYouMix.values)
          if (mixes[mix.name] case final List<dynamic> ids) mix: ids.whereType<String>().toList(),
      },
    );
  }

  /// The mixes of everyone who uses the app on this phone, by account.
  static Future<Map<String, dynamic>> _readAll() async {
    try {
      return await SafeFile.readJson(await file(), (json) => json as Map<String, dynamic>) ?? {};
    } catch (e) {
      _logger.info("Couldn't read the mixes: $e");
      return {};
    }
  }

  static Future<Map<ForYouMix, List<BaseItemDto>>> _tracks(Map<ForYouMix, List<String>> mixes) async {
    final ids = {for (final mix in mixes.values) ...mix};
    if (ids.isEmpty) return {};
    final found = await GetIt.instance<JellyfinApiHelper>().getItems(itemIds: [for (final id in ids) BaseItemId(id)]);
    final byId = {for (final track in found ?? <BaseItemDto>[]) track.id.raw: track};
    return _enough({
      for (final MapEntry(:key, :value) in mixes.entries) key: [for (final id in value) ?byId[id]],
    });
  }

  static Map<ForYouMix, List<BaseItemDto>> _enough(Map<ForYouMix, List<BaseItemDto>> mixes) => {
    for (final MapEntry(:key, :value) in mixes.entries)
      if (value.length >= atLeast) key: value,
  };

  static Future<Map<ForYouMix, List<BaseItemDto>>> _make(DateTime now) async {
    // The log is the whole phone's.
    final account = ListeningLogService.shortFor(ListeningLogService.account());
    final listens = [
      for (final listen in await ListeningLogService.load(forLearning: true))
        if (listen.account == null || listen.account == account) listen,
    ];
    final random = Random();
    // Fails with what went wrong itself, so it's tried again once there's a connection.
    final [old, fresh] = await Future.wait([_oldFavorites(listens, now, random), _newToYou(listens, now, random)]);
    return _enough({ForYouMix.oldFavorites: old, ForYouMix.newToYou: fresh});
  }

  static Future<List<BaseItemDto>> _ask({
    String? sortBy,
    String? sortOrder,
    String? filters,
    List<BaseItemId>? genres,
    required int limit,
  }) async =>
      await GetIt.instance<JellyfinApiHelper>().getItems(
        parentItem: GetIt.instance<FinampUserHelper>().currentUser?.currentView,
        includeItemTypes: BaseItemDtoType.track.jellyfinName,
        recursive: true,
        sortBy: sortBy,
        sortOrder: sortOrder,
        filters: filters,
        genreFilters: genres,
        limit: limit,
      ) ??
      [];

  static Future<List<BaseItemDto>> _oldFavorites(List<ListenEntry> listens, DateTime now, Random random) async {
    final [played, favorites] = await Future.wait([
      _ask(sortBy: "PlayCount", sortOrder: "Descending", filters: "IsPlayed", limit: 1000),
      _ask(sortBy: "DatePlayed", sortOrder: "Ascending", filters: "IsFavorite,IsPlayed", limit: 200),
    ]);
    return _choose(forgotten({...played, ...favorites}, listens, now), random);
  }

  /// The weight of each of [tracks] that was played often, or is a favorite, and not lately: the more it was played,
  /// the more likely it's picked.
  @visibleForTesting
  static Map<BaseItemDto, double> forgotten(Iterable<BaseItemDto> tracks, List<ListenEntry> listens, DateTime now) {
    final since = now.subtract(forgottenAfter);
    final lately = {
      for (final listen in listens)
        if (listen.time.isAfter(since)) listen.trackId,
    };
    return {
      for (final track in tracks)
        if (track.userData case final data?)
          if (data.playCount >= 3 || data.isFavorite && data.playCount > 0)
            if (DateTime.tryParse(data.lastPlayedDate ?? "") case final last?)
              if (last.isBefore(since) && !lately.contains(track.id.raw)) track: sqrt(data.playCount),
    };
  }

  /// The songs played most in the last three months, most played first.
  @visibleForTesting
  static List<String> lovedLately(List<ListenEntry> listens, DateTime now) {
    final since = now.subtract(const Duration(days: 90));
    final counts = <String, int>{};
    for (final listen in listens) {
      if (listen.time.isAfter(since)) counts.update(listen.trackId, (count) => count + 1, ifAbsent: () => 1);
    }
    final ids = counts.keys.toList();
    final order = {for (final (index, id) in ids.indexed) id: index};
    return ids..sort((a, b) => counts[b] != counts[a] ? counts[b]! - counts[a]! : order[a]! - order[b]!);
  }

  static Future<List<BaseItemDto>> _newToYou(List<ListenEntry> listens, DateTime now, Random random) async {
    final api = GetIt.instance<JellyfinApiHelper>();
    final heard = {for (final listen in listens) listen.trackId};
    bool isNew(BaseItemDto track) => (track.userData?.playCount ?? 0) == 0 && !heard.contains(track.id.raw);

    // What sounds like the songs loved lately: the more of those it sounds like, the better.
    final alike = <String, double>{};
    if (await AnalyzerService.isConfigured()) {
      await Future.wait([
        for (final id in lovedLately(listens, now).take(8))
          () async {
            try {
              final similar = await AnalyzerService.similar(id, limit: 60);
              for (final (place, other) in similar.indexed) {
                alike.update(other, (score) => score + 1 / (1 + place / 20), ifAbsent: () => 1 / (1 + place / 20));
              }
            } catch (e) {
              _logger.info("Couldn't ask what a song sounds like: $e");
            }
          }(),
      ]);
    }
    final ids = alike.keys.where((id) => !heard.contains(id)).toList()..sort((a, b) => alike[b]!.compareTo(alike[a]!));
    final found = ids.isEmpty
        ? <BaseItemDto>[]
        : await api.getItems(itemIds: [for (final id in ids.take(200)) BaseItemId(id)]) ?? [];
    final weights = {
      for (final track in found)
        if (isNew(track)) track: alike[track.id.raw]!,
    };

    // And from the genres played most lately, which is all there is without the analyzer.
    if (weights.length < mixSize) {
      final counts = <String, int>{};
      for (final listen in listens.reversed.take(1000)) {
        for (final genre in listen.genres) {
          counts.update(genre, (count) => count + 1, ifAbsent: () => 1);
        }
      }
      final top = (counts.keys.toList()..sort((a, b) => counts[b]! - counts[a]!)).take(3).toSet();
      final genres = top.isEmpty
          ? <BaseItemDto>[]
          : await api.getItems(
                  parentItem: GetIt.instance<FinampUserHelper>().currentUser?.currentView,
                  includeItemTypes: BaseItemDtoType.genre.jellyfinName,
                ) ??
                [];
      final genreIds = [
        for (final genre in genres)
          if (top.contains(genre.name)) genre.id,
      ];
      if (genreIds.isNotEmpty) {
        for (final track in await _ask(sortBy: "Random", filters: "IsUnplayed", genres: genreIds, limit: 200)) {
          if (isNew(track)) weights.putIfAbsent(track, () => 0.2);
        }
      }
    }
    return _choose(weights, random);
  }

  /// A mix of the songs in [weights]: the heavier, the more likely it's in it, and often skipped ones less.
  static Future<List<BaseItemDto>> _choose(Map<BaseItemDto, double> weights, Random random) async {
    final chance = await SkipService.chanceToPlay();
    final byId = {for (final track in weights.keys) track.id.raw: track};
    // Each song draws a number, which a greater weight brings closer to 1.
    final drawn = {
      for (final id in byId.keys) id: pow(random.nextDouble(), 1 / max(weights[byId[id]]! * chance(id), 1e-9)),
    };
    final ranked = RadioTuning.rankByWeight(byId.keys.toList(), (id) => drawn[id]!.toDouble());
    return [for (final id in ranked.take(mixSize)) byId[id]!];
  }

  static Future<void> play(List<BaseItemDto> tracks, {required String name}) =>
      GetIt.instance<QueueService>().startPlayback(
        items: tracks,
        source: QueueItemSource.rawId(
          type: QueueItemSourceType.unknown,
          name: QueueItemSourceName(type: QueueItemSourceNameType.preTranslated, pretranslatedName: name),
          id: sourceId,
        ),
        order: FinampPlaybackOrder.linear,
      );
}

/// This week's mixes, or none offline.
final forYouProvider = FutureProvider<Map<ForYouMix, List<BaseItemDto>>>((ref) async {
  final user = ref.watch(FinampUserHelper.finampCurrentUserProvider.select((user) => user?.id));
  if (user == null || ref.watch(finampSettingsProvider.isOffline)) return {};
  return retryOnceConnected(ref, ForYouService.load);
});
