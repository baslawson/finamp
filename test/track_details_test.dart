import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:chopper/chopper.dart' as chopper;
import 'package:finamp/hive_registrar.g.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/models/locale_adapter.dart';
import 'package:finamp/models/theme_mode_adapter.dart';
import 'package:finamp/services/current_track_metadata_provider.dart';
import 'package:finamp/services/dj_intro_timing.dart';
import 'package:finamp/services/downloads_service.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/lrclib_service.dart';
import 'package:finamp/services/metadata_provider.dart';
import 'package:finamp/services/network_status.dart';
import 'package:finamp/services/queue_service.dart';
import 'package:finamp/services/self_repair.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show SizedBox;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:hive_ce_flutter/adapters.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:logging/logging.dart';
import 'package:rxdart/rxdart.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';

MediaStream _stream(String type) => MediaStream(
  type: type,
  index: 0,
  isInterlaced: false,
  isDefault: true,
  isForced: false,
  isExternal: false,
  isTextSubtitleStream: false,
  supportsExternalStream: false,
);

PlaybackInfoResponse _info({required bool lyrics}) => PlaybackInfoResponse(
  mediaSources: [
    MediaSourceInfo(
      protocol: "File",
      type: "Default",
      container: "flac",
      isRemote: false,
      supportsTranscoding: false,
      supportsDirectStream: true,
      supportsDirectPlay: true,
      isInfiniteStream: false,
      requiresOpening: false,
      requiresClosing: false,
      requiresLooping: false,
      supportsProbing: false,
      mediaStreams: [_stream("Audio"), if (lyrics) _stream("Lyric")],
      readAtNativeFramerate: false,
      ignoreDts: false,
      ignoreIndex: false,
      genPtsInput: false,
    ),
  ],
);

LyricDto _lyrics(String text) => LyricDto(lyrics: [LyricLine(text: text)]);

/// Answers when told to: each of the three has its own [Completer], made afresh for every request.
class _Server extends Fake implements JellyfinApiHelper {
  final asked = <String>[];
  var info = Completer<PlaybackInfoResponse>();
  var lyrics = Completer<LyricDto>();
  var people = Completer<List<BaseItemDto>?>();

  @override
  Future<PlaybackInfoResponse> getPlaybackInfo(BaseItemId itemId) {
    asked.add("info");
    return info.future;
  }

  @override
  Future<LyricDto> getLyrics({required BaseItemId itemId}) {
    asked.add("lyrics");
    return lyrics.future;
  }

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
    List<BaseItemId>? genreFilters,
    List<int>? years,
  }) {
    expect(fields, "People");
    asked.add("people");
    return people.future;
  }
}

class _Downloads extends Fake implements DownloadsService {
  /// The one song that's downloaded, if any.
  DownloadItem? downloaded;
  LyricDto? lyrics;

  @override
  Future<DownloadStub?> getTrackInfo({BaseItemId? id, BaseItemDto? item}) async => downloaded;

  @override
  late final itemProvider = StreamProvider.family.autoDispose<DownloadItem?, DownloadStub>(
    (ref, stub) => Stream.value(downloaded),
  );

  @override
  Future<int> getFileSize(DownloadStub item) async => 1000;

  @override
  Future<DownloadedLyrics?> getLyricsDownload({required BaseItemDto baseItem}) async =>
      lyrics == null ? null : DownloadedLyrics.fromItem(item: lyrics!, isarId: 1);
}

class _Queue extends Fake implements QueueService {
  final current = BehaviorSubject<FinampQueueItem?>();
  List<FinampQueueItem> upcoming = [];
  @override
  List<FinampQueueItem> peekQueue({int? next, int previous = 0, bool current = false}) => [
    ?this.current.valueOrNull,
    ...upcoming,
  ];
  @override
  BehaviorSubject<FinampQueueItem?> getCurrentTrackStream() => current;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const lost = SocketException("Failed host lookup: 'server'");
  final inFront = SelfRepair.inFront;
  late Directory folder;
  late _Server server;
  late _Queue queue;
  late _Downloads downloads;
  late ProviderContainer container;
  late StreamController<bool> network;
  late List<AsyncValue<MetadataProvider?>> seen;
  late FutureOr<http.Response> Function() lrclib;
  var lrclibAsked = 0;
  var songs = 0;

