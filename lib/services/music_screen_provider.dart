import 'dart:async';

import 'package:collection/collection.dart';
import 'package:finamp/extensions/list.dart';
import 'package:finamp/models/music_models.dart';
import 'package:finamp/services/artist_content_provider.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:get_it/get_it.dart';
import 'package:infinite_scroll_pagination/infinite_scroll_pagination.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

import '../models/finamp_models.dart';
import '../models/jellyfin_models.dart';
import 'downloads_service.dart';
import 'finamp_settings_helper.dart';
import 'item_by_id_provider.dart';
import 'jellyfin_api_helper.dart';
import 'home_cache.dart';
import 'music_providers.dart';
import 'self_repair.dart';

part 'music_screen_provider.g.dart';

const musicScreenPageSize = 100;
const homeScreenSectionItemLimit = 25;

@riverpod
class PagedContent extends _$PagedContent {
  List<int> _pageSizes = [];
  List<ProviderBase<AsyncValue<Object?>>> _dependencies = [];

  /// Whether the pages last shown were the downloads, and from which library.
  ({bool offline, BaseItemId? library})? _shownFrom;

  /// Whether old pages are on show: those from before while the downloads list is rebuilt, or what Home showed last
  /// time while the new ones are loaded.
  bool _showingOld = false;

  /// Whether what Home showed last time is on show for want of anything newer, as the server is out of reach.
  bool _fellBack = false;

  /// What Home showed last time, for the user logged in now: not another's while theirs is opened.
  HomeCache? get _homeCache => ref.watch(homeCacheProvider).unwrapPrevious().valueOrNull;

  @override
  PagingState<int, FinampDisplayableOrPlayable> build(FinampDisplayable<FinampDisplayableOrPlayable> request) {
    switch (request) {
      case FinampUnpagedDisplayable():
        return _buildUnpaged(request);
      case FinampPagedPlayable<FinampPlayableDto>():
        return _buildPaged(request);
      case UnavailableHomeSectionPlayable():
        return PagingState(pages: [], keys: [], isLoading: false, hasNextPage: false, error: null);
    }
  }

  /// The old pages, still on show but marked as loading while the downloads list is rebuilt ([reloading]), or null
  /// when they can't be: not shown from the downloads, or shown from somewhere other than [from].
  PagingState<int, FinampDisplayableOrPlayable>? _keepOld(bool reloading, ({bool offline, BaseItemId? library}) from) {
    final shown = stateOrNull;
    if (reloading && from.offline && from == _shownFrom && shown?.pages != null) {
      _showingOld = true;
      return shown!.copyWith(isLoading: true);
    }
    _showingOld = false;
    _shownFrom = from;
    return null;
  }

  PagingState<int, FinampDisplayableOrPlayable> _buildUnpaged(FinampUnpagedDisplayable request) {
    if (_pageSizes.isEmpty) {
      return PagingState(pages: null, keys: null, isLoading: false, hasNextPage: true, error: null);
    }
    // Home shows the first of them, and keeps those for the next time.
    final forHome =
        request is FinampPlayableDto &&
        _pageSizes.first == homeScreenSectionItemLimit &&
        !ref.watch(finampSettingsProvider.isOffline);
    final homeKey = forHome ? _unpagedHomeKey(request as FinampPlayableDto) : null;
    final homeCache = forHome ? _homeCache : null;
    final random = request is FinampSortable && (request as FinampSortable).sortConfig.sortBy == SortBy.random;
    bool showingSaved = false;
    final provider = getChildrenProvider(item: request);
    final watched = ref.watch(provider);
    final page = watched.unwrapPrevious();

    List<FinampDisplayableOrPlayable>? output;
    bool isLoading = false;
    bool hasNextPage = true;
    Object? error;

    if (page is AsyncData) {
      if (page.value != null) {
        output = page.value!;
        hasNextPage = false;
        if (homeKey != null && homeCache != null) {
          final shown = page.value!.take(homeScreenSectionItemLimit).whereType<FinampPlayableDto>();
          homeCache.saveList(homeKey, [for (final child in shown) child.item]);
        }
      }
    } else if (page is AsyncLoading) {
      /*if (page.value != null) {
          pages.add(page.value!);
          keys.add(offset);
          if (page.value!.length < pageSize) {
            hasNextPage = false;
          }
        }*/
      isLoading = true;
    } else if (page is AsyncError) {
      error = page.error;
    }
    if (output != null) {
      _fellBack = false;
    } else if (homeKey != null && (!random || error != null || _fellBack)) {
      // Not for a random order that's still loading: it would be shuffled under the finger.
      output = homeCache?.list(homeKey)?.map(FinampPlayableDto.fromItem).toList();
      showingSaved = output != null && isLoading;
      if (error != null) _fellBack = output != null;
    }

    _dependencies = [provider];

    final library = switch (request) {
      Artist() => request.library.resolve(ref),
      _ => null,
    };
    final old = _keepOld(watched.isReloading, (offline: ref.watch(finampSettingsProvider.isOffline), library: library));
    if (old != null) return old;
    _showingOld = showingSaved;

    return PagingState<int, FinampDisplayableOrPlayable>(
      pages: output == null ? null : [output],
      keys: output == null ? null : [0],
      isLoading: isLoading,
      hasNextPage: hasNextPage,
      error: error,
    );
  }

