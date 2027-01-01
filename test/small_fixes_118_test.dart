// The volume of the next song, Next after Android closed the app, a playing station's own tuning, and whose the analyzer
// is.
import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:finamp/components/MusicScreen/sort_and_filter_row.dart';
import 'package:finamp/menus/components/menuEntries/remove_from_current_playlist_menu_entry.dart';
import 'package:finamp/menus/sleep_timer_menu.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/services/analyzer_service.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/loudness_cache.dart';
import 'package:finamp/services/music_player_background_task.dart';
import 'package:finamp/services/radio_preferences.dart';
import 'package:finamp/services/server_hub_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'player_harness.dart';

FinampUser _user({String id = 'me', String server = 'home', String address = 'https://home.example'}) => FinampUser(
  id: id,
  publicAddress: address,
  localAddress: DefaultSettings.localNetworkAddress,
  preferLocalNetwork: false,
  isLocal: false,
  accessToken: 'token',
  serverId: server,
);

void main() {
  setUpAll(setUpEverything);
  tearDownAll(() => folder.delete(recursive: true));
  tearDown(() async {
    player.forgetUnplayable();
    await player.clearFinampQueueItems();
    await player.stopPlayback();
    await player.setRepeatMode(AudioServiceRepeatMode.none);
    await wait(50);
  });

  group('Next and Previous after Android closed the app', () {
    tearDown(() {
      TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      queue.restore = () async => false;
    });

    test('with nothing saved do nothing', () async {
      await player.skipToNext();
      await player.skipToPrevious();
      expect(current, '-');
      expect(player.playbackState.value.playing, isFalse);
    });

    test('wait for the saved queue, skip in it and play', () async {
      final loading = Completer<void>();
      queue.restore = () async {
        await loading.future;
        await load(['a', 'b', 'c'], play: false);
        return true;
      };
      final skipping = player.skipToNext();
      await wait(50);
      expect(current, '-');
      loading.complete();
      await skipping;
      await wait(200);
      expect(current, 'b');
      expect(player.playbackState.value.playing, isTrue);
    });

    test('on screen skip only', () async {
      TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      queue.restore = () async {
        await load(['a', 'b', 'c'], index: 2, play: false);
        return true;
      };
      await player.skipToPrevious(forceSkip: true);
      await wait(200);
      expect(current, 'b');
      expect(player.playbackState.value.playing, isFalse);
    });
  });

  group("the next song's volume", () {
    setUp(() => MusicPlayerBackgroundTask.normalizesNatively = true);
    tearDown(() => MusicPlayerBackgroundTask.normalizesNatively = Platform.isAndroid);

    Map<Object?, Object?> last(String method) =>
        native.calls.lastWhere((call) => call.method == method).arguments as Map<Object?, Object?>;
    (Object?, Object?) sent() {
      final call = last('setNormalization');
      return (call['track'], (call['next'] as Map?)?['track']);
    }

    test('goes along, and follows what comes next', () async {
      await load(['a', 'b', 'c']);
      expect(sent(), ('a', 'b'));
      native.device!.next();
      await wait(50);
      expect(sent(), ('b', 'c'));
      await player.removeFinampQueueItemAt(2);
      await wait(50);
      expect(sent(), ('b', null));
      await player.insertFinampQueueItems(2, [song('d')]);
      await wait(50);
      expect(sent(), ('b', 'd'));
      await player.setRepeatMode(AudioServiceRepeatMode.one);
      await wait(50);
      expect(sent(), ('b', 'b'));
      await player.setRepeatMode(AudioServiceRepeatMode.none);
      await wait(50);
      expect(sent(), ('b', 'd'));
    });

    test('is sent again once its loudness is known, and only then', () async {
      await load(['a', 'b']);
      native.calls.clear();
      player.playbackState.add(player.playbackState.value);
      await wait(50);
      expect(native.calls.where((call) => call.method == 'setNormalization'), isEmpty);
      LoudnessCache.instance.changes.add(null);
      await wait(50);
      expect(sent(), ('a', 'b'));
    });

    test('is that of the song jumped to, before the jump', () async {
      await load(['a', 'b', 'c']);
      native.calls.clear();
      await player.skipToIndex(2);
      await wait(100);
      expect(native.calls.first.method, 'normalizationBeforeSeek');
      expect(last('normalizationBeforeSeek')['track'], 'c');
      expect(sent(), ('c', null));
    });

    test('goes back when the player ignores the jump', () async {
      await load(['a', 'b', 'c']);
      native.device!.state = 1;
      native.calls.clear();
      await player.skipToIndex(2);
      await wait(100);
      expect(current, 'a');
      expect(
        native.calls.map((call) => call.method),
        containsAllInOrder(['normalizationBeforeSeek', 'setNormalization']),
      );
      expect(sent(), ('a', 'b'));
    });
  });

  group('a station that plays', () {
    const general = RadioPreferences(discovery: 20), saved = RadioPreferences(discovery: 70);
    setUp(() async {
      await SharedPreferencesAsync().clear();
      await RadioPreferencesStore.save(general);
      await RadioPreferencesStore.writeStations([
        RadioStation(
          id: 'station',
          name: 'Mine',
          seed: BaseItemDto(id: const BaseItemId('seed')),
          mode: RadioMode.similar,
          preferences: saved,
        ),
      ]);
    });
    Future<int> discovery(String? station) async => (await RadioPreferencesStore.forStation(station)).discovery;

    test('is tuned as it was saved, or as changed while it plays, and Radio stays as it was', () async {
      expect(await discovery('station'), 70);
      await RadioPreferencesStore.saveForStation('station', const RadioPreferences(discovery: 90));
      expect(await discovery('station'), 90);
      expect(await discovery(null), 20);
      expect((await RadioPreferencesStore.load()).discovery, 20);
      expect((await RadioPreferencesStore.stations()).single.preferences.discovery, 70);
    });

    test("another one's changes aren't its own, and one that's gone is tuned as Radio", () async {
      await RadioPreferencesStore.saveForStation('other', const RadioPreferences(discovery: 90));
      expect(await discovery('station'), 70);
      expect(await discovery('gone'), 20);
    });
  });

  group("the login goes to the analyzer of one's own server only", () {
    setUp(() => SharedPreferencesAsync().clear());

    test('set up before this was kept: the first account that asks', () async {
      await SharedPreferencesAsync().setString('analyzerUrl', 'https://analyzer.example');
      expect(await ServerHubService.connectAtStart(_user(), 'scope'), isNotNull);
      expect(await ServerHubService.connectAtStart(_user(id: 'you'), 'scope'), isNotNull, reason: 'the same server');
      expect(
        await ServerHubService.connectAtStart(_user(server: 'other', address: 'https://other.example'), 'scope'),
        isNull,
      );
    });

    test('at another address too, but another one at the same address is not it', () async {
      await AnalyzerService.isFor(_user());
      expect(await AnalyzerService.isFor(_user(address: 'http://10.0.0.2:8096')), isTrue);
      expect(await AnalyzerService.isFor(_user(server: 'other')), isFalse);
    });

    test('setting it up again makes it the server of whoever does', () async {
      await AnalyzerService.isFor(_user());
      final other = _user(server: 'other', address: 'https://other.example');
      await AnalyzerService.saveSettings(url: 'https://analyzer.example', token: '');
      expect(await AnalyzerService.isFor(other), isTrue);
      expect(await AnalyzerService.isFor(_user()), isFalse);
    });
  });

  group('"Reset filters"', () {
    final genre = BaseItemDto(id: const BaseItemId('rock'), name: 'Rock', type: 'MusicGenre');
    SortAndFilterConfiguration config(SortAndFilterController controller) =>
        GetIt.instance<ProviderContainer>().read(resolveSortProvider(controller));

    test("clears a list's own filters, and keeps its genre and order", () {
      final controller = SortAndFilterController(
        contentType: ContentType.tracks,
        startingConfig: SortAndFilterConfiguration(
          sortBy: SortBy.playCount,
          sortOrder: SortOrder.descending,
          filters: {
            ItemFilter(type: ItemFilterType.isFavorite),
            ItemFilter(type: ItemFilterType.isUnplayed),
            ItemFilter(type: ItemFilterType.startsWithCharacter, extras: 'B'),
            ItemFilter(type: ItemFilterType.genreFilter, extras: genre),
          },
        ),
      );
      controller.resetFilters();
      final now = config(controller);
      expect(now.filters.map((filter) => filter.type), [ItemFilterType.genreFilter]);
      expect((now.sortBy, now.sortOrder), (SortBy.playCount, SortOrder.descending));
    });

    test('of a tab also clears those kept in the settings', () async {
      FinampSetters.setOnlyShowFavorites(true);
      FinampSetters.setOnlyShowFullyDownloaded(true);
      FinampSetters.setTabSortBy(ContentType.albums, SortBy.dateCreated);
      await pumpEventQueue();
      final controller = SortAndFilterController.trackSettings(ContentType.albums);
      expect(config(controller).filters, hasLength(2));
      controller.resetFilters();
      await pumpEventQueue();
      expect(config(controller).filters, isEmpty);
      expect(config(controller).sortBy, SortBy.dateCreated);
      expect(FinampSettingsHelper.finampSettings.onlyShowFavorites, isFalse);
    });
  });

  test('"Remove from playlist" is there only for a known entry of a playlist', () {
    final playlist = BaseItemDto(id: const BaseItemId('p'), type: 'Playlist');
    bool shown({String? entry, BaseItemDto? parent}) => RemoveFromCurrentPlaylistMenuEntry(
      baseItem: BaseItemDto(id: const BaseItemId('a'), type: 'Audio', playlistItemId: entry),
      parentItem: parent,
    ).isVisible;
    expect(shown(entry: 'e', parent: playlist), isTrue);
    expect(shown(parent: playlist), isFalse);
    expect(shown(entry: 'e'), isFalse);
    expect(
      shown(
        entry: 'e',
        parent: BaseItemDto(id: const BaseItemId('b'), type: 'MusicAlbum'),
      ),
      isFalse,
    );
  });

  test('the songs of Next Up are saved next to each other, wherever moving them left them', () {
    List<int> together(List<int> order, int first, int count) =>
        FinampStorableQueueInfo.nextUpTogether(order, first, count);
    // Nothing to do: as they are, linear or shuffled.
    expect(together([0, 1, 2, 3], 1, 3), [0, 1, 2, 3]);
    expect(together([3, 1, 2, 0], 1, 2), [3, 1, 2, 0]);
    // The last song plays, and the first is in Next Up.
    expect(together([3, 0, 1, 2], 0, 2), [2, 3, 0, 1]);
    // Two of Next Up were swapped, and the first of them plays.
    expect(together([0, 2, 1, 3], 1, 2), [0, 1, 2, 3]);
    expect(together([4, 2, 0, 3, 1], 1, 3), [4, 1, 2, 3, 0]);
  });

  test('the sleep timer opens as high as its page', () {
    expect(SleepTimerMenu.initialHeight(null), 265);
    expect(SleepTimerMenu.initialHeight(SleepTimer(900, 1)), 265, reason: 'minutes, and finishing the song');
    expect(SleepTimerMenu.initialHeight(SleepTimer(0, 1)), 140);
    expect(SleepTimerMenu.initialHeight(SleepTimer(0, 3)), 220);
  });
}
