// Hearts after another login, headphones that connect while their page is open, going back during a login, the quiz
// without a connection, and an offline mix that failed halfway.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:chopper/chopper.dart' show ChopperHttpException, Response;
import 'package:finamp/components/LoginScreen/login_authentication_page.dart';
import 'package:finamp/components/LoginScreen/login_flow.dart';
import 'package:finamp/components/global_snackbar.dart';
import 'package:finamp/components/headphone_tone_controls.dart';
import 'package:finamp/l10n/app_localizations.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/screens/quiz_screen.dart';
import 'package:finamp/screens/view_selector.dart';
import 'package:finamp/services/device_sound_profiles.dart';
import 'package:finamp/services/downloads_service.dart';
import 'package:finamp/services/favorite_provider.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/headphone_eq_service.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/offline_dj_library.dart';
import 'package:finamp/services/offline_mix_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:just_audio/just_audio.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'player_harness.dart';

class _Server extends Fake implements JellyfinApiHelper {
  Completer<void>? login;
  final made = <String>[];
  Object? failing;
  bool heart = false;
  Completer<void>? hold;

  @override
  Uri? baseUrlTemp;
  @override
  Future<void> authenticateViaName({required String username, String? password}) => login!.future;
  @override
  Future<void> updateCapabilities(ClientCapabilities capabilities) async {}

  @override
  Future<NewPlaylistResponse> createNewPlaylist(NewPlaylist newPlaylist) async {
    made.add(newPlaylist.name!);
    return NewPlaylistResponse(id: BaseItemId('playlist${made.length}'));
  }

  @override
  Future<BaseItemDto> getItemById(BaseItemId itemId) async {
    if (failing case final error?) throw error;
    await hold?.future;
    return BaseItemDto(
      id: itemId,
      type: 'Playlist',
      name: 'Mix',
      userData: UserItemDataDto(playbackPositionTicks: 0, playCount: 0, isFavorite: heart, played: false),
    );
  }
}

class _Users extends Fake implements FinampUserHelper {
  String id = 'me';
  @override
  FinampUser? get currentUser => FinampUser(
    id: id,
    publicAddress: '',
    localAddress: '',
    preferLocalNetwork: false,
    isLocal: false,
    accessToken: '',
    serverId: '',
  );
  @override
  String? get currentUserId => 'me';
}

class _Downloads extends Fake implements DownloadsService {
  @override
  bool? isFavorite(BaseItemDto item) => null;
}

Widget _app(Widget home) => UncontrolledProviderScope(
  container: GetIt.instance<ProviderContainer>(),
  child: MaterialApp(
    // ignore: deprecated_member_use_from_same_package
    scaffoldMessengerKey: GlobalSnackbar.rawMaterialAppScaffoldKey,
    navigatorKey: GlobalSnackbar.rawMaterialAppNavigatorKey,
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    routes: {ViewSelector.routeName: (_) => const Text('Logged in')},
    home: home,
  ),
);