  setUpAll(() async {
    Hive.registerAdapters();
    Hive.registerAdapter(ThemeModeAdapter());
    Hive.registerAdapter(ColorAdapter());
    Hive.registerAdapter(LocaleAdapter());
    folder = await Directory.systemTemp.createTemp("finamp-details-");
    Hive.init(folder.path);
    await Hive.openBox<FinampSettings>("FinampSettings");
  });

  setUp(() async {
    await Hive.box<FinampSettings>("FinampSettings").put(
      "FinampSettings",
      FinampSettings(
        downloadLocations: [],
        downloadLocationsMap: {},
        tabSortBy: {},
        tabSortOrder: {},
        homeScreenConfiguration: const FinampHomeScreenConfiguration(actions: [], sections: []),
        gridImageSize: 130,
        homeScreenImageSize: 90,
        deviceId: 'test',
        featureChipsConfiguration: const FinampFeatureChipsConfiguration(
          enabled: true,
          features: [FinampFeatureChipType.additionalPeople],
          migrated: true,
        ),
      ),
    );
    server = _Server();
    queue = _Queue();
    downloads = _Downloads();
    network = StreamController<bool>.broadcast();
    seen = [];
    lrclib = () => http.Response("", 404);
    lrclibAsked = 0;
    NetworkStatus.changes = () => network.stream;
    NetworkStatus.hasNetwork = () async => true;
    // Only when told to: the tests call retryNow.
    SelfRepair.firstPause = const Duration(minutes: 5);
    SelfRepair.longestPause = const Duration(minutes: 5);
    SelfRepair.inFront = () async {};
    LrclibService.busyRetries = const [];
    container = ProviderContainer();
    GetIt.instance
      ..registerSingleton<ProviderContainer>(container)
      ..registerSingleton<JellyfinApiHelper>(server)
      ..registerSingleton<DownloadsService>(downloads)
      ..registerSingleton<QueueService>(queue);
  });

  tearDown(() async {
    container.dispose();
    SelfRepair.inFront = inFront;
    await network.close();
    await GetIt.instance.reset();
  });

  tearDownAll(() async {
    await Hive.close();
    await folder.delete(recursive: true);
  });

  /// Has [answer] fail, also if it's not being waited for yet.
  void failWith(Completer<Object?> answer, Object error) => answer
    ..future.ignore()
    ..completeError(error);

  FinampQueueItem song({bool? hasLyrics}) {
    final item = BaseItemDto(
      id: BaseItemId("song${songs++}"),
      name: "Song",
      albumArtist: "Artist",
      type: "Audio",
      hasLyrics: hasLyrics,
      people: [BaseItemPerson(name: "From the list")],
    );
    return FinampQueueItem(
      item: MediaItem(id: item.id.raw, title: "Song", extras: {"itemJson": item.toJson()}),
      source: QueueService.savedQueueSource,
    );
  }

  /// Real time, but short: LRCLIB's request goes through the http package.
  Future<void> settle() async {
    await pumpEventQueue();
    await Future<void>.delayed(const Duration(milliseconds: 5));
    await pumpEventQueue();
  }

  /// Runs [body] with [current] playing and the player open.
  Future<void> play(FinampQueueItem current, Future<void> Function() body) => http.runWithClient(
    () async {
      queue.current.add(current);
      container.listen(currentTrackMetadataProvider, (_, next) => seen.add(next), fireImmediately: true);
      container.listen(currentTrackDetailsProvider, (_, _) {});
      await settle();
      await body();
    },
    () => MockClient((request) async {
      lrclibAsked++;
      return lrclib();
    }),
  );