  PagingState<int, FinampDisplayableOrPlayable> _buildPaged(FinampPagedPlayable<FinampPlayableDto> request) {
    final List<List<FinampDisplayableOrPlayable>> pages = [];
    final List<int> keys = [];
    final List<LoadHomeSectionItemsProvider> providers = [];
    bool isLoading = false;
    bool hasNextPage = true;
    Object? error;

    final MusicScreenPlayable musicRequest;
    switch (request) {
      case Genre<FinampPlayableDto>():
        musicRequest = request.getMusicScreenRequest();
      case MusicScreenPlayable<FinampPlayableDto>():
        musicRequest = request;
    }

    final from = (
      offline:
          ref.watch(finampSettingsProvider.isOffline) ||
          musicRequest.sortConfig.filters.any((x) => x.type == ItemFilterType.isFullyDownloaded),
      library: musicRequest.library.resolve(ref),
    );
    bool reloading = false;
    bool showingSaved = false;
    // The server draws every page of a random order anew, so they have songs in common.
    final drawn = !from.offline && musicRequest.sortConfig.sortBy == SortBy.random ? <BaseItemId>{} : null;
    int offset = 0;
    for (int i = 0; i < _pageSizes.length; i++) {
      final provider = loadHomeSectionItemsProvider(request: musicRequest, startIndex: offset, limit: _pageSizes[i]);
      providers.add(provider);

      final watched = ref.watch(provider);
      reloading |= watched.isReloading;
      final page = watched.unwrapPrevious();

      if (page is AsyncData) {
        if (page.value != null) {
          final items = [
            for (final item in page.value!)
              if (drawn?.add(item.id) ?? true) FinampPlayableDto.fromItem(item),
          ];
          pages.add(items);
          keys.add(offset);
          if (page.value!.length < _pageSizes[i] || (drawn != null && items.isEmpty)) {
            hasNextPage = false;
          }
        }
      } else if (page is AsyncLoading) {
        /*if (page.value != null) {
          pages.add(page.value!);
          keys.add(offset);
          if (page.value!.length < pageSize) {
            hasNextPage = false;
          }
        }*/
        isLoading = true;
      } else if (page is AsyncError) {
        error = page.error;
      }
      // What Home showed last time, until there's something newer. Not for a random order that's still loading: it has
      // nothing newer, only others, see [loadHomeSectionItems].
      if (page is AsyncData) {
        if (i == 0) _fellBack = false;
      } else if (i == 0 &&
          !from.offline &&
          _pageSizes[i] == homeScreenSectionItemLimit &&
          (page is AsyncError || _fellBack || musicRequest.sortConfig.sortBy != SortBy.random)) {
        final saved = _homeCache?.list(_homeKey(musicRequest, from.library));
        if (saved != null) {
          pages.add(saved.map(FinampPlayableDto.fromItem).toList());
          keys.add(offset);
          if (saved.length < _pageSizes[i]) hasNextPage = false;
          showingSaved = page is AsyncLoading;
          if (page is AsyncError) {
            // These are all there is: what follows on the server now may not go with them.
            _fellBack = true;
            hasNextPage = false;
            break;
          }
        }
      }
      offset += _pageSizes[i];
    }

    // Refreshing the pages also rebuilds the offline list they're cut from.
    _dependencies = [...providers, offlineHomeSectionItemsProvider(musicRequest)];

    // The downloads list being rebuilt because the downloads changed: keep showing all of the old pages until every new
    // one is ready, or the list would jump back to the top. Not across a switch of mode or library, nor a refresh,
    // which start again from loading; marked as loading meanwhile so nothing plays from the old pages.
    // Kept while this is, even with no pages loaded during a refresh, so a random order isn't lost and shuffled again.
    if (from.offline) ref.listen(offlineHomeSectionItemsProvider(musicRequest), (_, _) {});
    final old = _keepOld(reloading, from);
    if (old != null) return old;
    _showingOld = showingSaved;

    return PagingState<int, FinampDisplayableOrPlayable>(
      pages: pages.isEmpty ? null : pages,
      keys: keys.isEmpty ? null : keys,
      isLoading: isLoading,
      hasNextPage: hasNextPage,
      error: error,
    );
  }

  String _unpagedHomeKey(FinampPlayableDto of) => HomeCache.listKey(
    [BaseItemDtoType.fromItem(of.item).name, of.item.id.raw, if (of is Artist) of.type.name].join(" "),
    of is Artist ? _libraryIdOf(ref, of.library) : null,
    of is FinampSortable ? (of as FinampSortable).sortConfig : SortAndFilterConfiguration.defaultSort,
  );

  void newPage({int pageSize = musicScreenPageSize}) {
    if (!state.isLoading) {
      _pageSizes.add(pageSize);
      ref.invalidateSelf();
    }
  }

  void fetchHomeScreenItems() {
    // The pagination tends to generate multiple requests at once, so block all but the initial one.  The exception is
    // while loading the first, undersized page, we allow a second request through immediately to potentially finish
    // loading a proper page's worth faster.
    Future<void>.microtask(() {
      if (_pageSizes.isEmpty) {
        _pageSizes.add(homeScreenSectionItemLimit);
        ref.invalidateSelf();
      }
    });
  }

  /// Refetches the loaded pages without changing how many are loaded.
  void reload() {
    for (final provider in _dependencies) {
      ref.invalidate(provider);
    }
  }

  /// [byHand]: pulled to refresh, so a random order is shuffled afresh; not for one after a download is deleted.
  void refresh({bool byHand = false}) {
    _pageSizes = [];
    final musicRequest = switch (request) {
      Genre<FinampPlayableDto> genre => genre.getMusicScreenRequest(),
      MusicScreenPlayable<FinampPlayableDto> screen => screen,
      _ => null,
    };
    if (byHand && musicRequest != null && ref.exists(_reshuffleProvider(musicRequest))) {
      ref.read(_reshuffleProvider(musicRequest).notifier).state++;
    }
    // And the random orders of an artist's lists, kept apart from the pages'.
    if (byHand) ref.read(artistReshufflesProvider.notifier).state++;
    ref.invalidateSelf();
    // Delay invalidation of page providers until after we stop depending on them
    // to avoid immediate rebuild of all.
    final oldProviders = _dependencies;
    _dependencies = [];
    listenSelf((_, _) {
      for (var provider in oldProviders) {
        ref.invalidate(provider);
      }
      switch (request) {
        case FinampPlayableDto item:
          ref.invalidate(itemByIdProvider(item.item.id));
        case MusicScreenPlayable<FinampPlayableDto> library:
          final libraryId = library.library.resolve(ref);
          if (libraryId != null && ref.exists(itemByIdProvider(libraryId))) {
            try {
              ref.read(itemByIdProvider(libraryId));
            } catch (_) {
              ref.invalidate(itemByIdProvider(libraryId));
            }
          }
        case LatestQueues():
        case PrecalculatedPlayable():
        case UnavailableHomeSectionPlayable():
          break;
      }
    });
  }

