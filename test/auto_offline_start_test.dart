import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:finamp/hive_registrar.g.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/locale_adapter.dart';
import 'package:finamp/models/theme_mode_adapter.dart';
import 'package:finamp/services/auto_offline_switch.dart';
import 'package:finamp/services/downloads_service.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/music_player_background_task.dart';
import 'package:finamp/services/network_manager.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:hive_ce_flutter/adapters.dart';
import 'package:rxdart/rxdart.dart';

class _Player extends Fake implements MusicPlayerBackgroundTask {
  @override
  final BehaviorSubject<PlaybackState> playbackState = BehaviorSubject.seeded(PlaybackState());
  @override
  final BehaviorSubject<MediaItem?> mediaItem = BehaviorSubject.seeded(null);
}

class _User extends Fake implements FinampUserHelper {
  @override
  FinampUser? get currentUser => null;
}

class _Server extends Fake implements JellyfinApiHelper {
  int renewed = 0;

  @override
  void renewConnections() => renewed++;
}

class _Downloads extends Fake implements DownloadsService {
  @override
  void updateDownloadCounts() {}
  @override
  Map<String, int> get downloadCounts => {'sync': 0};
  @override
  Map<DownloadItemState, int> get downloadStatuses => {for (final it in DownloadItemState.values) it: 0};
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = binding.defaultBinaryMessenger;
  final server = _Server();
  var networks = ['none'];
  late MockStreamHandlerEventSink phone;

  /// The phone changes networks, and says so.
  void change(List<String> to) => phone.success(networks = to);

  Future<void> pass(int milliseconds) => Future<void>.delayed(Duration(milliseconds: milliseconds));
  bool offline() => FinampSettingsHelper.finampSettings.isOffline;

  setUpAll(() async {
    Hive.registerAdapters();
    Hive.registerAdapter(ThemeModeAdapter());
    Hive.registerAdapter(ColorAdapter());
    Hive.registerAdapter(LocaleAdapter());
    final folder = await Directory.systemTemp.createTemp('finamp-auto-offline-');
    addTearDown(() => folder.delete(recursive: true));
    Hive.init(folder.path);
    final box = await Hive.openBox<FinampSettings>('FinampSettings');
    await box.put(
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
    messenger.setMockMethodCallHandler(
      const MethodChannel('dev.fluttercommunity.plus/connectivity'),
      (_) async => networks,
    );
    messenger.setMockStreamHandler(
      const EventChannel('dev.fluttercommunity.plus/connectivity_status'),
      MockStreamHandler.inline(
        onListen: (_, sink) {
          phone = sink;
          sink.success(networks);
        },
      ),
    );
    GetIt.instance
      ..registerSingleton<ProviderContainer>(ProviderContainer())
      ..registerSingleton<FinampUserHelper>(_User())
      ..registerSingleton<JellyfinApiHelper>(server)
      ..registerSingleton<DownloadsService>(_Downloads())
      ..registerSingleton<MusicPlayerBackgroundTask>(_Player());
    await GetIt.instance<ProviderContainer>().read(finampSettingsProvider.future);
    AutoOfflineSwitch.offlineAfter = const Duration(milliseconds: 60);
    AutoOfflineSwitch.onlineAfter = const Duration(milliseconds: 20);
  });

  // One after the other, as in the app: it follows the network from its start to its end.
  test('it follows the network from the start of the app', () async {
    AutoOffline.startWatching();
    await pass(30);
    expect(offline(), isFalse, reason: 'not before it has lasted');
    await pass(150);
    expect(offline(), isTrue);

    change(['mobile']);
    await pass(100);
    expect(offline(), isFalse);
    expect(server.renewed, 1);

    change(['wifi']);
    await pass(100);
    expect(offline(), isFalse);
    expect(server.renewed, 2);
    change(['wifi']);
    await pass(20);
    expect(server.renewed, 2, reason: 'the same network');
  });

  test('a VPN with nothing underneath is no connection, and a tethered phone is one', () async {
    change(['vpn']);
    await pass(200);
    expect(offline(), isTrue);
    change(['bluetooth']);
    await pass(100);
    expect(offline(), isFalse);
    change(['vpn', 'wifi']);
    await pass(200);
    expect(offline(), isFalse);
  });

  test('switched by hand, it stays that way until the automation is turned on again', () async {
    FinampSetters.setAutoOfflineListenerActive(false);
    FinampSetters.setIsOffline(true);
    await pass(50);
    change(['mobile']);
    await pass(200);
    expect(offline(), isTrue);
    FinampSetters.setAutoOfflineListenerActive(true);
    await pass(100);
    expect(offline(), isFalse);
  });

  for (final away in ['paused', 'detached']) {
    test('opened again after its screen was $away, it looks again and gets new connections', () async {
      Future<void> phone(String state) => messenger.handlePlatformMessage(
        'flutter/lifecycle',
        const StringCodec().encodeMessage('AppLifecycleState.$state'),
        (_) {},
      );
      change([away == 'paused' ? 'wifi' : 'mobile']); // the same twice isn't reported
      await pass(100);
      await phone('resumed');
      await phone(away);
      await pass(50);
      expect(offline(), isFalse);
      networks = ['none']; // without a word, as Android does in the background
      final before = server.renewed;
      await phone('resumed');
      await pass(200);
      expect(offline(), isTrue);
      expect(server.renewed, before + 1);
    });
  }
}
