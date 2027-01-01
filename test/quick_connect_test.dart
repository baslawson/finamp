// Quick Connect: a short loss of the connection doesn't end it, and only the code on screen counts.
import 'dart:io';

import 'package:chopper/chopper.dart' show ChopperHttpException, Response;
import 'package:finamp/components/LoginScreen/login_flow.dart' as login;
import 'package:finamp/components/LoginScreen/login_user_selection_page.dart';
import 'package:finamp/components/global_snackbar.dart';
import 'package:finamp/hive_registrar.g.dart';
import 'package:finamp/l10n/app_localizations.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/models/locale_adapter.dart';
import 'package:finamp/models/theme_mode_adapter.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:hive_ce_flutter/adapters.dart';
import 'package:http/http.dart' as http;

class _Server extends Fake implements JellyfinApiHelper {
  int codes = 0, checks = 0;
  bool approved = false;
  Object? error, loginError, codeError, checkError;
  final loggedInWith = <String?>[];
  @override
  Uri? baseUrlTemp;
  @override
  Future<bool> checkQuickConnect() async => checkError == null ? true : throw checkError!;
  @override
  Future<PublicUsersResponse> loadPublicUsers() async => PublicUsersResponse(users: []);
  @override
  Future<QuickConnectState> initiateQuickConnect() async {
    if (codeError case final error?) throw error;
    codes++;
    return QuickConnectState(authenticated: false, secret: 'secret$codes', code: 'code$codes');
  }

  @override
  Future<QuickConnectState?> updateQuickConnect(QuickConnectState state) async {
    checks++;
    if (error case final error?) throw error;
    return QuickConnectState(authenticated: approved, secret: state.secret, code: state.code);
  }

  @override
  Future<void> authenticateWithQuickConnect(QuickConnectState state) async {
    if (loginError case final error?) throw error;
    loggedInWith.add(state.secret);
  }
}

class _User extends Fake implements FinampUserHelper {}

const _lost = SocketException('Connection reset by peer');

void main() {
  late _Server server;
  late int loggedIn;
  late ProviderContainer container;

  setUpAll(() async {
    Hive.registerAdapters();
    Hive.registerAdapter(ThemeModeAdapter());
    Hive.registerAdapter(ColorAdapter());
    Hive.registerAdapter(LocaleAdapter());
    final folder = await Directory.systemTemp.createTemp('finamp-quick-connect-');
    addTearDown(() => folder.delete(recursive: true));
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
    container = ProviderContainer();
    await container.read(finampSettingsProvider.future);
  });
  setUp(
    () => GetIt.instance
      ..registerSingleton<FinampUserHelper>(_User())
      ..registerSingleton<JellyfinApiHelper>(server = _Server()),
  );
  tearDown(() => GetIt.instance.reset());

  Future<void> show(WidgetTester tester, {bool code = true}) async {
    loggedIn = 0;
    tester.view.physicalSize = const Size(1200, 2400);
    addTearDown(tester.view.reset);
    final servers = login.ServerState(discoveredServers: {}, baseUrl: 'http://server.invalid');
    final connection = login.ConnectionState();
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          navigatorKey: GlobalSnackbar.rawMaterialAppNavigatorKey,
          scaffoldMessengerKey: GlobalSnackbar.rawMaterialAppScaffoldKey,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: StatefulBuilder(
            builder: (context, redraw) => Scaffold(
              floatingActionButton: FloatingActionButton(onPressed: () => redraw(() {})),
              body: LoginUserSelectionPage(
                serverState: servers,
                connectionState: connection,
                onUserSelected: (_) {},
                onAuthenticated: () => loggedIn++,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.pump();
    if (code) expect(find.text('code1'), findsOneWidget);
  }

  Future<void> leave(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 2));
  }

  testWidgets('goes on after the connection was lost for a while', (tester) async {
    await show(tester);
    server.error = _lost;
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    server
      ..error = null
      ..approved = true
      ..loginError = _lost;
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    expect(loggedIn, 0);
    server.loginError = null;
    await tester.pump(const Duration(seconds: 1));
    expect(loggedIn, 1);
    expect(server.loggedInWith, ['secret1']);
    expect(server.codes, 1);
    await tester.pump(const Duration(seconds: 3));
    expect(loggedIn, 1);
    await leave(tester);
  });

  testWidgets('drawing the page again keeps the code, and asks no more often', (tester) async {
    await show(tester);
    for (var i = 0; i < 3; i++) {
      await tester.tap(find.byType(FloatingActionButton));
      await tester.pump();
      await tester.pump();
    }
    expect(find.text('code1'), findsOneWidget);
    expect(server.codes, 1);
    server.checks = 0;
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    expect(server.checks, lessThanOrEqualTo(2));
    await leave(tester);
  });

  testWidgets("a code the server doesn't know any more is replaced by a new one that works", (tester) async {
    await show(tester);
    server.error = ChopperHttpException(Response<dynamic>(http.Response('', 404), null));
    await tester.pump(const Duration(seconds: 1));
    server.error = null;
    await tester.pump();
    await tester.pump();
    expect(find.text('code2'), findsOneWidget);
    expect(find.text('code1'), findsNothing);
    server.approved = true;
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    expect((loggedIn, server.loggedInWith.single), (1, 'secret2'));
    await leave(tester);
  });

  testWidgets('a code that could not be asked for comes once there is a connection', (tester) async {
    server.codeError = server.checkError = _lost;
    await show(tester, code: false);
    expect(find.text('code1'), findsNothing);
    server.checkError = null;
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();
    expect(find.text('code1'), findsNothing);
    server.codeError = null;
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();
    expect(find.text('code1'), findsOneWidget);
    await leave(tester);
  });

  testWidgets('nobody is logged in after leaving the page', (tester) async {
    await show(tester);
    server.approved = true;
    await leave(tester);
    expect(server.loggedInWith, isEmpty);
  });
}