  void retry() {
    // What these are made from, where it's that which failed.
    SelfRepair.instance.retryNow();
    for (var provider in _dependencies) {
      // Reading one that isn't there would make it, such as the offline list while online.
      if (ref.exists(provider) && ref.read(provider).hasError) {
        ref.invalidate(provider);
      }
    }
    switch (request) {
      case FinampPlayableDto item:
        ref.invalidate(itemByIdProvider(item.item.id));
      case MusicScreenPlayable<FinampPlayableDto> library:
        final libraryId = library.library.resolve(ref);
        if (libraryId != null && ref.exists(itemByIdProvider(libraryId))) {
          try {
            ref.read(itemByIdProvider(libraryId));
          } catch (_) {
            ref.invalidate(itemByIdProvider(libraryId));
          }
        }
      case LatestQueues():
      case PrecalculatedPlayable():
      case UnavailableHomeSectionPlayable():
        break;
    }
  }

  Future<void> _newPagesShown() {
    final shown = Completer<void>();
    final sub = GetIt.instance<ProviderContainer>().listen(pagedContentProvider(request), (_, _) {
      if (!_showingOld && !shown.isCompleted) shown.complete();
    }, fireImmediately: true);
    return shown.future.whenComplete(sub.close);
  }

  /// The request, when its list is the downloads, listed in full by [offlineHomeSectionItemsProvider]; else null.
  MusicScreenPlayable? get offlineRequest {
    final musicRequest = switch (request) {
      Genre<FinampPlayableDto> genre => genre.getMusicScreenRequest(),
      MusicScreenPlayable<FinampPlayableDto> screen => screen,
      _ => null,
    };
    if (musicRequest == null) return null;
    final offline =
        ref.read(finampSettingsProvider.isOffline) ||
        musicRequest.sortConfig.filters.any((x) => x.type == ItemFilterType.isFullyDownloaded);
    return offline ? musicRequest : null;
  }

  (List<FinampDisplayableOrPlayable>, Future<List<FinampDisplayableOrPlayable>>?) loadSlice(
    int startingIndex,
    int limit,
  ) {
    // capture local request for type casting
    final request = this.request;
    // Reading the state first brings it up to date, and with it whether the old pages are on show.
    final current = state;
    if (_showingOld) {
      // The old pages are only on show: wait for the new ones rather than play what may since have been removed.
      return (
        [],
        _newPagesShown().then((_) async {
          final (items, more) = loadSlice(startingIndex, limit);
          return [...items, ...?(await more)];
        }),
      );
    }
    // TODO wait for current active loads to complete.  Do error response?
    final preCached = current.items ?? [];
    // hasNextPage should always be false if we have any items from a non-pagable, but lets make extra sure.
    final doLoads = current.hasNextPage && (request is! FinampUnpagedDisplayable || preCached.isEmpty);

    final queueEndTarget = startingIndex + limit;
    if (preCached.length >= queueEndTarget) {
      return (preCached.slice(startingIndex, queueEndTarget), null);
    }
    List<FinampDisplayableOrPlayable> items = [];
    if (startingIndex < preCached.length) {
      items = preCached.slice(startingIndex);
    }

    if (!doLoads) {
      return (items, null);
    }

    final loadStartOffset = startingIndex + items.length;
    final loadSize = queueEndTarget - loadStartOffset;

    // TODO break request up into pages?
    newPage(pageSize: loadSize);

    ProviderSubscription? sub;
    Completer<List<FinampDisplayableOrPlayable>?> waitForPage = Completer();
    sub = GetIt.instance<ProviderContainer>().listen<PagingState<int, FinampDisplayableOrPlayable>>(
      pagedContentProvider(request),
      (_, value) {
        if (!value.isLoading) {
          waitForPage.complete(value.items);
          sub?.close();
        }
      },
    );
    return (
      items,
      Future.sync(() async {
        final fullPage = await waitForPage.future ?? [];
        return fullPage.safeSliceByLength(startingIndex + items.length, limit);
      }),
    );
  }
}

@riverpod
Future<List<BaseItemDto>?> loadHomeSectionItems(
  Ref ref, {
  required MusicScreenPlayable request,
  required int startIndex,
  required int limit,
}) async {
  // If the fully downloaded filter is active, just use the offline items.
  if (ref.watch(finampSettingsProvider.isOffline) ||
      request.sortConfig.filters.where((x) => x.type == ItemFilterType.isFullyDownloaded).isNotEmpty) {
    return loadHomeSectionItemsOffline(ref: ref, request: request, startIndex: startIndex, limit: limit);
  }

  final opening = ref.watch(homeCacheProvider.future);
  return retryOnceConnected(ref, () async {
    // Only Home asks for this many, and keeps what it shows for the next time.
    final forHome = startIndex == 0 && limit == homeScreenSectionItemLimit;
    if (!forHome) {
      return (await _fetchMusicScreenPageOnline(ref, request: request, startIndex: startIndex, limit: limit)).items;
    }
    final key = _homeKey(request, _libraryIdOf(ref, request.library));
    if (request.sortConfig.sortBy == SortBy.random) {
      final ready = (await opening).takeRandom(key);
      if (ready != null) {
        ref.read(_nextRandomProvider(request).future).ignore();
        return ready;
      }
    }
    final items = (await _fetchMusicScreenPageOnline(
      ref,
      request: request,
      startIndex: startIndex,
      limit: limit,
    )).items;
    if (items != null) (await opening).saveList(key, items);
    return items;
  });
}