  MetadataProvider? details() => container.read(currentTrackDetailsProvider);
  AsyncValue<MetadataProvider?> withLyrics() => container.read(currentTrackMetadataProvider).unwrapPrevious();
  String? shownLyrics() => withLyrics().valueOrNull?.lyrics?.lyrics?.single.text;
  List<String?>? shownPeople() => details()?.people?.map((it) => it.name).toList();

  test("details, credits and lyrics are asked for at the same time, and each shows once it's there", () async {
    await play(song(hasLyrics: true), () async {
      expect(server.asked, unorderedEquals(["info", "people", "lyrics"]));
      expect(details(), isNull);

      server.info.complete(_info(lyrics: true));
      await settle();
      expect(details()?.mediaSourceInfo.container, "flac");
      expect(shownPeople(), ["From the list"]);
      expect(withLyrics().isLoading, isTrue, reason: "the lyrics page says they're loading");

      server.people.complete([
        BaseItemDto(
          id: const BaseItemId("x"),
          people: [BaseItemPerson(name: "Producer")],
        ),
      ]);
      await settle();
      expect(shownPeople(), ["Producer"]);
      expect(withLyrics().isLoading, isTrue);

      server.lyrics.complete(_lyrics("Hello"));
      await settle();
      expect(shownLyrics(), "Hello");
      expect(lrclibAsked, 0);
    });
  });

  test("whether there are lyrics is taken from the details if the song doesn't say", () async {
    await play(song(), () async {
      expect(server.asked, unorderedEquals(["info", "people"]));
      server.info.complete(_info(lyrics: true));
      await settle();
      expect(server.asked, contains("lyrics"));
    });
  });

  test("a song without lyrics isn't asked for them, and LRCLIB is", () async {
    lrclib = () => http.Response('{"plainLyrics":"From LRCLIB"}', 200);
    await play(song(hasLyrics: false), () async {
      server.info.complete(_info(lyrics: false));
      await settle();
      expect(server.asked, isNot(contains("lyrics")));
      expect(shownLyrics(), "From LRCLIB");
    });
  });

  test("the next songs are loaded beforehand, their lyrics too", () async {
    queue.upcoming = [song(hasLyrics: true), song(hasLyrics: true)];
    await play(song(hasLyrics: true), () async {
      expect(server.asked.where((it) => it == "lyrics"), hasLength(3));
      expect(server.asked.where((it) => it == "info"), hasLength(3));
    });
  });

  test("details that failed for want of a connection load again by themselves", () async {
    failWith(server.info, lost);
    await play(song(hasLyrics: false), () async {
      expect(details(), isNull);
      expect(withLyrics().hasValue, isTrue, reason: "it's said that they couldn't be loaded");
      server.info = Completer()..complete(_info(lyrics: false));
      SelfRepair.instance.retryNow();
      await settle();
      expect(details()?.mediaSourceInfo.container, "flac");
    });
  });

  test("so do the credits, without the details loading again", () async {
    failWith(server.people, lost);
    server.info.complete(_info(lyrics: false));
    await play(song(hasLyrics: false), () async {
      expect(shownPeople(), ["From the list"]);
      server.people = Completer()
        ..complete([
          BaseItemDto(
            id: const BaseItemId("x"),
            people: [BaseItemPerson(name: "Producer")],
          ),
        ]);
      SelfRepair.instance.retryNow();
      await settle();
      expect(shownPeople(), ["Producer"]);
      expect(server.asked.where((it) => it == "info"), hasLength(1));
    });
  });

