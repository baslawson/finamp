import 'dart:convert';
import 'dart:io';

import 'package:finamp/l10n/app_localizations_en.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/services/app_shortcuts.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/for_you_service.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/listening_log_service.dart';
import 'package:finamp/services/song_duplicates.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';

final _now = DateTime(2027, 1, 7, 12); // a Thursday

BaseItemDto _song(String id, {int plays = 0, int? daysAgo, bool favorite = false}) => BaseItemDto(
  id: BaseItemId(id),
  name: id,
  type: "Audio",
  userData: UserItemDataDto(
    playbackPositionTicks: 0,
    playCount: plays,
    isFavorite: favorite,
    played: plays > 0,
    lastPlayedDate: daysAgo == null ? null : _now.subtract(Duration(days: daysAgo)).toUtc().toIso8601String(),
  ),
);

ListenEntry _listen(String id, int daysAgo) => ListenEntry(
  time: _now.subtract(Duration(days: daysAgo)),
  listened: const Duration(minutes: 3),
  trackId: id,
  track: id,
);

class _User extends Fake implements FinampUserHelper {
  String id = "me";
  @override
  String? get currentUserId => id;
  @override
  FinampUser? get currentUser => FinampUser(
    id: id,
    publicAddress: "",
    localAddress: "",
    preferLocalNetwork: false,
    isLocal: false,
    accessToken: "",
    serverId: "server",
  );
}

class _Server extends Fake implements JellyfinApiHelper {
  List<BaseItemDto> songs = [];
  Object? failure;
  final filters = <String?>[];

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
    if (failure case final failure?) throw failure;
    if (itemIds != null) return songs.where((song) => itemIds.contains(song.id)).toList();
    this.filters.add(filters);
    return filters == "IsPlayed" ? songs : [];
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late _Server server;
  late _User user;

