import 'package:finamp/components/global_snackbar.dart';
import 'package:finamp/l10n/app_localizations.dart';
import 'package:finamp/screens/settings_sync_screen.dart';
import 'package:finamp/services/settings_backup_service.dart';
import 'package:finamp/services/settings_sync_service.dart';
import 'package:finamp/services/settings_vault.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _Sync extends ChangeNotifier implements SettingsSyncService {
  final did = <String>[];
  bool onHub = false;
  Object? failure;
  @override
  bool enabled = false;
  @override
  bool joining = false;
  @override
  bool withKeys = true;
  @override
  bool othersKeys = false;
  @override
  int waiting = 0;
  @override
  int leftOut = 0;
  @override
  DateTime? lastSync;
  @override
  SettingsSyncProblem? problem;

  Future<void> _do(String what, {bool? on}) async {
    did.add(what);
    if (failure != null) throw failure!;
    enabled = on ?? enabled;
    notifyListeners();
  }

  @override
  Future<bool> exists() async => onHub;
  @override
  Future<void> sync({bool force = false, bool leaving = false}) => force ? _do("sync") : Future.value();
  @override
  Future<void> start(String password, {required bool withKeys, bool withHistory = true}) {
    this.withHistory = withHistory;
    return _do("start $password $withKeys", on: true);
  }

  @override
  Future<void> join(String password, {required bool withKeys, bool withHistory = true}) {
    this.withHistory = withHistory;
    return _do("join $password $withKeys", on: true);
  }

  @override
  Future<void> setWithKeys(bool withKeys) {
    this.withKeys = withKeys;
    return _do("keys $withKeys");
  }

  @override
  bool withHistory = true;
  @override
  Future<void> setWithHistory(bool withHistory) {
    this.withHistory = withHistory;
    return _do("history $withHistory");
  }

  @override
  Future<void> turnOff() => _do("off", on: false);
  @override
  Future<void> removeFromHub() => _do("remove", on: false);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Backup extends Fake implements SettingsBackupService {
  int restarts = 0;
  @override
  Future<bool> restart() async {
    restarts++;
    return true;
  }
}

void main() {
  late _Sync sync;
  late _Backup backup;
  setUp(() {
    sync = _Sync();
    backup = _Backup();
  });

  Future<void> open(WidgetTester tester) async {
    tester.view.physicalSize = const Size(900, 3000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        scaffoldMessengerKey: GlobalSnackbar.rawMaterialAppScaffoldKey,
        navigatorKey: GlobalSnackbar.rawMaterialAppNavigatorKey,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: SettingsSyncScreen(service: sync, backup: backup),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, String text) async {
    await tester.tap(find.text(text));
    await tester.pumpAndSettle();
  }

  Future<void> password(WidgetTester tester, String text, {bool choose = false}) async {
    await tester.enterText(find.byKey(const ValueKey("backupPassword")), text);
    if (choose) await tester.enterText(find.byKey(const ValueKey("backupPasswordRepeat")), text);
    await tap(tester, "Continue");
  }

  testWidgets("listening history has its own switch, before and after turning the sync on", (tester) async {
    await open(tester);
    await tester.tap(find.byType(Switch).last);
    await tester.pumpAndSettle();
    await tap(tester, "Turn on");
    await password(tester, "long enough", choose: true);
    expect(sync.withHistory, isFalse);
    expect(tester.widget<Switch>(find.byType(Switch).last).value, isFalse);
    await tester.tap(find.byType(Switch).last);
    await tester.pumpAndSettle();
    expect(sync.did.last, "history true");
    expect(tester.widget<Switch>(find.byType(Switch).last).value, isTrue);
  });

  testWidgets("the first device chooses a password", (tester) async {
    await open(tester);
    await tester.tap(find.byType(Switch).first);
    await tester.pumpAndSettle();
    await tap(tester, "Turn on");
    expect(find.text("Choose a sync password"), findsOneWidget);
    await password(tester, "short", choose: true);
    expect(sync.did, isEmpty);
    await password(tester, "long enough", choose: true);
    expect(sync.did, ["start long enough false"]);
    expect(find.text("Sync now"), findsOneWidget);
    expect(backup.restarts, 0);
  });

  testWidgets("another device takes over the synced settings after confirming, and restarts", (tester) async {
    sync.onHub = true;
    await open(tester);
    await tap(tester, "Turn on");
    await tap(tester, "Use the synced settings");
    await password(tester, "pw");
    expect(sync.did, isEmpty);
    await tap(tester, "Continue");
    expect(sync.did, ["join pw true"]);
    expect(backup.restarts, 1);
  });

  testWidgets("another device can replace them, or neither", (tester) async {
    sync.onHub = true;
    await open(tester);
    await tap(tester, "Turn on");
    await tap(tester, "Cancel");
    expect(sync.did, isEmpty);
    await tap(tester, "Turn on");
    await tap(tester, "Replace them with this device's");
    await tap(tester, "Continue");
    await password(tester, "long enough", choose: true);
    expect(sync.did, ["start long enough true"]);
  });

  testWidgets("a wrong password is said, without a restart", (tester) async {
    sync
      ..onHub = true
      ..failure = const SettingsVaultException(SettingsVaultProblem.wrongPassword);
    await open(tester);
    await tap(tester, "Turn on");
    await tap(tester, "Use the synced settings");
    await password(tester, "pw");
    await tester.tap(find.text("Continue"));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(SnackBar), findsOneWidget);
    expect(backup.restarts, 0);
    await tester.pumpAndSettle(const Duration(seconds: 5));
  });

  testWidgets("waiting changes offer a restart", (tester) async {
    sync
      ..enabled = true
      ..waiting = 2
      ..leftOut = 1;
    await open(tester);
    expect(find.text("2 changes from another device, made when the app next starts"), findsOneWidget);
    expect(find.text("1 recording isn't synced: too large for the server"), findsOneWidget);
    await tap(tester, "Restart now");
    expect(backup.restarts, 1);
  });

  testWidgets("after a new password elsewhere, asks for it", (tester) async {
    sync
      ..enabled = true
      ..problem = SettingsSyncProblem.passwordChanged;
    await open(tester);
    await tap(tester, "Enter the password");
    await password(tester, "new");
    await tap(tester, "Continue");
    expect(sync.did, ["join new true"]);
  });

  testWidgets("turning off is at once, removing for all devices is asked first", (tester) async {
    sync.enabled = true;
    await open(tester);
    await tap(tester, "Remove from the server");
    await tap(tester, "Cancel");
    expect(sync.did, isEmpty);
    await tap(tester, "Remove from the server");
    await tap(tester, "Remove");
    expect(sync.did, ["remove"]);
    sync.enabled = true;
    sync.notifyListeners();
    await tester.pumpAndSettle();
    await tap(tester, "Turn off on this device");
    expect(sync.did, ["remove", "off"]);
    expect(find.text("Turn on"), findsOneWidget);
  });
}