  test("so do the lyrics, and those from LRCLIB stay until then", () async {
    lrclib = () => http.Response('{"plainLyrics":"From LRCLIB"}', 200);
    failWith(server.lyrics, lost);
    server.info.complete(_info(lyrics: true));
    await play(song(hasLyrics: true), () async {
      expect(shownLyrics(), "From LRCLIB");
      seen.clear();
      server.lyrics = Completer();
      SelfRepair.instance.retryNow();
      await settle();
      expect(shownLyrics(), "From LRCLIB", reason: "trying again isn't shown");
      server.lyrics.complete(_lyrics("Hello"));
      await settle();
      expect(shownLyrics(), "Hello");
      expect(seen.any((it) => it.isLoading), isFalse);
    });
  });

  test("lyrics from LRCLIB stay while the song's details load again", () async {
    lrclib = () => http.Response('{"plainLyrics":"From LRCLIB"}', 200);
    server.info.complete(_info(lyrics: false));
    final playing = song();
    await play(playing, () async {
      expect(shownLyrics(), "From LRCLIB");
      seen.clear();
      server.info = Completer();
      container.invalidate(metadataProvider(playing.baseItem));
      await settle();
      expect(shownLyrics(), "From LRCLIB");
      server.info.complete(_info(lyrics: false));
      await settle();
      expect(shownLyrics(), "From LRCLIB");
      expect(seen.any((it) => it.isLoading), isFalse);
    });
  });

  test("so does what LRCLIB couldn't be asked for", () async {
    lrclib = () => throw http.ClientException("Connection failed");
    server.info.complete(_info(lyrics: false));
    await play(song(hasLyrics: false), () async {
      expect(withLyrics().valueOrNull?.hasLyrics, isFalse);
      lrclib = () => http.Response('{"plainLyrics":"From LRCLIB"}', 200);
      SelfRepair.instance.retryNow();
      await settle();
      expect(shownLyrics(), "From LRCLIB");
    });
  });