/// The library [library] stands for, watched on its own: the rest of the user changes without the lists doing so.
BaseItemId? _libraryIdOf(Ref ref, LibraryId library) => library == currentLibraryPlaceholder
    ? ref.watch<BaseItemId?>(FinampUserHelper.finampCurrentUserProvider.select((user) => user?.currentViewId))
    : library.resolve(ref);

String _homeKey(MusicScreenPlayable request, BaseItemId? library) =>
    HomeCache.listKey(request.tab.name, library, request.sortConfig);

/// Gets another selection of [request], in random order, for Home to open with next time.
final _nextRandomProvider = FutureProvider.autoDispose.family<void, MusicScreenPlayable>((ref, request) async {
  final untilDone = ref.keepAlive();
  try {
    final key = _homeKey(request, _libraryIdOf(ref, request.library));
    final cache = await ref.watch(homeCacheProvider.future);
    final result = await _fetchMusicScreenPageOnline(
      ref,
      request: request,
      startIndex: 0,
      limit: homeScreenSectionItemLimit,
    );
    if (result.items case final items?) cache.saveList(key, items);
  } finally {
    untilDone.close();
  }
});

/// Total item count for [request], ignoring pagination. CarPlay uses this to
/// decide whether a view needs the letter picker.
@riverpod
Future<int> musicScreenItemCount(Ref ref, MusicScreenPlayable request) async {
  // Fully-downloaded-filtered requests serve offline items, so count those
  if (ref.watch(finampSettingsProvider.isOffline) ||
      request.sortConfig.filters.where((x) => x.type == ItemFilterType.isFullyDownloaded).isNotEmpty) {
    final items = await ref.watch(offlineHomeSectionItemsProvider(request).future);
    return items?.length ?? 0;
  }

  final result = await _fetchMusicScreenPageOnline(ref, request: request, startIndex: 0, limit: 1);
  return result.totalRecordCount;
}

/// Shared online fetch backing both [loadHomeSectionItems] and
/// [musicScreenItemCount] - same request, same behaviour as the main UI.
Future<QueryResult_BaseItemDto> _fetchMusicScreenPageOnline(
  Ref ref, {
  required MusicScreenPlayable request,
  required int startIndex,
  required int limit,
}) async {
  final jellyfinApiHelper = GetIt.instance<JellyfinApiHelper>();

  final BaseItemId? libraryId;
  if (request.library == allLibraryPlaceholder) {
    libraryId = null;
  } else if (request.library == currentLibraryPlaceholder) {
    final nullableLibraryId = ref.watch<BaseItemId?>(
      FinampUserHelper.finampCurrentUserProvider.select((value) => value?.currentView?.id),
    );
    if (nullableLibraryId == null) {
      return QueryResult_BaseItemDto(totalRecordCount: 0, startIndex: 0, items: []);
    } else {
      libraryId = nullableLibraryId;
    }
  } else {
    libraryId = request.library as BaseItemId;
  }

  // TODO refactor so we only need to provide the id?
  BaseItemDto? library;
  if (libraryId != null) {
    // Usually one of the user's own, which are known without asking for it first.
    library =
        ref.read(FinampUserHelper.finampCurrentUserProvider)?.views[libraryId] ??
        await ref.watch(itemByIdProvider(libraryId).future);
    if (library == null) {
      return QueryResult_BaseItemDto(totalRecordCount: 0, startIndex: 0, items: []);
    }
  }

  final genreFilter = request.sortConfig.filters.firstWhereOrNull((x) => x.type == ItemFilterType.genreFilter);
  final artistFilter = request.sortConfig.filters.firstWhereOrNull((x) => x.type == ItemFilterType.artistFilter);
  final searchFilter = request.sortConfig.filters.firstWhereOrNull((x) => x.type == ItemFilterType.searchTerm);

  final tabArtistType = switch (request.tab) {
    ContentType.albumArtists => ArtistType.albumArtist,
    ContentType.performingArtists => ArtistType.artist,
    _ => null,
  };

  final artistType = artistFilter != null ? ref.watch(finampSettingsProvider.defaultArtistType) : tabArtistType;

  final letterFilter = request.sortConfig.filters.firstWhereOrNull((x) => x.type == ItemFilterType.startsWithCharacter);
  final letter = letterFilter?.extraString;
  return jellyfinApiHelper.getItemsWithTotalRecordCount(
    libraryFilter: library?.id,
    parentItem: request.tab == ContentType.playlists ? null : (artistFilter?.extraBaseItem ?? library),
    includeItemTypes: [request.tab.itemType?.jellyfinName].join(","),
    sortBy: request.sortConfig.sortBy.jellyfinName(request.tab),
    sortOrder: request.sortConfig.sortOrder.toString(),
    searchTerm: searchFilter?.extraString.trim(),
    filters: request.sortConfig.filters
        .map(
          (filter) => switch (filter.type) {
            ItemFilterType.isFavorite => "IsFavorite",
            ItemFilterType.isFullyDownloaded => null, // only applicable for offline mode
            ItemFilterType.startsWithCharacter => null, // handled via nameStartsWith/nameLessThan below
            ItemFilterType.genreFilter => null,
            ItemFilterType.artistFilter => null,
            ItemFilterType.searchTerm => null,
            ItemFilterType.isUnplayed => "IsUnplayed",
          },
        )
        .nonNulls
        .join(","),
    startIndex: request.sortConfig.sortBy == SortBy.random ? 0 : startIndex,
    limit: limit,
    isFavorite: JellyfinApiHelper.getIsFavoriteFilter(request.tab, request.sortConfig.filters),
    //(widget.tabContentType.itemType == BaseItemDtoType.genre &&
    //    sortAndFilterConfig.filters.any((filter) => filter.type == ItemFilterType.isFavorite))
    //     ? true
    //    : null,
    artistType: artistType,
    genreFilter: genreFilter?.extraBaseItem.id,
    // "#" follows jellyfin-web and maps to NameLessThan=A, so names sorting after "z" are missed.
    nameStartsWith: letter == null || letter == "#" ? null : letter,
    nameLessThan: letter == "#" ? "A" : null,
  );
}

