// The real player and its handler, over a stand-in for the phone's side of it that behaves like AudioPlayer.java.
import 'dart:async';
import 'dart:io';
import 'package:audio_service/audio_service.dart';
import 'package:finamp/hive_registrar.g.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/locale_adapter.dart';
import 'package:finamp/models/theme_mode_adapter.dart';
import 'package:finamp/services/android_auto_helper.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/music_player_background_task.dart';
import 'package:finamp/services/network_status.dart';
import 'package:finamp/services/playback_recovery.dart';
import 'package:finamp/services/queue_service.dart';
import 'package:finamp/services/radio_service_helper.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:hive_ce_flutter/adapters.dart';
import 'package:just_audio/just_audio.dart' show ShuffleOrder;
// ignore: depend_on_referenced_packages
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:logging/logging.dart';
// ignore: depend_on_referenced_packages
import 'package:media_kit/media_kit.dart' show MediaKit;
import 'package:rxdart/rxdart.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';

String error(String code) => 'Source error [ERROR_CODE_$code <- a <- b]';
final failed = error('IO_NETWORK_CONNECTION_FAILED');
late Directory folder;

class Paths extends PathProviderPlatform {
  @override
  Future<String?> getTemporaryPath() async => folder.path;
  @override
  Future<String?> getApplicationSupportPath() async => getTemporaryPath();
  @override
  Future<String?> getApplicationDocumentsPath() async => getTemporaryPath();
}

/// One native ExoPlayer wrapper per init, behaving like AudioPlayer.java.
class Native {
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final loads = <(int, int)>[]; // index, position ms

  /// What's asked of all players together.
  final calls = <MethodCall>[];
  bool offline = false;

  /// Songs that fail to load, and how.
  final broken = <int, String>{};

  /// How long each platform call takes, and starting a player.
  Duration call = Duration.zero, init = Duration.zero;
  Duration latency = const Duration(milliseconds: 20);
  Device? device;

  void install() {
    messenger.setMockMethodCallHandler(const MethodChannel('com.ryanheise.just_audio.methods'), (call) async {
      final args = call.arguments as Map<Object?, Object?>? ?? {};
      calls.add(call);
      if (call.method == 'init') {
        await Future<void>.delayed(init);
        final id = args['id']! as String;
        final d = device = Device(this);
        messenger.setMockStreamHandler(
          EventChannel('com.ryanheise.just_audio.events.$id'),
          MockStreamHandler.inline(
            onListen: (_, sink) {
              d.sink = sink;
              if (!d.ready.isCompleted) d.ready.complete();
            },
            onCancel: (_) => d.disposed = true,
          ),
        );
        messenger.setMockStreamHandler(
          EventChannel('com.ryanheise.just_audio.data.$id'),
          MockStreamHandler.inline(onListen: (_, _) {}),
        );
        messenger.setMockMethodCallHandler(MethodChannel('com.ryanheise.just_audio.methods.$id'), d.handle);
      }
      if (call.method == 'disposePlayer') device?.disposed = true;
      return <String, Object?>{};
    });
  }
}

class Device {
  Device(this.native);
  final Native native;
  late MockStreamHandlerEventSink sink;
  final ready = Completer<void>();
  bool disposed = false, emptied = false;
  int state = 0, index = 0, position = 0, generation = 0;
  String? error;
  double volume = 1;

  void emit() {
    if (disposed) return;
    try {
      sink.success({
        'processingState': state,
        'updateTime': DateTime.now().millisecondsSinceEpoch,
        'updatePosition': position * 1000,
        'bufferedPosition': position * 1000,
        'duration': state < 2 ? null : const Duration(minutes: 4).inMicroseconds,
        'currentIndex': index,
        'errorCode': error == null ? null : 0,
        'errorMessage': error,
      });
    } on StateError {
      disposed = true; // put away already
    }
  }

  /// The last song plays to its end.
  void end() {
    position = const Duration(minutes: 4).inMilliseconds;
    state = 4;
    emit();
  }

  /// The song ends, and the next one plays.
  void next() {
    position = 0;
    index++;
    emit();
  }

  /// The source fails while playing: sendError().
  void fail(int atMs, [String? message]) {
    position = atMs;
    state = 0;
    error = message ?? failed;
    emit();
  }

