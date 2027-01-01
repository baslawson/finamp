// Tapping a genre or an album in the player without a connection says so.
import 'dart:io';

import 'package:finamp/components/PlayerScreen/album_chip.dart';
import 'package:finamp/components/PlayerScreen/genre_chip.dart';
import 'package:finamp/components/global_snackbar.dart';
import 'package:finamp/hive_registrar.g.dart';
import 'package:finamp/l10n/app_localizations.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/models/locale_adapter.dart';
import 'package:finamp/models/theme_mode_adapter.dart';
import 'package:finamp/services/downloads_service.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:hive_ce_flutter/adapters.dart';

class _Server extends Fake implements JellyfinApiHelper {
  @override
  Future<BaseItemDto> getItemById(BaseItemId itemId) async => throw const SocketException('Failed host lookup');
}

class _Downloads extends Fake implements DownloadsService {}

void main() {
  late Directory folder;
  late ProviderContainer providers;
  setUpAll(() async {
    Hive.registerAdapters();
    Hive.registerAdapter(ThemeModeAdapter());
    Hive.registerAdapter(ColorAdapter());
    Hive.registerAdapter(LocaleAdapter());
    folder = await Directory.systemTemp.createTemp('finamp-taps-');
    Hive.init(folder.path);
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
    providers = ProviderContainer();
    await providers.read(finampSettingsProvider.future);
    GetIt.instance.registerSingleton<JellyfinApiHelper>(_Server());
    GetIt.instance.registerSingleton<DownloadsService>(_Downloads());
  });
  tearDownAll(() async {
    providers.dispose();
    await GetIt.instance.reset();
    await Hive.close();
    await folder.delete(recursive: true);
  });

  for (final (name, chip) in [
    (
      'Rock',
      GenreChips(
        parentType: BaseItemDtoType.track,
        genres: [NameLongIdPair(name: 'Rock', id: const BaseItemId('rock'))],
      ),
    ),
    (
      'Nevermind',
      AlbumChip(
        item: BaseItemDto(
          id: const BaseItemId('song'),
          name: 'Song',
          type: 'Audio',
          album: 'Nevermind',
          albumId: const BaseItemId('album'),
        ),
      ),
    ),
  ]) {
    testWidgets(name, (tester) async {
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: providers,
          child: MaterialApp(
            navigatorKey: GlobalSnackbar.rawMaterialAppNavigatorKey,
            scaffoldMessengerKey: GlobalSnackbar.rawMaterialAppScaffoldKey,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(body: chip),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text(name));
      await tester.pumpAndSettle();
      final l10n = await AppLocalizations.delegate.load(const Locale('en'));
      expect(find.text(l10n.connectionFailed), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    });
  }
}
