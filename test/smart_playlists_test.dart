// Smart playlists and the real playlists they fill: when the connection fails, nothing matches, one is edited while
// it's being refreshed, or there's another account.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:chopper/chopper.dart' show ChopperHttpException, Response;
import 'package:fake_async/fake_async.dart';
import 'package:finamp/components/global_snackbar.dart';
import 'package:finamp/hive_registrar.g.dart';
import 'package:finamp/l10n/app_localizations.dart';
import 'package:finamp/l10n/app_localizations_en.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/models/locale_adapter.dart';
import 'package:finamp/models/theme_mode_adapter.dart';
import 'package:finamp/screens/smart_playlists_screen.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/smart_playlist_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_tabler_icons/flutter_tabler_icons.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:hive_ce_flutter/adapters.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';

late Directory _folder;

class _Paths extends PathProviderPlatform {
  @override
  Future<String?> getApplicationSupportPath() async => _folder.path;
}

class _User extends Fake implements FinampUserHelper {
  @override
  String? currentUserId = 'me';
  FinampUser? account;
  @override
  FinampUser? get currentUser => switch (currentUserId) {
    null => null,
    final id =>
      account ??
          FinampUser(
            id: id,
            publicAddress: '',
            localAddress: '',
            preferLocalNetwork: false,
            isLocal: false,
            accessToken: '',
            serverId: '',
          ),
  };
}

class _Server extends Fake implements JellyfinApiHelper {
  /// Songs by playlist.
  final playlists = <String, List<String>>{};
  List<String> songs = ['a', 'b'];
  Object? updateError, songsError;
  int created = 0;
  final names = <String?>[];

  /// Where songs were asked for.
  final libraries = <String?>[];

  /// All songs are by this one.
  String? artist;

  /// Runs while the songs are being asked for.
  Future<void> Function()? onSongs;
  void Function()? onUpdate;

  @override
  Future<List<BaseItemDto>?> getItems({
    BaseItemDto? parentItem,
    BaseItemId? libraryFilter,
    String? includeItemTypes,
    String? sortBy,
    String? sortOrder,
    String? searchTerm,
    List<BaseItemId>? itemIds,
    List<BaseItemId>? albumIds,
    String? filters,
    String? fields,
    bool? recursive,
    ArtistType? artistType,
    BaseItemId? genreFilter,
    bool? isFavorite,
    String? nameStartsWith,
    String? nameStartsWithOrGreater,
    String? nameLessThan,
    int? startIndex,
    int? limit,
    List<int>? years,
    List<BaseItemId>? genreFilters,
  }) async {
    final found = [
      for (final id in songs)
        BaseItemDto(id: BaseItemId(id), name: 'Song $id', type: 'Audio', artists: [artist ?? id]),
    ];
    libraries.add(parentItem?.id.raw);
    await onSongs?.call();
    if (songsError case final error?) throw error;
    return found;
  }

  @override
  Future<void> updatePlaylist({required BaseItemId itemId, required NewPlaylist newPlaylist}) async {
    onUpdate?.call();
    if (updateError case final error?) throw error;
    if (!playlists.containsKey(itemId.raw)) throw refusal(404);
    playlists[itemId.raw] = [for (final id in newPlaylist.ids!) id.raw];
  }

  @override
  Future<NewPlaylistResponse> createNewPlaylist(NewPlaylist newPlaylist) async {
    final id = 'made${++created}';
    names.add(newPlaylist.name);
    playlists[id] = [for (final id in newPlaylist.ids!) id.raw];
    return NewPlaylistResponse(id: BaseItemId(id));
  }

  static ChopperHttpException refusal(int status) =>
      ChopperHttpException(Response<dynamic>(http.Response('', status), null));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Server server;
  late _User user;

  setUpAll(() async {
    Hive.registerAdapters();
    Hive.registerAdapter(ThemeModeAdapter());
    Hive.registerAdapter(ColorAdapter());
    Hive.registerAdapter(LocaleAdapter());
    final settings = await Directory.systemTemp.createTemp('finamp-smart-playlists-');
    addTearDown(() => settings.delete(recursive: true));
    Hive.init(settings.path);
    await (await Hive.openBox<FinampSettings>('FinampSettings')).put(
      'FinampSettings',
      FinampSettings(
        downloadLocations: [],
        downloadLocationsMap: {},
        tabSortBy: {},
        tabSortOrder: {},
        homeScreenConfiguration: const FinampHomeScreenConfiguration(actions: [], sections: []),
        gridImageSize: 130,
        homeScreenImageSize: 90,
        deviceId: 'test',
      ),
    );
    final container = ProviderContainer();
    GetIt.instance.registerSingleton<ProviderContainer>(container);
    await container.read(finampSettingsProvider.future);
  });