  Future<Object?> handle(MethodCall call) async {
    final args = call.arguments as Map<Object?, Object?>? ?? {};
    if (native.call > Duration.zero) await Future<void>.delayed(native.call);
    if (call.method == 'concatenatingRemoveRange' && args['startIndex'] == 0 && state != 0) {
      // ExoPlayer: an emptied playlist has ended, which also answers a load still going on.
      state = 4;
      emptied = true;
      emit();
    }
    if (call.method == 'load') {
      emptied = false;
      await ready.future;
      final owner = ++generation;
      index = args['initialIndex'] as int? ?? 0;
      final at = (args['initialPosition'] as int? ?? 0) ~/ 1000;
      native.loads.add((index, at));
      state = 1;
      error = null;
      emit(); // updatePosition() before setMediaSources: where the player was, 0 for a new one
      await Future<void>.delayed(native.latency);
      if (emptied && owner == generation) return {'duration': null};
      if (owner != generation || disposed) throw PlatformException(code: 'abort', message: 'Connection aborted');
      position = at;
      if (native.offline || native.broken.containsKey(index)) {
        position = 0;
        state = 0;
        error = native.broken[index] ?? failed;
        emit();
        throw PlatformException(code: '0', message: error, details: {'index': index});
      }
      state = 3;
      emit();
      return {'duration': const Duration(minutes: 4).inMicroseconds};
    }
    if (call.method == 'setVolume') volume = args['volume']! as double;
    if (call.method == 'seek' && state > 1) {
      if (state == 4) state = 3; // ExoPlayer: loaded, so ready again
      index = args['index'] as int? ?? index;
      position = (args['position'] as int? ?? 0) ~/ 1000;
      emit();
    }
    return <String, Object?>{};
  }
}

class Queue extends Fake implements QueueService {
  Queue(this.player);
  final MusicPlayerBackgroundTask Function() player;
  @override
  Future<void> duringPlayerReload(int initialIndex, Future<void> Function() reload) => reload();

  /// Makes the queue afresh, as after what's downloaded changed.
  Future<void> Function() reload = () async {};
  @override
  Future<void> reloadQueue({bool archiveQueue = false}) => reload();

  /// Loads the saved queue, which may fail.
  Future<bool> Function() restore = () async => false;
  @override
  Future<bool> ensureQueueLoaded({bool Function()? stillWanted}) => restore();
  @override
  FinampQueueItem? getCurrentTrack() => player().sequenceState.currentSource?.tag as FinampQueueItem?;
  @override
  FinampQueueInfo getQueue() => FinampQueueInfo(
    id: 'q',
    previousTracks: [],
    nextUp: [],
    queue: [],
    currentTrack: getCurrentTrack(),
    source: QueueService.savedQueueSource,
    saveState: SavedQueueState.saving,
    sourceLibrary: null,
  );
  @override
  FinampPlaybackOrder get playbackOrder =>
      player().sequenceState.shuffleModeEnabled ? FinampPlaybackOrder.shuffled : FinampPlaybackOrder.linear;
  @override
  List<FinampQueueItem> peekQueue({int? next, int previous = 0, bool current = false}) => [];
  @override
  FinampLoopMode get loopMode => FinampLoopMode.none;

  /// Whether the next queue is the same one reloaded.
  bool reloading = false;
  @override
  bool isReloadOf(String? before, String id) => reloading;
  @override
  bool wasReloaded(String id) => reloading;
  @override
  Logger get queueServiceLogger => Logger('queue');
  final infos = BehaviorSubject<FinampQueueInfo?>.seeded(null);
  @override
  BehaviorSubject<FinampQueueInfo?> getQueueStream() => infos;
  final tracks = BehaviorSubject<FinampQueueItem?>.seeded(null);
  @override
  BehaviorSubject<FinampQueueItem?> getCurrentTrackStream() => tracks;
  Duration? saved;
  @override
  void saveNow() => saved = player().playbackPosition;
}

class Users extends Fake implements FinampUserHelper {
  @override
  FinampUser? get currentUser => null;
}

class Auto extends Fake implements AndroidAutoHelper {}