Future<List<BaseItemDto>?> loadHomeSectionItemsOffline({
  required Ref ref,
  required MusicScreenPlayable request,
  int startIndex = 0,
  int limit = 10,
}) async {
  final items = await ref.watch(offlineHomeSectionItemsProvider(request).future);
  if (items == null) return null;
  return items.skip(startIndex).take(limit).toList();
}

/// The full offline list for a request, built and sorted once and shared by each of its pages and its count. Built
/// again for every page, a large library was read and sorted once per page, and a random order shuffled differently
/// each time, so songs repeated or went missing from page to page.
/// It's built again when the downloads change; a random order keeps its place, with anything new shuffled in at the end.
/// Only a refresh by hand ([PagedContent.refresh] with byHand) shuffles it afresh.
final offlineHomeSectionItemsProvider = FutureProvider.autoDispose.family<List<BaseItemDto>?, MusicScreenPlayable>((
  ref,
  request,
) async {
  final previous = ref.state.valueOrNull;
  final shuffle = ref.watch(_reshuffleProvider(request));
  ref.watch(downloadsChangedProvider);
  final items = await _buildHomeSectionItemsOffline(ref: ref, request: request);
  if (items == null) return items;
  final keep = previous != null && _shuffledAt[previous] == shuffle && request.sortConfig.sortBy == SortBy.random;
  final shown = keep ? keepRandomOrder(previous, items) : items;
  _shuffledAt[shown] = shuffle;
  return shown;
});

/// Something downloaded changed. Watched by what lists the downloads, so it's listed again.
final downloadsChangedProvider = StreamProvider.autoDispose<void>(
  (ref) => GetIt.instance<DownloadsService>().catalogChanges,
);

/// How many times a list has been refreshed by hand, so its random order is shuffled afresh.
final _reshuffleProvider = StateProvider.autoDispose.family<int, MusicScreenPlayable>((ref, request) => 0);

/// The [_reshuffleProvider] count each offline list was shuffled at.
final _shuffledAt = Expando<int>();

/// [shuffled] in the order of [previous] as far as it goes: the items still there where they were, then the new ones.
@visibleForTesting
List<BaseItemDto> keepRandomOrder(List<BaseItemDto> previous, List<BaseItemDto> shuffled) {
  final byId = {for (final item in shuffled) item.id: item};
  final kept = [for (final item in previous) ?byId.remove(item.id)];
  return [...kept, ...shuffled.where((item) => byId.containsKey(item.id))];
}

/// Builds the full (unpaginated) offline item list for [request], including
/// in-memory letter filtering. Used by [offlineHomeSectionItemsProvider].
Future<List<BaseItemDto>?> _buildHomeSectionItemsOffline({
  required Ref ref,
  required MusicScreenPlayable request,
}) async {
  final downloadsService = GetIt.instance<DownloadsService>();

  List<DownloadStub> offlineItems;
  List<BaseItemDto> items;

  final searchFilter = request.sortConfig.filters.firstWhereOrNull((x) => x.type == ItemFilterType.searchTerm);
  final genreFilter = request.sortConfig.filters.firstWhereOrNull((x) => x.type == ItemFilterType.genreFilter);
  final artistFilter = request.sortConfig.filters.firstWhereOrNull((x) => x.type == ItemFilterType.artistFilter);

  BaseItemId? libraryId;
  if (request.library == allLibraryPlaceholder) {
    libraryId = null;
  } else if (request.library == currentLibraryPlaceholder) {
    libraryId = ref.watch<BaseItemId?>(
      FinampUserHelper.finampCurrentUserProvider.select((value) => value?.currentView?.id),
    );
    if (libraryId == null) {
      return [];
    }
  } else {
    libraryId = request.library as BaseItemId;
  }

  //FIXME this seems to also return metadata-only albums which don't have any downloaded children
  if (request.tab == ContentType.tracks && artistFilter != null) {
    final artistType = ref.watch(finampSettingsProvider.defaultArtistType);
    items = await ref.watch(
      getArtistTracksProvider(
        artist: artistFilter.extraBaseItem,
        libraryFilter: libraryId,
        genreFilter: genreFilter?.extraBaseItem.id,
        filterOfflineArtistType: artistType,
      ).future,
    );
  } else {
    if (request.tab == ContentType.tracks) {
      // tracks are not stored as collections, so we need to get them differently
      offlineItems = await downloadsService.getAllTracks(
        nameFilter: searchFilter?.extraString.trim(),
        viewFilter: libraryId,
        nullableViewFilters: ref.watch(finampSettingsProvider.showDownloadsWithUnknownLibrary),
        onlyFavorites: request.sortConfig.filters.any((filter) => filter.type == ItemFilterType.isFavorite),
        genreFilter: genreFilter?.extraBaseItem.id,
      );
    } else {
      offlineItems = await downloadsService.getAllCollections(
        nameFilter: searchFilter?.extraString.trim(),
        includeItemTypes: [request.tab.itemType ?? BaseItemDtoType.album], //FIXME support allowing multiple types
        // TODO use the filter config for this instead of global(several places)?
        // Might need to refactor sortconfig into some preexising providers to eliminate direct global setting usage
        fullyDownloaded: ref.watch(finampSettingsProvider.onlyShowFullyDownloaded),
        viewFilter: libraryId,
        childViewFilter: [ContentType.albums, ContentType.playlists].contains(request.tab) ? null : libraryId,
        nullableViewFilters: ref.watch(finampSettingsProvider.showDownloadsWithUnknownLibrary),
        onlyFavorites: request.sortConfig.filters.any((filter) => filter.type == ItemFilterType.isFavorite),
        infoForType: switch (request.tab) {
          ContentType.albumArtists => BaseItemDtoType.album,
          ContentType.performingArtists => BaseItemDtoType.track,
          _ => null,
        },
        genreFilter: request.tab == ContentType.playlists ? null : genreFilter?.extraBaseItem.id,
      );
    }

    items = offlineItems.map((e) => e.baseItem).nonNulls.toList();
  }

  final letterFilter = request.sortConfig.filters.firstWhereOrNull((x) => x.type == ItemFilterType.startsWithCharacter);
  if (letterFilter != null) {
    items = items.where((item) => letterBucketOf(item) == letterFilter.extraString).toList();
  }

  var sortBy = request.sortConfig.sortBy;
  // PlayCount and Last Played are not representative in Offline Mode
  // so we disable it and overwrite it with the Sort Name if it was selected
  if (sortBy == SortBy.playCount || sortBy == SortBy.datePlayed) {
    sortBy = SortBy.sortName;
  }
  // A copy, as it sorts in place and the list may be shared, such as an artist's cached tracks, and so the last one built.
  items = sortItems(List.of(items), sortBy, request.sortConfig.sortOrder);

  // Playlists use different genreIds due to their cross-library functionality.
  // In Online Mode, the api still returns correct data, but in Offline Mode,
  // we only have genres with their "libraryId" but playlists with their
  // "cross-library-genreIds", so we won't get any results. Therefore,
  // we have to load all playlists and manually filter by genreName.

  if (items.isNotEmpty && genreFilter != null && request.tab == ContentType.playlists) {
    items = filterItemsByGenreName(items, genreFilter.extraBaseItem);
  }

  return items;
}

