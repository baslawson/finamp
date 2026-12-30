import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/item_by_id_provider.dart';
import 'package:finamp/services/self_repair.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as path_helper;
import 'package:path_provider/path_provider.dart';

final _logger = Logger("HomeCache");

/// What Home showed last time, for the user logged in. Never fails: without a file there's just nothing in it.
final homeCacheProvider = FutureProvider<HomeCache>((ref) async {
  HomeCache? cache;
  ref.onDispose(() => cache?.close());
  try {
    final user = ref.watch(
      FinampUserHelper.finampCurrentUserProvider.select((user) => user == null ? null : "${user.serverId} ${user.id}"),
    );
    final directory = await getApplicationCacheDirectory();
    return cache = await HomeCache.open(File(path_helper.join(directory.path, "home.json")), user);
  } catch (e) {
    _logger.info("Opening Home without what it showed last: $e");
    return HomeCache.empty();
  }
});

/// The item to show on Home for [id], which is only needed for its name and such: the one saved from before, and only
/// asked for again once a day.
final homeItemProvider = Provider.autoDispose.family<BaseItemDto?, BaseItemId>((ref, id) {
  if (ref.watch(finampSettingsProvider.isOffline)) return ref.watch(itemByIdProvider(id)).valueOrNull;
  final opening = ref.watch(homeCacheProvider);
  final cache = opening.unwrapPrevious().valueOrNull; // not another user's, while this one's is opened
  if (cache == null) return opening.isLoading ? null : ref.watch(itemByIdProvider(id)).valueOrNull;
  final saved = cache.item(id);
  if (saved != null && saved.isRecent) return saved.item;
  final live = ref.watch(itemByIdProvider(id));
  if (live.valueOrNull case final item?) {
    cache.saveItem(item);
    return item;
  }
  // Gone from the server, rather than out of reach.
  if (live.hasError && !SelfRepair.canPass(live.error)) return null;
  return saved?.item;
});

/// The lists and items Home showed last time, so it opens with them instead of waiting for the server. Only to look at
/// until the new ones are there, and in the cache folder: it's no loss if the system clears it.
class HomeCache {
  HomeCache._(this._file, this._user);

  /// Keeps what it's given for as long as the app runs.
  @visibleForTesting
  HomeCache.empty() : this._(null, null);

  /// What [file] has for [user]; what it has for someone else is dropped, and everything if nobody is logged in.
  static Future<HomeCache> open(File file, String? user) async {
    if (user == null) {
      if (file.existsSync()) await file.delete();
      return HomeCache.empty();
    }
    final cache = HomeCache._(file, user);
    if (!file.existsSync()) return cache;
    try {
      final json = await _read(file.path);
      if (json["version"] != _version || json["user"] != user) return cache;
      (json["lists"] as Map<String, dynamic>).forEach(
        (key, saved) => cache._lists[key] = _Saved.fromJson(saved as Map),
      );
      (json["items"] as Map<String, dynamic>).forEach(
        (key, saved) => cache._items[key] = _Saved.fromJson(saved as Map),
      );
    } catch (e) {
      _logger.warning("Couldn't read what Home showed last: $e", e);
    }
    return cache;
  }

  static const _version = 1;

  /// More than anyone has on Home, so what was taken off it goes at some point.
  @visibleForTesting
  static const maxLists = 20, maxItems = 60;

  static const _recent = Duration(days: 1);

  /// Collects the changes of an app start, which come together.
  @visibleForTesting
  static Duration writeAfter = const Duration(seconds: 3);

  final File? _file;
  final String? _user;
  final _lists = <String, _Saved>{}, _items = <String, _Saved>{};
  final _taken = <String>{};
  Timer? _write;
  bool _closed = false;

  /// The key of the list of [of] in [library], sorted and filtered by [sort].
  static String listKey(String of, BaseItemId? library, SortAndFilterConfiguration sort) => [
    of,
    library?.raw ?? "",
    sort.sortBy.name,
    sort.sortOrder.name,
    ...sort.filters.map((filter) {
      final extras = filter.extras;
      return "${filter.type.name}=${extras is BaseItemDto ? extras.id.raw : extras ?? ""}";
    }).toList()..sort(),
  ].join("|");