FinampQueueItem song(String name) => FinampQueueItem(
  item: MediaItem(
    id: name,
    title: name,
    duration: const Duration(minutes: 4),
    extras: {
      'itemJson': <String, dynamic>{'Id': name, 'Name': name, 'Type': 'Audio'},
      'downloadedTrackPath': '/music/$name.flac',
      'isOffline': false,
      'shouldTranscode': false,
    },
  ),
  source: QueueService.savedQueueSource,
);

late Native native;
late MusicPlayerBackgroundTask player;
late Queue queue;
bool online = true;
final states = <PlaybackState>[];
final network = StreamController<bool>.broadcast(sync: true);

Future<void> setUpEverything() async {
  TestWidgetsFlutterBinding.ensureInitialized();
  folder = await Directory.systemTemp.createTemp('finamp_connection');
  PathProviderPlatform.instance = Paths();
  SharedPreferencesAsyncPlatform.instance = InMemorySharedPreferencesAsync.empty();
  Hive.init(folder.path);
  Hive.registerAdapters();
  Hive.registerAdapter(ThemeModeAdapter());
  Hive.registerAdapter(ColorAdapter());
  Hive.registerAdapter(LocaleAdapter());
  final box = await Hive.openBox<FinampSettings>('FinampSettings');
  final settings = FinampSettings(
    downloadLocations: [],
    downloadLocationsMap: {},
    tabSortBy: {},
    tabSortOrder: {},
    homeScreenConfiguration: const FinampHomeScreenConfiguration(actions: [], sections: []),
    gridImageSize: 130,
    homeScreenImageSize: 90,
    deviceId: 'test',
  );
  settings.audioFadeInDuration = Duration.zero;
  settings.audioFadeOutDuration = Duration.zero;
  await box.put('FinampSettings', settings);
  final container = ProviderContainer(
    overrides: [
      // Only asked with Radio on; working it out takes the downloads and the queue.
      currentRadioAvailabilityStatusProvider.overrideWithValue(RadioModeAvailabilityStatus.available),
    ],
  );
  // The player reads the settings as soon as it's made.
  await container.read(finampSettingsProvider.future);
  GetIt.instance.registerSingleton<ProviderContainer>(container);
  GetIt.instance.registerSingleton<FinampUserHelper>(Users());
  GetIt.instance.registerSingleton<AndroidAutoHelper>(Auto());
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(const MethodChannel('com.ryanheise.audio_session'), (call) async => null);
  messenger.setMockMethodCallHandler(const MethodChannel('com.ryanheise.android_audio_manager'), (call) async => null);
  messenger.setMockMethodCallHandler(const MethodChannel('window_manager'), (call) async => null);
  native = Native()..install();
  // On Linux the player wants libmpv, though nothing here plays through it: any library will do.
  MediaKit.ensureInitialized(libmpv: 'libc.so.6');
  MusicPlayerBackgroundTask.connectionWait = () => ConnectionWait(
    patience: const Duration(milliseconds: 1500),
    firstPause: const Duration(milliseconds: 100),
    longestPause: const Duration(milliseconds: 200),
  );
  final channels = JustAudioPlatform.instance;
  player = MusicPlayerBackgroundTask();
  JustAudioPlatform.instance = channels;
  queue = Queue(() => player);
  GetIt.instance.registerSingleton<QueueService>(queue);
  GetIt.instance.registerSingleton<MusicPlayerBackgroundTask>(player);
  NetworkStatus.hasNetwork = () async => online;
  NetworkStatus.changes = () => network.stream;
  player.playbackState.listen((s) => states.add(s));
}

String get current => (player.sequenceState.currentSource?.tag as FinampQueueItem?)?.item.title ?? '-';
Future<void> wait(int ms) => Future<void>.delayed(Duration(milliseconds: ms));
void back() {
  online = true;
  native.offline = false;
  network.add(true);
}

Future<List<FinampQueueItem>> load(
  List<String> names, {
  int index = 0,
  Duration? at,
  ShuffleOrder? order,
  bool play = true,
}) async {
  final items = [for (final n in names) song(n)];
  await player.setQueueItems(items, initialIndex: index, initialPosition: at ?? Duration.zero, shuffleOrder: order);
  if (play) unawaited(player.play());
  await wait(100);
  return items;
}