  testWidgets("with the screen off, the lock screen gets the lyrics as they load, also after a failure", (
    tester,
  ) async {
    final playing = SelfRepair.playing;
    addTearDown(() => SelfRepair.playing = playing);
    SelfRepair.playing = () => Stream.value(true);
    SelfRepair.inFront = inFront;
    SelfRepair.firstPause = const Duration(milliseconds: 20);
    Future<void> phone(String state) => tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      "flutter/lifecycle",
      const StringCodec().encodeMessage("AppLifecycleState.$state"),
      (_) {},
    );
    // As in the app: this has Riverpod wait for frames, and there are none from here on.
    await tester.pumpWidget(UncontrolledProviderScope(container: container, child: const SizedBox()));
    for (final state in ["resumed", "inactive", "hidden", "paused"]) {
      await phone(state);
    }
    lrclib = () => http.Response('{"plainLyrics":"From LRCLIB"}', 200);
    await tester.runAsync(() async {
      // Made here, as a failure doesn't cross from one error zone to another.
      failWith(server.lyrics = Completer(), lost);
      server.info.complete(_info(lyrics: true));
      await play(song(hasLyrics: true), () async {
        String? lockScreen() => seen.last.valueOrNull?.lyrics?.lyrics?.single.text;
        container.read(currentTrackMetadataProvider); // as the player does when the song changes
        await settle();
        expect(lockScreen(), "From LRCLIB");
        server.lyrics = Completer()..complete(_lyrics("Hello"));
        await Future<void>.delayed(const Duration(milliseconds: 100));
        await settle();
        expect(lockScreen(), "Hello");
      });
    });
    expect(tester.binding.hasScheduledFrame, isFalse);
    for (final state in ["hidden", "inactive", "resumed"]) {
      await phone(state);
    }
    await tester.pumpWidget(const SizedBox());
  });

  test("lyrics the server no longer has aren't asked for again", () async {
    failWith(server.lyrics, chopper.ChopperHttpException(chopper.Response<Object>(http.Response("", 404), null)));
    server.info.complete(_info(lyrics: true));
    final errors = <LogRecord>[];
    final listening = Logger.root.onRecord.where((it) => it.level >= Level.SEVERE).listen(errors.add);
    addTearDown(listening.cancel);
    await play(song(hasLyrics: true), () async {
      expect(errors, isEmpty, reason: "an error would have the logs uploaded");
      SelfRepair.instance.retryNow();
      await settle();
      expect(server.asked.where((it) => it == "lyrics"), hasLength(1));
      expect(withLyrics().isLoading, isFalse);
      expect(withLyrics().valueOrNull?.hasLyrics, isTrue, reason: "the page says they couldn't be loaded");
      expect(lrclibAsked, greaterThan(0));
    });
  });

  group("the DJ waits for the first sung line", () {
    const timed = '{"syncedLyrics":"[00:12.00]Hello"}';
    setUp(() {
      SharedPreferencesAsyncPlatform.instance = InMemorySharedPreferencesAsync.empty();
      DjIntroTiming.reset();
    });

    Future<Duration?> start(FinampQueueItem item) =>
        http.runWithClient(() => DjIntroTiming.vocalStart(item), () => MockClient((request) async => lrclib()));

    test("in the server's lyrics, without waiting for the song's details", () async {
      server.lyrics.complete(LyricDto(lyrics: [LyricLine(text: "Hello", start: 90000000)]));
      expect(await start(song(hasLyrics: true)), const Duration(seconds: 9));
    });

    test("in LRCLIB's if the server fails", () async {
      failWith(server.lyrics, lost);
      lrclib = () => http.Response(timed, 200);
      expect(await start(song(hasLyrics: true)), const Duration(seconds: 12));
    });

    test("and looks again if it isn't known whether there are any", () async {
      failWith(server.info, lost);
      final playing = song();
      expect(await start(playing), isNull);
      server.info = Completer()..complete(_info(lyrics: true));
      server.lyrics.complete(LyricDto(lyrics: [LyricLine(text: "Hello", start: 90000000)]));
      await pumpEventQueue();
      expect(await start(playing), const Duration(seconds: 9));
    });

    for (final (who, status) in [("neither can be asked", 500), ("only LRCLIB can, and has none", 404)]) {
      test("and looks again next time if $who", () async {
        failWith(server.lyrics, lost);
        lrclib = () => http.Response("", status);
        final playing = song(hasLyrics: true);
        expect(await start(playing), isNull);
        server.lyrics = Completer()..complete(LyricDto(lyrics: [LyricLine(text: "Hello", start: 90000000)]));
        await pumpEventQueue();
        expect(await start(playing), const Duration(seconds: 9));
      });
    }
  });

  group("offline", () {
    setUp(() => FinampSetters.setIsOffline(true));

    /// A downloaded song that has lyrics on the server.
    FinampQueueItem downloadedSong() {
      final playing = song(hasLyrics: true);
      final item = playing.baseItem..mediaSources = _info(lyrics: true).mediaSources;
      downloads.downloaded = DownloadStub.fromItem(type: DownloadItemType.track, item: item).asItem(null)
        ..state = DownloadItemState.complete;
      return playing;
    }

    test("a downloaded song shows its details and the lyrics downloaded with it", () async {
      final playing = downloadedSong();
      downloads.lyrics = _lyrics("Saved");
      await play(playing, () async {
        expect(details()?.isDownloaded, isTrue);
        expect(shownLyrics(), "Saved");
        expect(server.asked, isEmpty);
      });
    });

    test("LRCLIB isn't asked for lyrics that weren't downloaded", () async {
      await play(downloadedSong(), () async {
        expect(details(), isNotNull);
        expect(withLyrics().isLoading, isFalse);
        expect(shownLyrics(), isNull);
        expect(lrclibAsked, 0);
      });
    });

    test("nothing is asked for a song that isn't downloaded", () async {
      await play(song(hasLyrics: true), () async {
        expect(server.asked, isEmpty);
        expect(lrclibAsked, 0);
        expect(details(), isNull);
        expect(withLyrics().isLoading, isFalse);
      });
    });
  });
}