/// Buckets [item] to "A".."Z" or "#" by the first character of its
/// [BaseItemDto.nameForSorting]. The letters CarPlay shows come from
/// `_groupItemsIntoSections`, so the two must agree on every item.
String letterBucketOf(BaseItemDto item) {
  final name = item.nameForSorting ?? item.name ?? "";
  final letter = name.isNotEmpty ? name[0].toUpperCase() : "#";
  return RegExp(r'[A-Z]').hasMatch(letter) ? letter : "#";
}

List<BaseItemDto> sortItems(List<BaseItemDto> itemsToSort, SortBy? sortBy, SortOrder? sortOrder) {
  if (sortBy == SortBy.random) {
    itemsToSort.shuffle();
  } else {
    // Worked out once for each item: comparing thousands of songs asks for them a hundred thousand times.
    final names = Map<BaseItemDto, String?>.identity();
    if ((sortBy ?? SortBy.sortName) == SortBy.sortName) {
      for (final item in itemsToSort) {
        names[item] = item.nameForSorting;
      }
    }
    itemsToSort.sort((a, b) {
      switch (sortBy ?? SortBy.sortName) {
        case SortBy.sortName:
          final (nameA, nameB) = (names[a], names[b]);
          if (nameA == null || nameB == null) {
            // Returning 0 is the same as both being the same
            return 0;
          } else {
            return nameA.compareTo(nameB);
          }
        case SortBy.album:
          if (a.album == null || b.album == null) {
            return 0;
          } else {
            return a.album!.compareTo(b.album!);
          }
        case SortBy.albumArtist:
          if (a.albumArtist == null || b.albumArtist == null) {
            return 0;
          } else {
            return a.albumArtist!.compareTo(b.albumArtist!);
          }
        case SortBy.artist:
          if (a.artists == null || b.artists == null) {
            return 0;
          } else {
            return a.artists!.sortedBy((e) => e).join(", ").compareTo(b.artists!.sortedBy((e) => e).join(", "));
          }
        case SortBy.communityRating:
          if (a.communityRating == null || b.communityRating == null) {
            return 0;
          } else {
            return a.communityRating!.compareTo(b.communityRating!);
          }
        case SortBy.criticRating:
          if (a.criticRating == null || b.criticRating == null) {
            return 0;
          } else {
            return a.criticRating!.compareTo(b.criticRating!);
          }
        case SortBy.datePlayed:
          final dateA = a.userData?.lastPlayedDate == null
              ? null
              : DateTime.tryParse(a.userData!.lastPlayedDate!.trim());
          final dateB = b.userData?.lastPlayedDate == null
              ? null
              : DateTime.tryParse(b.userData!.lastPlayedDate!.trim());
          if (dateA == null && dateB == null) return 0;
          if (dateA == null) return -1;
          if (dateB == null) return 1;
          return dateA.compareTo(dateB);
        case SortBy.dateCreated:
          final dateA = a.dateCreated == null ? null : DateTime.tryParse(a.dateCreated!.trim());
          final dateB = b.dateCreated == null ? null : DateTime.tryParse(b.dateCreated!.trim());
          if (dateA == null && dateB == null) return 0;
          if (dateA == null) return -1;
          if (dateB == null) return 1;
          return dateA.compareTo(dateB);
        case SortBy.premiereDate:
          final dateA = a.premiereDate == null ? null : DateTime.tryParse(a.premiereDate!.trim());
          final dateB = b.premiereDate == null ? null : DateTime.tryParse(b.premiereDate!.trim());
          if (dateA == null && dateB == null) return 0;
          if (dateA == null) return -1;
          if (dateB == null) return 1;
          return dateA.compareTo(dateB);
        case SortBy.playCount:
          if (a.userData?.playCount == null || b.userData?.playCount == null) {
            return 0;
          } else {
            return a.userData!.playCount.compareTo(b.userData!.playCount);
          }
        case SortBy.runtime:
          if (a.runTimeTicks == null || b.runTimeTicks == null) {
            return 0;
          } else {
            return a.runTimeTicks!.compareTo(b.runTimeTicks!);
          }
        case SortBy.productionYear:
          final dateA = a.productionYear;
          final dateB = b.productionYear;
          if (dateA == null && dateB == null) return 0;
          if (dateA == null) return -1;
          if (dateB == null) return 1;
          return dateA.compareTo(dateB);
        case SortBy.inAlbumOrPlaylist:
          // sort by ParentIndexNumber, then IndexNumber, then SortName
          final parentIndexCompare = (a.parentIndexNumber ?? 0).compareTo(b.parentIndexNumber ?? 0);
          if (parentIndexCompare != 0) return parentIndexCompare;
          final indexCompare = (a.indexNumber ?? 0).compareTo(b.indexNumber ?? 0);
          if (indexCompare != 0) return indexCompare;
          return (a.sortName ?? "").compareTo(b.sortName ?? "");
        case SortBy.budget:
        case SortBy.revenue:
        case SortBy.defaultOrder:
          return 0;
        case SortBy.random:
          throw UnsupportedError(
            "SortBy.random is handled outside this switch as per-comparison logic does not produce a good shuffle",
          );
      }
    });
  }

  return sortOrder == SortOrder.descending ? itemsToSort.reversed.toList() : itemsToSort;
}