void main() {
  final server = _Server(), users = _Users();
  setUpAll(() async {
    await setUpEverything();
    GetIt.instance.unregister<FinampUserHelper>();
    GetIt.instance
      ..registerSingleton<FinampUserHelper>(users)
      ..registerSingleton<DownloadsService>(_Downloads())
      ..registerSingleton<JellyfinApiHelper>(server);
  });
  tearDownAll(() => folder.delete(recursive: true));

  test("a heart changed here doesn't stay for the next account", () async {
    final container = GetIt.instance<ProviderContainer>();
    BaseItemDto song({required bool favorite}) => BaseItemDto(
      id: const BaseItemId('a'),
      type: 'Audio',
      userData: UserItemDataDto(playbackPositionTicks: 0, playCount: 0, isFavorite: favorite, played: false),
    );
    final provider = isFavoriteProvider(song(favorite: false));
    container.read(provider.notifier).updateState(true);
    await pumpEventQueue();
    expect(container.read(isFavoriteProvider(song(favorite: false))), isTrue, reason: 'kept');
    container.invalidate(isFavoriteProvider);
    await pumpEventQueue();
    expect(container.read(isFavoriteProvider(song(favorite: false))), isFalse);
    expect(
      File('lib/services/jellyfin_api_helper.dart').readAsStringSync(),
      contains('invalidate(isFavoriteProvider)'),
    );
  });

  test('not for the song that was loaded last either, which is still listened to', () async {
    final container = GetIt.instance<ProviderContainer>();
    BaseItemDto song({required bool favorite}) => BaseItemDto(
      id: const BaseItemId('last'),
      type: 'Audio',
      userData: UserItemDataDto(playbackPositionTicks: 0, playCount: 0, isFavorite: favorite, played: false),
    );
    final listening = container.listen(isFavoriteProvider(song(favorite: true)), (_, _) {});
    addTearDown(listening.close);
    expect(listening.read(), isTrue);
    users.id = 'you';
    addTearDown(() => users.id = 'me');
    server.heart = true;
    container.invalidate(isFavoriteProvider);
    expect(container.read(isFavoriteProvider(song(favorite: false))), isFalse, reason: "not the other's");
    await pumpEventQueue();
    expect(listening.read(), isTrue, reason: 'what Jellyfin has for this account');
    // And back: what was loaded first isn't true any more either.
    users.id = 'me';
    server.heart = false;
    container.invalidate(isFavoriteProvider);
    await pumpEventQueue();
    expect(listening.read(), isFalse);
    // An answer for the account before comes too late.
    users.id = 'you';
    final slow = server.hold = Completer();
    container.invalidate(isFavoriteProvider);
    container.read(isFavoriteProvider(song(favorite: false)));
    await pumpEventQueue();
    server.hold = null;
    users.id = 'me';
    container.invalidate(isFavoriteProvider);
    container.read(isFavoriteProvider(song(favorite: false)));
    await pumpEventQueue();
    server.heart = true;
    slow.complete();
    await pumpEventQueue();
    expect(listening.read(), isFalse);
    server.heart = false;
  });

  testWidgets('headphones that connect while the page is open show their own sound', (tester) async {
    final prefs = SharedPreferencesAsync();
    await tester.runAsync(() => prefs.setString('headphoneTone', '{"bass":2}'));
    await tester.pumpWidget(
      _app(
        Scaffold(
          body: SingleChildScrollView(child: HeadphoneToneControls(equalizer: AndroidEqualizer())),
        ),
      ),
    );
    await tester.runAsync(() => wait(20));
    await tester.pump();
    double bass() => tester.widget<Slider>(find.byType(Slider).first).value;
    expect(bass(), 2);
    await tester.runAsync(() => prefs.setString('headphoneTone', '{"bass":-1}'));
    DeviceSoundProfiles.active = 'Headphones';
    addTearDown(() => DeviceSoundProfiles.active = null);
    DeviceSoundProfiles.changed.value++;
    await tester.runAsync(() => wait(20));
    await tester.pump();
    expect(bass(), -1);
    await tester.pumpWidget(const SizedBox());
    DeviceSoundProfiles.active = null;
    DeviceSoundProfiles.changed.value++;
    expect(tester.takeException(), isNull, reason: 'the page is gone');
  });

  test("a correction that arrives after other headphones connected isn't theirs", () async {
    final prefs = SharedPreferencesAsync();
    Future<HeadphoneCorrection?> select(bool wanted) => http.runWithClient(
      () => HeadphoneEqService.select((name: 'X', path: 'a/X', source: 'a'), AndroidEqualizer(), wanted: () => wanted),
      () => MockClient((_) async => http.Response('GraphicEQ: 20 1; 100 2', 200)),
    );
    expect(await select(false), isNull);
    expect(await prefs.getString('headphoneEqCorrection'), isNull);
    expect((await select(true))!.name, 'X');
    expect(jsonDecode((await prefs.getString('headphoneEqCorrection'))!), containsPair('name', 'X'));
  });

  testWidgets('going back waits for a login that is running', (tester) async {
    Future<void> settle() async {
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 400));
      }
    }

    tester.view.physicalSize = const Size(1200, 3000);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_app(const Scaffold(body: LoginFlow())));
    unawaited(loginNavigatorKey.currentState!.pushNamed(LoginAuthenticationPage.routeName));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField).first, 'me');
    server.login = Completer();
    await tester.tap(find.text('Log In').last);
    await tester.pump();
    await tester.binding.handlePopRoute();
    await settle();
    expect(find.byType(LoginAuthenticationPage), findsOneWidget);
    server.login!.completeError(StateError('wrong password'));
    await settle();
    await tester.binding.handlePopRoute();
    await settle();
    expect(find.byType(LoginAuthenticationPage), findsNothing, reason: 'it failed, so nothing is in the way');
    unawaited(loginNavigatorKey.currentState!.pushNamed(LoginAuthenticationPage.routeName));
    await settle();
    await tester.enterText(find.byType(TextFormField).first, 'me');
    server.login = Completer();
    await tester.tap(find.text('Log In').last);
    await tester.pump();
    server.login!.complete();
    await settle();
    expect(find.text('Logged in'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(seconds: 30));
  });

  test('a quiz question waits for the connection, but not for a song that cannot be played', () {
    expect(quizConnectionFailed(PlayerException(0, 'ERROR_CODE_IO_NETWORK_CONNECTION_FAILED', 0)), isTrue);
    expect(quizConnectionFailed(const SocketException('gone')), isTrue);
    expect(quizConnectionFailed(PlayerException(0, 'ERROR_CODE_DECODING_FAILED', 0)), isFalse);
  });

  test('an offline mix that failed halfway takes its playlist when tried again', () async {
    await load(['a'], play: false);
    Future<OfflineDjMix> create([String name = 'Trip']) =>
        OfflineMixService.create(name: name, limit: 20, includeDj: false);
    server.failing = const SocketException('gone');
    await expectLater(create(), throwsA(isA<SocketException>()));
    // A server that's starting again.
    server.failing = ChopperHttpException(Response<Object>(http.Response('', 503), null));
    await expectLater(create(), throwsA(isA<ChopperHttpException>()));
    expect(server.made, ['Trip']);
    server.failing = null;
    expect((await create()).playlist.id.raw, 'playlist1');
    // Once it's there, another is another.
    expect((await create()).playlist.id.raw, 'playlist2');
    server.failing = const SocketException('gone');
    await expectLater(create('A'), throwsA(anything));
    server.failing = null;
    expect((await create('B')).playlist.id.raw, 'playlist4');
    // One that's gone isn't asked for again and again.
    server.failing = const SocketException('gone');
    await expectLater(create('C'), throwsA(anything));
    server.failing = StateError('Not found');
    await expectLater(create('C'), throwsA(anything));
    server.failing = null;
    expect((await create('C')).playlist.id.raw, 'playlist6');
  });
}