  setUp(() {
    _folder = Directory.systemTemp.createTempSync('finamp-smart-playlists-');
    PathProviderPlatform.instance = _Paths();
    SharedPreferencesAsyncPlatform.instance = InMemorySharedPreferencesAsync.empty();
    GetIt.instance
      ..registerSingleton<JellyfinApiHelper>(server = _Server())
      ..registerSingleton<FinampUserHelper>(user = _User());
  });
  tearDown(() async {
    await GetIt.instance.unregister<JellyfinApiHelper>();
    await GetIt.instance.unregister<FinampUserHelper>();
    _folder.deleteSync(recursive: true);
  });

  final longAgo = DateTime.now().subtract(const Duration(days: 3));
  Future<void> store({String? owner = 'me', String on = 'old'}) =>
      File('${_folder.path}/smart_playlists.json').writeAsString(
        jsonEncode([SmartPlaylist(id: '1', name: 'Mine', playlistId: on, userId: owner, lastSync: longAgo).toJson()]),
      );
  Future<SmartPlaylist> stored() async => (await SmartPlaylistService.load()).single;

  group('refreshing by itself', () {
    test('fills the same playlist', () async {
      await store();
      server.playlists['old'] = ['x'];
      await SmartPlaylistService.refreshDue();
      expect(server.playlists.keys, ['old']);
      expect(server.playlists['old'], unorderedEquals(['a', 'b']));
      expect((await stored()).lastSync!.isAfter(longAgo), isTrue);
      // And not again straight away.
      server.playlists['old'] = ['x'];
      await SmartPlaylistService.refreshDue();
      expect(server.playlists['old'], ['x']);
    });

    for (final (what, error) in [
      ('a lost connection', http.ClientException('Connection closed')),
      ('no answer in time', TimeoutException('No answer')),
      ('an error of the server', _Server.refusal(500)),
      ('not being allowed to', _Server.refusal(403)),
    ]) {
      test("$what doesn't make a second one", () async {
        await store();
        server
          ..playlists['old'] = ['x']
          ..updateError = error;
        await SmartPlaylistService.refreshDue();
        expect(server.created, 0);
        expect((await stored()).playlistId, 'old');
        expect((await stored()).lastSync!.isAfter(longAgo), isFalse, reason: 'tried again next time');
      });
    }

    test('makes a new one when it was deleted on the server', () async {
      await store();
      await SmartPlaylistService.refreshDue();
      expect(server.playlists.keys, ['made1']);
      expect((await stored()).playlistId, 'made1');
    });

    test("keeps the songs when nothing matches", () async {
      await store();
      server
        ..playlists['old'] = ['x']
        ..songs = [];
      await SmartPlaylistService.refreshDue();
      expect(server.playlists['old'], ['x']);
    });

    test("leaves another account's playlist alone", () async {
      await store(owner: 'someone else');
      await SmartPlaylistService.refreshDue();
      expect(server.playlists, isEmpty);
      expect((await stored()).playlistId, 'old');
    });

    test("doesn't make one again that may be another account's, from before that was known", () async {
      await store(owner: null);
      await SmartPlaylistService.refreshDue();
      expect(server.created, 0);
      server.playlists['old'] = ['x'];
      await SmartPlaylistService.refreshDue();
      expect((await stored()).userId, 'me');
    });

    test("doesn't put one account's songs in another's playlist", () async {
      await store();
      server
        ..playlists['old'] = ['x']
        ..onSongs = () async => user.currentUserId = 'someone else';
      await SmartPlaylistService.refreshDue();
      expect(server.playlists, {
        'old': ['x'],
      });
    });

    test('keeps rules that are edited meanwhile', () async {
      await store();
      server.onSongs = () async {
        server.onSongs = null;
        await SmartPlaylistService.save((await stored())..name = 'Renamed');
      };
      await SmartPlaylistService.refreshDue();
      final now = await stored();
      expect((now.name, now.playlistId), ('Renamed', 'made1'));
    });

    test("doesn't bring back one that's deleted meanwhile", () async {
      await store();
      server
        ..playlists['old'] = ['x']
        ..onSongs = () async => SmartPlaylistService.delete(await stored());
      await SmartPlaylistService.refreshDue();
      expect(await SmartPlaylistService.load(), isEmpty);
    });
  });