// TODO / NOTE: Legacy Way of sorting artist tracks. New function is sortTracksLikeAlbums (see below)
// Left in for comparison because we did not finally decide yet how we should sort the Play Artist tracks.
//
// This function helps to sort artist tracks in order they appear in the album list
// There are scenarios where cached provider-data might return a shuffled resultset, I guess,
// so this function should definitely sort all artist tracks always the same
List<BaseItemDto> sortArtistTracks(List<BaseItemDto> items) {
  int compareNullable<T extends Comparable<dynamic>>(T? a, T? b, {bool nullsFirst = false}) {
    if (a == null && b == null) return 0;
    if (a == null) return nullsFirst ? -1 : 1;
    if (b == null) return nullsFirst ? 1 : -1;
    return a.compareTo(b);
  }

  int compareAlbum(String? a, String? b) {
    if (a == null && b == null) return 0;
    if (a == null) return 1;
    if (b == null) return -1;

    final numRegex = RegExp(r'^(\d+)');
    final matchA = numRegex.firstMatch(a);
    final matchB = numRegex.firstMatch(b);

    if (matchA != null && matchB != null) {
      final numA = int.tryParse(matchA.group(1)!);
      final numB = int.tryParse(matchB.group(1)!);
      if (numA != null && numB != null) {
        final cmp = numA.compareTo(numB);
        if (cmp != 0) return cmp;
      }
    }
    // fallback to normal string comparison
    return a.compareTo(b);
  }

  items.sort((a, b) {
    // 1. PremiereDate
    final dateA = a.premiereDate == null ? null : DateTime.tryParse(a.premiereDate!.trim());
    final dateB = b.premiereDate == null ? null : DateTime.tryParse(b.premiereDate!.trim());
    final dateCompare = compareNullable<DateTime>(dateA, dateB, nullsFirst: true);
    if (dateCompare != 0) return dateCompare;
    // 2. Album (numbers first)
    final albumCompare = compareAlbum(a.album, b.album);
    if (albumCompare != 0) return albumCompare;
    // 3. ParentIndexNumber
    final parentIndexCompare = compareNullable<int>(a.parentIndexNumber, b.parentIndexNumber);
    if (parentIndexCompare != 0) return parentIndexCompare;
    // 4. IndexNumber
    final indexCompare = compareNullable<int>(a.indexNumber, b.indexNumber);
    if (indexCompare != 0) return indexCompare;
    // 5. SortName
    return compareNullable<String>(a.sortName, b.sortName);
  });

  return items;
}