  setUp(() async {
    SharedPreferencesAsyncPlatform.instance = InMemorySharedPreferencesAsync.empty();
    directory = await Directory.systemTemp.createTemp("finamp-for-you-");
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel("plugins.flutter.io/path_provider"),
      (call) async => directory.path,
    );
    ForYouService.file = () async => File("${directory.path}/for_you.json");
    GetIt.instance.registerSingleton<JellyfinApiHelper>(server = _Server());
    GetIt.instance.registerSingleton<FinampUserHelper>(user = _User());
  });
  tearDown(() async {
    await GetIt.instance.reset();
    await directory.delete(recursive: true);
  });

  test("weeks start on Monday, over the end of a year too", () {
    expect(ForYouService.weekOf(DateTime(2027, 1, 4)), "2027-01-04");
    expect(ForYouService.weekOf(DateTime(2027, 1, 10, 23, 59)), "2027-01-04");
    expect(ForYouService.weekOf(DateTime(2027, 1, 11)), "2027-01-11");
    expect(ForYouService.weekOf(DateTime(2027, 1, 2)), "2026-12-28");
  });

  test("old favorites were played often, and not lately", () {
    final weights = ForYouService.forgotten(
      [
        _song("often", plays: 16, daysAgo: 100),
        _song("lately", plays: 16, daysAgo: 10),
        _song("twice", plays: 2, daysAgo: 100),
        _song("favorite", plays: 1, daysAgo: 100, favorite: true),
        _song("never", favorite: true),
        // The server doesn't know of a listen it wasn't told of.
        _song("offline", plays: 16, daysAgo: 100),
      ],
      [_listen("offline", 5), _listen("often", 100)],
      _now,
    );
    expect({for (final MapEntry(:key, :value) in weights.entries) key.id.raw: value}, {"often": 4.0, "favorite": 1.0});
  });

  test("the songs loved lately are those played most in three months", () {
    expect(
      ForYouService.lovedLately([
        for (var i = 0; i < 9; i++) _listen("long ago", 200),
        _listen("once", 3),
        _listen("twice", 20),
        _listen("twice", 2),
        _listen("also once", 1),
      ], _now),
      ["twice", "once", "also once"],
    );
  });

  test("a mix stays the same all week, and the next week's is made anew", () async {
    server.songs = [for (var i = 0; i < 200; i++) _song("$i", plays: 5, daysAgo: 100)];
    List<String> ids(Map<ForYouMix, List<BaseItemDto>> mixes) => [
      for (final song in mixes[ForYouMix.oldFavorites]!) song.id.raw,
    ];
    final first = await ForYouService.load(now: _now);
    expect(first.keys, [ForYouMix.oldFavorites], reason: "there's nothing new to play");
    expect(ids(first), hasLength(ForYouService.mixSize));
    final asked = server.filters.length;
    expect(ids(await ForYouService.load(now: _now.add(const Duration(days: 2)))), ids(first));
    expect(server.filters, hasLength(asked));

    final next = await ForYouService.load(now: _now.add(const Duration(days: 7)));
    expect(server.filters.length, greaterThan(asked));
    expect(ids(next), isNot(ids(first)));

    // Someone else's are their own, and the first one's stay.
    user.id = "you";
    expect(ids(await ForYouService.load(now: _now.add(const Duration(days: 7)))), isNot(ids(next)));
    user.id = "me";
    expect(ids(await ForYouService.load(now: _now.add(const Duration(days: 7)))), ids(next));
  });

  test("what someone else played on this phone doesn't count", () async {
    server.songs = [for (var i = 0; i < 20; i++) _song("$i", plays: 5, daysAgo: 100)];
    final mine = ListeningLogService.shortFor(ListeningLogService.account());
    Future<void> log(String account) => File("${directory.path}/listening_log.jsonl").writeAsString(
      [
        for (var i = 0; i < 20; i++)
          "${jsonEncode({"t": _now.subtract(const Duration(days: 3)).millisecondsSinceEpoch, "ms": 200000, "id": "$i", "n": "$i", "u": account})}\n",
      ].join(),
    );
    await log("another1");
    expect((await ForYouService.load(now: _now))[ForYouMix.oldFavorites], hasLength(20));
    await log(mine);
    expect(await ForYouService.load(now: _now.add(const Duration(days: 7))), isEmpty);
  });

  test("without a connection it says what went wrong, so it's tried again once there is one", () async {
    server.failure = const SocketException("Failed host lookup");
    await expectLater(ForYouService.load(now: _now), throwsA(isA<SocketException>()));
  });

  test("with too few songs there's no mix, and it's tried again", () async {
    server.songs = [for (var i = 0; i < ForYouService.atLeast - 1; i++) _song("$i", plays: 5, daysAgo: 100)];
    expect(await ForYouService.load(now: _now), isEmpty);
    server.songs = [...server.songs, _song("one more", plays: 5, daysAgo: 100)];
    expect(await ForYouService.load(now: _now), hasLength(1));
  });

  test("the mixes are played as the app's own, without blocked and repeated songs", () {
    QueueItemSource source(String id) => QueueItemSource.rawId(
      type: QueueItemSourceType.unknown,
      name: const QueueItemSourceName(type: QueueItemSourceNameType.preTranslated, pretranslatedName: "Mix"),
      id: id,
    );
    expect(isGeneratedSource(source(ForYouService.sourceId)), isTrue);
    expect(isGeneratedSource(source("something else")), isFalse);
  });

  test("the app icon's shortcuts are links the app opens, sent once", () async {
    final sent = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel("com.unicornsonlsd.finamp/home_widget"),
      (call) async {
        sent.add(call);
        return null;
      },
    );
    AppShortcuts.android = true;
    addTearDown(() => AppShortcuts.android = Platform.isAndroid);
    await AppShortcuts.update(AppLocalizationsEn());
    await AppShortcuts.update(AppLocalizationsEn());
    expect(sent.map((call) => call.method), ["shortcuts"]);
    final links = [
      for (final shortcut in (sent.single.arguments as Map)["shortcuts"] as List)
        Uri.parse((shortcut as Map)["link"]! as String),
    ];
    expect(
      [for (final link in links) "${link.scheme} ${link.host} ${link.path}"],
      ["finamp play /shuffle", "finamp play /rightnow", "finamp internal /music/search", "finamp internal /downloads"],
    );
  });
}