  test("saving rules read before a refresh keeps the playlist it made", () async {
    await store();
    final editing = await stored();
    await SmartPlaylistService.refreshDue();
    await SmartPlaylistService.save(editing..name = 'Renamed');
    expect((await stored()).playlistId, 'made1');
    server.songs = ['c'];
    expect(await SmartPlaylistService.sync(editing), 1);
    expect(server.playlists, {
      'made1': ['c'],
    });
  });

  test("deleting one while it's being saved to Jellyfin doesn't bring it back", () async {
    await store();
    server
      ..playlists['old'] = ['x']
      ..onSongs = () async => SmartPlaylistService.delete(await stored());
    await SmartPlaylistService.sync(await stored());
    expect(await SmartPlaylistService.load(), isEmpty);
  });

  test("one deleted while its saving waits for a refresh isn't saved", () async {
    await store();
    final refreshing = Completer<void>(), hold = Completer<void>();
    var updates = 0;
    server
      ..playlists['old'] = ['x']
      ..onUpdate = (() => updates++)
      ..onSongs = () {
        if (!refreshing.isCompleted) refreshing.complete();
        return hold.future;
      };
    final refresh = SmartPlaylistService.refreshDue();
    await refreshing.future;
    final playlist = await stored();
    final saving = SmartPlaylistService.sync(playlist);
    await SmartPlaylistService.delete(playlist);
    hold.complete();
    await refresh;
    expect(await saving, isNull);
    expect(updates, 1, reason: 'only by the refresh');
    expect(await SmartPlaylistService.load(), isEmpty);
  });

  test("rules edited while an earlier version is being saved to Jellyfin stay", () async {
    await store();
    final first = await stored(), second = await stored();
    server.onSongs = () async {
      server.onSongs = null;
      await SmartPlaylistService.save(second..name = 'Second');
    };
    await SmartPlaylistService.sync(first..name = 'First');
    final now = await stored();
    expect((now.name, now.playlistId), ('Second', 'made1'));
  });

  test("what's changed on screen while it's being saved to Jellyfin isn't in it", () async {
    await store();
    final onScreen = (await stored())..name = 'Tapped';
    server.onSongs = () async => onScreen.name = 'Changed since';
    await SmartPlaylistService.sync(onScreen);
    expect(server.names, ['Tapped']);
    expect((await stored()).name, 'Tapped');
  });

  test('a new one is saved along with its playlist', () async {
    await SmartPlaylistService.sync(SmartPlaylist(id: 'new', name: 'New'));
    expect((await stored()).playlistId, 'made1');
  });

  test("another account chosen while the playlist turns out to be gone doesn't get one", () async {
    await store();
    server.onUpdate = () => user.currentUserId = 'someone else';
    await SmartPlaylistService.refreshDue();
    expect(server.created, 0);
  });

  test("a server that never answers doesn't hold up the next ones", () async {
    await store();
    final saved = await stored();
    fakeAsync((async) {
      server.onSongs = () => Completer<void>().future;
      Object? failed;
      unawaited(SmartPlaylistService.syncStep(saved).then((_) {}, onError: (Object e) => failed = e));
      async.elapse(const Duration(seconds: 59));
      expect(failed, isNull);
      async.elapse(const Duration(seconds: 2));
      expect(failed, isA<TimeoutException>());
    });
  });

  test('on another account, saving to Jellyfin makes one there', () async {
    await store(owner: 'someone else');
    await SmartPlaylistService.sync(await stored());
    expect(server.playlists.keys, ['made1']);
    expect((await stored()).userId, 'me');
  });

  test('saving to Jellyfin says so when the connection fails, and makes no second one', () async {
    await store();
    server.updateError = http.ClientException('Connection closed');
    await expectLater(SmartPlaylistService.sync(await stored()), throwsA(isA<http.ClientException>()));
    expect(server.created, 0);
    // The next one isn't held up by it.
    server
      ..updateError = null
      ..playlists['old'] = ['x'];
    expect(await SmartPlaylistService.sync(await stored()), 2);
  });