// This function applies an album-targeted SortAndFilterConfiguration to tracks.
// It keeps albums as a whole in tact so that the internal album order is preserved.
/// [seed]: for a random order, one that stays put while the seed does, as for an artist's lists.
List<BaseItemDto> sortTracksLikeAlbums(List<BaseItemDto> tracks, SortAndFilterConfiguration config, {int? seed}) {
  int compareNullable<T extends Comparable<dynamic>>(T? a, T? b, {bool nullsFirst = false}) {
    if (a == null && b == null) return 0;
    if (a == null) return nullsFirst ? -1 : 1;
    if (b == null) return nullsFirst ? 1 : -1;
    return a.compareTo(b);
  }

  int compareAlbumName(String? a, String? b) {
    if (a == null && b == null) return 0;
    if (a == null) return 1;
    if (b == null) return -1;

    final numRegex = RegExp(r'^(\d+)');
    final matchA = numRegex.firstMatch(a);
    final matchB = numRegex.firstMatch(b);

    if (matchA != null && matchB != null) {
      final numA = int.tryParse(matchA.group(1)!);
      final numB = int.tryParse(matchB.group(1)!);

      if (numA != null && numB != null) {
        final cmp = numA.compareTo(numB);
        if (cmp != 0) return cmp;
      }
    }

    return a.compareTo(b);
  }

  int albumRuntime(List<BaseItemDto> album) => album.fold(0, (sum, track) => sum + (track.runTimeTicks ?? 0));

  final modifier = config.sortOrder == SortOrder.descending ? -1 : 1;

  // 1. Group tracks by AlbumId
  final Map<String, List<BaseItemDto>> albumGroups = {};

  for (final track in tracks) {
    final key = track.albumId?.raw ?? track.id.raw;
    albumGroups.putIfAbsent(key, () => []).add(track);
  }

  // 2. Sort tracks inside every album (always ascending)
  for (final albumTracks in albumGroups.values) {
    albumTracks.sort((a, b) {
      final disc = compareNullable<int>(a.parentIndexNumber, b.parentIndexNumber);

      if (disc != 0) return disc;

      final track = compareNullable<int>(a.indexNumber, b.indexNumber);

      if (track != 0) return track;

      return compareNullable<String>(a.sortName ?? a.name, b.sortName ?? b.name);
    });
  }

  // 3. Sort the albums
  final albums = albumGroups.values.toList();

  if (config.sortBy == SortBy.random && seed != null) {
    int rank(List<BaseItemDto> album) => Object.hash(seed, album.first.albumId?.raw ?? album.first.id.raw);
    albums.sort((a, b) => rank(a).compareTo(rank(b)));
  } else if (config.sortBy == SortBy.random) {
    albums.shuffle();
  } else {
    albums.sort((albumA, albumB) {
      final a = albumA.first;
      final b = albumB.first;

      switch (config.sortBy) {
        case SortBy.sortName:
          return compareAlbumName(a.album ?? a.name, b.album ?? b.name) * modifier;

        case SortBy.albumArtist:
          return compareNullable<String>(a.albumArtist, b.albumArtist) * modifier;

        case SortBy.premiereDate:
        case SortBy.productionYear:
          final dateA = a.premiereDate == null ? null : DateTime.tryParse(a.premiereDate!.trim());
          final dateB = b.premiereDate == null ? null : DateTime.tryParse(b.premiereDate!.trim());

          final cmp = compareNullable<DateTime>(dateA, dateB, nullsFirst: true);
          if (cmp != 0) return cmp * modifier;

          return compareAlbumName(a.album, b.album) * modifier;

        case SortBy.dateCreated:
          final dateA = a.dateCreated == null ? null : DateTime.tryParse(a.dateCreated!.trim());
          final dateB = b.dateCreated == null ? null : DateTime.tryParse(b.dateCreated!.trim());

          final cmp = compareNullable<DateTime>(dateA, dateB);
          if (cmp != 0) return cmp * modifier;

          return compareAlbumName(a.album, b.album) * modifier;

        case SortBy.runtime:
          final cmp = compareNullable<int>(albumRuntime(albumA), albumRuntime(albumB));
          if (cmp != 0) return cmp * modifier;

          return compareAlbumName(a.album, b.album) * modifier;

        default:
          return compareAlbumName(a.album ?? a.name, b.album ?? b.name) * modifier;
      }
    });
  }

  // 4. Flatten back into a track list
  return albums.expand((album) => album).toList();
}

List<BaseItemDto> filterItemsByGenreName(List<BaseItemDto> items, BaseItemDto genreFilter) {
  if (genreFilter.name == null) return [];

  return items.where((item) {
    final assignedGenres = item.genreItems;
    if (assignedGenres == null) return false;

    return assignedGenres.any((genre) => genre.name == genreFilter.name);
  }).toList();
}

@riverpod
Future<List<BaseItemDto>?> getJellyfinCollection(
  Ref ref,
  BaseItemDto collection,
  SortAndFilterConfiguration sortConfig,
) async {
  if (ref.watch(finampSettingsProvider.isOffline)) {
    // TODO I don't think the downloads system can actually handle collections?
    final stubs = await GetIt.instance<DownloadsService>().getAllCollections(
      relatedTo: collection,
      fullyDownloaded: sortConfig.filters.any((filter) => filter.type == ItemFilterType.isFullyDownloaded),
      //TODO collections are cross-library - should we really filter by library here?
      //viewFilter: libraryId,
      childViewFilter: null,
      nullableViewFilters: ref.watch(finampSettingsProvider.showDownloadsWithUnknownLibrary),
      onlyFavorites:
          sortConfig.filters.any((filter) => filter.type == ItemFilterType.isFavorite) &&
          ref.watch(finampSettingsProvider.trackOfflineFavorites),
    );
    var items = stubs.map((x) => x.baseItem).nonNulls.toList();
    final letterFilter = sortConfig.filters.firstWhereOrNull((x) => x.type == ItemFilterType.startsWithCharacter);
    if (letterFilter != null) {
      items = items.where((item) => letterBucketOf(item) == letterFilter.extraString).toList();
    }
    return items;
  } else {
    final letterFilter = sortConfig.filters.firstWhereOrNull((x) => x.type == ItemFilterType.startsWithCharacter);
    final letter = letterFilter?.extraString;
    return retryOnceConnected(
      ref,
      () => GetIt.instance<JellyfinApiHelper>().getItems(
        parentItem: collection,
        recursive: false, //!!! prevent loading tracks and albums from inside the collection items
        sortBy: sortConfig.sortBy.jellyfinName(null),
        sortOrder: sortConfig.sortOrder.toString(),
        filters: sortConfig.filters
            .map(
              (filter) => switch (filter.type) {
                ItemFilterType.isFavorite => "IsFavorite",
                ItemFilterType.isFullyDownloaded => null, // only applicable for offline mode
                ItemFilterType.startsWithCharacter => null, // handled via nameStartsWith/nameLessThan below
                ItemFilterType.genreFilter => throw UnimplementedError(),
                ItemFilterType.artistFilter => throw UnimplementedError(),
                ItemFilterType.searchTerm => throw UnimplementedError(),
                ItemFilterType.isUnplayed => "IsUnplayed",
              },
            )
            .nonNulls
            .join(","),
        isFavorite: JellyfinApiHelper.getIsFavoriteFilter(ContentType.mixed, sortConfig.filters),
        // TODO allow filtering collection child types?
        //includeItemTypes: sectionInfo.contentType.itemType?.jellyfinName,
        // "#" follows jellyfin-web and maps to NameLessThan=A.
        nameStartsWith: letter == null || letter == "#" ? null : letter,
        nameLessThan: letter == "#" ? "A" : null,
      ),
    );
  }
}