  /// What the list of [key] showed last, or null if that's nothing.
  List<BaseItemDto>? list(String key) {
    final items = _lists[key]?.items;
    return items == null || items.isEmpty ? null : items;
  }

  /// The same for a list in random order, which has no newer version to wait for: the first time it's this one, and
  /// after that null, for new ones.
  List<BaseItemDto>? takeRandom(String key) => _taken.add(key) ? list(key) : null;

  void saveList(String key, List<BaseItemDto> items) => _save(_lists, key, items, maxLists);

  ({BaseItemDto item, bool isRecent})? item(BaseItemId id) {
    final saved = _items[id.raw], item = saved?.items.firstOrNull;
    if (item == null) return null;
    final age = DateTime.now().difference(saved!.at);
    return (item: item, isRecent: !age.isNegative && age < _recent);
  }

  void saveItem(BaseItemDto item) => _save(_items, item.id.raw, [item], maxItems);

  void _save(Map<String, _Saved> to, String key, List<BaseItemDto> items, int max) {
    // The newest last, so the first are the ones to drop.
    to.remove(key);
    to[key] = _Saved(DateTime.now(), items);
    while (to.length > max) {
      to.remove(to.keys.first);
    }
    if (_file == null || _closed) return;
    _write ??= Timer(writeAfter, () => unawaited(write()));
  }

  /// Writes it to its file, once any write before it is done.
  @visibleForTesting
  Future<void> write() {
    _write?.cancel();
    _write = null;
    return _written = _written.then((_) => _writeNow());
  }

  Future<void> _written = Future.value();

  Future<void> _writeNow() async {
    final file = _file;
    if (file == null || _closed) return;
    final path = file.path;
    try {
      final json = {
        "version": _version,
        "user": _user,
        "lists": _lists.map((key, saved) => MapEntry(key, saved.toJson())),
        "items": _items.map((key, saved) => MapEntry(key, saved.toJson())),
      };
      await _writeAside(json, "$path.part");
      // Someone else may have logged in meanwhile.
      if (_closed) return;
      await File("$path.part").rename(path);
    } catch (e) {
      _logger.warning("Couldn't save what Home shows: $e", e);
    }
  }

  // Both on their own, so the isolate is only sent what it needs.
  static Future<Map<String, dynamic>> _read(String path) =>
      Isolate.run(() async => jsonDecode(await File(path).readAsString()) as Map<String, dynamic>);

  static Future<void> _writeAside(Map<String, Object?> json, String path) =>
      Isolate.run(() => File(path).writeAsString(jsonEncode(json), flush: true));

  /// Stops saving, as another user is logged in or none.
  void close() {
    _closed = true;
    _write?.cancel();
    _write = null;
  }
}

class _Saved {
  _Saved(this.at, List<BaseItemDto> items) : _given = items, _read = null;

  _Saved.fromJson(Map<dynamic, dynamic> json)
    : at = DateTime.fromMillisecondsSinceEpoch(json["at"] as int),
      _given = null,
      _read = json["items"] as List;

  final DateTime at;
  final List<BaseItemDto>? _given;
  final List<dynamic>? _read;

  late final List<BaseItemDto> items = _given ?? _decode(_read!);

  static List<BaseItemDto> _decode(List<dynamic> items) {
    try {
      return [for (final item in items) BaseItemDto.fromJson(item as Map<String, dynamic>)];
    } catch (e) {
      _logger.warning("Couldn't read a list Home showed last: $e", e);
      return const [];
    }
  }

  Map<String, Object?> toJson() => {
    "at": at.millisecondsSinceEpoch,
    // Favorites and plays are left out: an old one would look like the current one.
    "items": _read ?? [for (final item in _given!) item.toJson(setOffline: false)..remove("UserData")],
  };
}