  test('changes at the same moment are all kept', () async {
    await Future.wait([
      for (var i = 0; i < 10; i++) SmartPlaylistService.save(SmartPlaylist(id: '$i', name: 'Number $i')),
    ]);
    expect(await SmartPlaylistService.load(), hasLength(10));
  });

  testWidgets('playing one without a connection says so', (tester) async {
    await tester.runAsync(store);
    server.songsError = const SocketException('Failed host lookup');
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: GlobalSnackbar.rawMaterialAppNavigatorKey,
        scaffoldMessengerKey: GlobalSnackbar.rawMaterialAppScaffoldKey,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: const SmartPlaylistsScreen(),
      ),
    );
    for (var i = 0; i < 50 && find.byIcon(TablerIcons.player_play).evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
    await tester.tap(find.byIcon(TablerIcons.player_play));
    for (var i = 0; i < 50 && find.byType(SnackBar).evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(find.text(AppLocalizationsEn().connectionFailed), findsOneWidget);
    await tester.pumpAndSettle(const Duration(seconds: 5));
  });

  group('of one music library', () {
    FinampUser account(String library, {String id = 'me', List<String> all = const ['music', 'audiobooks']}) =>
        FinampUser(
          id: id,
          publicAddress: '',
          localAddress: '',
          preferLocalNetwork: false,
          isLocal: false,
          accessToken: '',
          serverId: '',
          currentViewId: BaseItemId(library),
          views: {for (final id in all) BaseItemId(id): BaseItemDto(id: BaseItemId(id), name: id)},
        );
    Future<void> save({String? library, String? owner = 'me'}) =>
        File('${_folder.path}/smart_playlists.json').writeAsString(
          jsonEncode([
            SmartPlaylist(id: '1', name: 'Mine', playlistId: 'old', userId: owner, libraryId: library).toJson(),
          ]),
        );
    setUp(() => server.playlists['old'] = ['x']);

    test('it is filled from the one it was made in, whichever is selected', () async {
      user.account = account('music');
      final made = SmartPlaylist(id: '1', name: 'Mine');
      await SmartPlaylistService.save(made);
      expect((await stored()).libraryId, 'music');
      expect((await stored()).userId, 'me', reason: 'so it stays out of the sync of another account');
      user.account = account('audiobooks');
      await SmartPlaylistService.sync(await stored());
      expect(server.libraries.toSet(), {'music'});
      expect((await stored()).libraryId, 'music');
    });

    test("one from before that was kept isn't filled by itself from what may be another", () async {
      user.account = account('audiobooks');
      await save();
      await SmartPlaylistService.refreshDue();
      expect(server.playlists['old'], ['x']);
      // With one library there's no doubt.
      user.account = account('music', all: ['music']);
      await SmartPlaylistService.refreshDue();
      expect(server.playlists['old'], unorderedEquals(['a', 'b']));
    });

    test("one whose library is gone isn't either, until it's saved again", () async {
      user.account = account('audiobooks');
      await save(library: 'gone');
      await SmartPlaylistService.refreshDue();
      expect(server.playlists['old'], ['x']);
      user.account = account('audiobooks', all: ['audiobooks']);
      await SmartPlaylistService.refreshDue();
      expect(server.playlists['old'], ['x'], reason: 'nor from the only one left');
      await SmartPlaylistService.save(await stored());
      expect((await stored()).libraryId, 'audiobooks');
      await SmartPlaylistService.refreshDue();
      expect(server.playlists['old'], unorderedEquals(['a', 'b']));
    });
  });

  test("another account's aren't listed, and stay", () async {
    await File('${_folder.path}/smart_playlists.json').writeAsString(
      jsonEncode([
        for (final owner in ['me', 'you', null]) SmartPlaylist(id: '$owner', name: '$owner', userId: owner).toJson(),
      ]),
    );
    expect((await SmartPlaylistService.own()).map((playlist) => playlist.id), ['me', 'null']);
    await SmartPlaylistService.delete((await SmartPlaylistService.own()).first);
    expect((await SmartPlaylistService.load()).map((playlist) => playlist.id), ['you', 'null']);
  });

  test('keeps every matching song of an artist who dominates', () async {
    server.artist = 'One';
    server.songs = [for (var i = 0; i < 30; i++) '$i'];
    expect(await SmartPlaylistService.tracks(SmartPlaylist(id: '1', name: 'Mine', size: 30)), hasLength(30));
  });
}
