import 'dart:io';

import 'package:finamp/components/MusicScreen/item_wrapper.dart';
import 'package:finamp/components/confirmation_prompt_dialog.dart';
import 'package:finamp/components/global_snackbar.dart';
import 'package:finamp/hive_registrar.g.dart';
import 'package:finamp/l10n/app_localizations.dart';
import 'package:finamp/l10n/app_localizations_en.dart';
import 'package:finamp/menus/components/menuEntries/redownload_menu_entry.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/models/locale_adapter.dart';
import 'package:finamp/models/theme_mode_adapter.dart';
import 'package:finamp/services/downloads_service.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:hive_ce_flutter/adapters.dart';

class _User extends Fake implements FinampUserHelper {
  @override
  FinampUser? get currentUser => null;
}

class _Downloads extends Fake implements DownloadsService {
  int size = 0;
  DownloadItemStatus status = DownloadItemStatus.required;
  final again = <String>[];

  @override
  Future<int> getFileSize(DownloadStub item) async => size;
  @override
  DownloadItemStatus getStatus(DownloadStub stub, int? children) => status;
  @override
  Future<void> redownload(DownloadStub stub, {required Future<bool> Function() stillPossible}) async =>
      again.add(stub.name);
}

class _Server extends Fake implements JellyfinApiHelper {
  bool there = true;

  @override
  Future<bool> pingActiveServer() async => there;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final l10n = AppLocalizationsEn();
  final downloads = _Downloads();
  final server = _Server();
  var networks = ['wifi'];
  late ProviderContainer container;

  setUpAll(() async {
    Hive.registerAdapters();
    Hive.registerAdapter(ThemeModeAdapter());
    Hive.registerAdapter(ColorAdapter());
    Hive.registerAdapter(LocaleAdapter());
    final folder = await Directory.systemTemp.createTemp('finamp-home-tile-');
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
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('dev.fluttercommunity.plus/connectivity'),
      (_) async => networks,
    );
    container = ProviderContainer();
    GetIt.instance
      ..registerSingleton<ProviderContainer>(container)
      ..registerSingleton<FinampUserHelper>(_User())
      ..registerSingleton<DownloadsService>(downloads)
      ..registerSingleton<JellyfinApiHelper>(server);
    await container.read(finampSettingsProvider.future);
  });

  setUp(() {
    downloads
      ..again.clear()
      ..size = 0
      ..status = DownloadItemStatus.required;
    networks = ['wifi'];
    server.there = true;
  });

  Widget app(Widget home) => UncontrolledProviderScope(
    container: container,
    child: MaterialApp(
      navigatorKey: GlobalSnackbar.rawMaterialAppNavigatorKey,
      scaffoldMessengerKey: GlobalSnackbar.rawMaterialAppScaffoldKey,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      home: Scaffold(body: home),
    ),
  );

  testWidgets("a tile shows the new version of its item once that's there", (tester) async {
    Widget tile(String name) => app(
      Center(
        child: SizedBox(
          width: 100,
          height: 220,
          child: ItemWrapper(
            key: const ValueKey('album'),
            item: BaseItemDto(id: const BaseItemId('album'), name: name, type: 'MusicAlbum'),
            isGrid: true,
            forHomeScreen: true,
          ),
        ),
      ),
    );
    await tester.pumpWidget(tile('Old name'));
    expect(find.text('Old name'), findsOneWidget);
    await tester.pumpWidget(tile('New name'));
    await tester.pump();
    expect(find.text('New name'), findsOneWidget);
  });

  group('downloading again', () {
    final song = DownloadStub.fromItem(
      type: DownloadItemType.track,
      item: BaseItemDto(id: const BaseItemId('song'), name: 'Song', type: 'Audio'),
    );

    Future<void> ask(WidgetTester tester) async {
      await tester.pumpWidget(
        app(
          Builder(
            builder: (context) =>
                TextButton(onPressed: () => startRedownload(context, song), child: const Text('Again')),
          ),
        ),
      );
      await tester.tap(find.text('Again'));
      await tester.pumpAndSettle();
    }

    testWidgets('starts right away when it is little', (tester) async {
      downloads.size = 400 * 1024 * 1024;
      await ask(tester);
      expect(downloads.again, ['Song']);
      expect(find.text(l10n.redownloadQueued), findsOneWidget);
      await tester.pumpAndSettle(const Duration(seconds: 5));
    });

    testWidgets('asks first when it is a lot', (tester) async {
      downloads.size = 600 * 1024 * 1024;
      await ask(tester);
      expect(downloads.again, isEmpty);
      expect(find.byType(ConfirmationPromptDialog), findsOneWidget);
      expect(find.textContaining('600'), findsOneWidget);
      await tester.tap(find.text(l10n.genericCancel));
      await tester.pumpAndSettle();
      expect(downloads.again, isEmpty);

      await ask(tester);
      await tester.tap(find.text(l10n.redownloadItem));
      await tester.pumpAndSettle();
      expect(downloads.again, ['Song']);
      await tester.pumpAndSettle(const Duration(seconds: 5));
    });

    testWidgets("isn't started where the new files would have to wait, as the old ones go first", (tester) async {
      server.there = false; // with a network, but not to there
      await ask(tester);
      expect(find.text(l10n.connectionFailed), findsOneWidget);
      expect(downloads.again, isEmpty);
      server.there = true;
      await tester.pumpAndSettle(const Duration(seconds: 5));

      networks = ['mobile'];
      FinampSetters.setRequireWifiForDownloads(true);
      await ask(tester);
      expect(find.text(l10n.redownloadNeedsWifi), findsOneWidget);
      expect(downloads.again, isEmpty);
      await tester.pumpAndSettle(const Duration(seconds: 5));

      FinampSetters.setRequireWifiForDownloads(false);
      await ask(tester);
      expect(downloads.again, ['Song']);
      await tester.pumpAndSettle(const Duration(seconds: 5));
    });

    testWidgets("isn't started either when that changed before the listener answered", (tester) async {
      downloads.size = 600 * 1024 * 1024;
      FinampSetters.setRequireWifiForDownloads(true);
      await ask(tester);
      networks = ['mobile'];
      await tester.tap(find.text(l10n.redownloadItem));
      await tester.pumpAndSettle();
      expect(find.text(l10n.redownloadNeedsWifi), findsOneWidget);
      expect(downloads.again, isEmpty);
      FinampSetters.setRequireWifiForDownloads(false);
      await tester.pumpAndSettle(const Duration(seconds: 5));
    });

    test('is in the menu of what is downloaded, on its own or with something else, while online', () {
      bool offered() => RedownloadMenuEntry(baseItem: song.baseItem!).isVisible;
      expect(offered(), isTrue);
      downloads.status = DownloadItemStatus.incidental;
      expect(offered(), isTrue);
      downloads.status = DownloadItemStatus.notNeeded;
      expect(offered(), isFalse);
      downloads.status = DownloadItemStatus.required;
      FinampSetters.setIsOffline(true);
      expect(offered(), isFalse);
      FinampSetters.setIsOffline(false);
    });
  });
}
