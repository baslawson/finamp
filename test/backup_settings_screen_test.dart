import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
// Not exported, and there's no other way to stand in for the picker.
// ignore: implementation_imports
import 'package:file_picker/src/platform/file_picker_platform_interface.dart';
import 'package:finamp/components/global_snackbar.dart';
import 'package:finamp/l10n/app_localizations.dart';
import 'package:finamp/screens/backup_settings_screen.dart';
import 'package:finamp/services/settings_backup_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _Service extends Fake implements SettingsBackupService {
  final did = <String>[];
  bool undo = false;
  bool restarts = true;
  SettingsBackupProblem? problem;

  @override
  Future<bool> canUndo() async => undo;
  @override
  Future<Uint8List> export(String password) async {
    did.add("export $password");
    return Uint8List.fromList([1, 2, 3]);
  }

  @override
  Future<({Uint8List contents, SettingsBackupSummary summary})> open(Uint8List file, String password) async {
    did.add("open $password");
    if (problem != null) throw SettingsBackupException(problem!);
    return (
      contents: file,
      summary: (
        created: DateTime(2026, 12, 28, 9, 30),
        appVersion: "1.6.103",
        serverAddress: "https://music.example",
        serverId: "server",
        userId: "me",
        settings: 42,
        files: 3,
      ),
    );
  }

  @override
  Future<void> prepareImport(Uint8List contents) async => did.add("prepare import");
  @override
  Future<void> prepareUndo() async => did.add("prepare undo");
  @override
  Future<bool> restart() async {
    did.add("restart");
    return restarts;
  }
}

class _Picker extends FilePickerPlatform {
  _Picker(this.path);
  final String path;
  final saved = <String>[];

  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    dynamic Function(FilePickerStatus)? onFileLoading,
    int compressionQuality = 0,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
    bool cancelUploadOnWindowBlur = true,
  }) async => FilePickerResult([PlatformFile(name: "backup", size: 3, path: path)]);

  @override
  Future<String?> saveFile({
    String? dialogTitle,
    String? fileName,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Uint8List? bytes,
    bool lockParentWindow = false,
  }) async {
    saved.add(fileName!);
    return "/saved";
  }
}

void main() {
  late _Service service;
  late _Picker picker;
  late Directory folder;

  setUp(() {
    service = _Service();
    folder = Directory.systemTemp.createTempSync("backup-screen-");
    picker = _Picker((File("${folder.path}/backup")..writeAsBytesSync([1, 2, 3])).path);
    FilePickerPlatform.instance = picker;
  });
  tearDown(() => folder.deleteSync(recursive: true));

  Future<void> show(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        // ignore: deprecated_member_use_from_same_package
        navigatorKey: GlobalSnackbar.rawMaterialAppNavigatorKey,
        // ignore: deprecated_member_use_from_same_package
        scaffoldMessengerKey: GlobalSnackbar.rawMaterialAppScaffoldKey,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: BackupSettingsScreen(service: service),
      ),
    );
    await tester.pumpAndSettle();
  }

  /// Reading the picked file takes real time.
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 5; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 300));
    }
  }

  testWidgets("saving asks for a password twice, and a long enough one", (tester) async {
    await show(tester);
    await tester.tap(find.text("Save to a file"));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey("backupPassword")), "short");
    await tester.enterText(find.byKey(const ValueKey("backupPasswordRepeat")), "other");
    await tester.tap(find.text("Continue"));
    await tester.pumpAndSettle();
    expect(find.text("Use at least 8 characters"), findsOneWidget);
    expect(find.text("The passwords aren't the same"), findsOneWidget);
    expect(service.did, isEmpty);

    await tester.enterText(find.byKey(const ValueKey("backupPassword")), "long enough");
    await tester.enterText(find.byKey(const ValueKey("backupPasswordRepeat")), "long enough");
    await tester.tap(find.text("Continue"));
    await settle(tester);
    expect(service.did, ["export long enough"]);
    expect(picker.saved.single, matches(r"^finamp-plus-settings-\d{4}-\d\d-\d\d\.finampbackup$"));
  });

  Future<void> openBackup(WidgetTester tester) async {
    await show(tester);
    await tester.tap(find.text("Import from a file"));
    // On a busy machine, that can take longer.
    for (var i = 0; i < 50 && find.byKey(const ValueKey("backupPassword")).evaluate().isEmpty; i++) {
      await settle(tester);
    }
    await tester.enterText(find.byKey(const ValueKey("backupPassword")), "it");
    await tester.tap(find.text("Continue"));
    await settle(tester);
  }

  testWidgets("importing says what's in the file, and changes nothing until confirmed", (tester) async {
    await openBackup(tester);
    expect(find.textContaining("version 1.6.103: 42 saved settings"), findsOneWidget);
    expect(find.textContaining("Logs in to https://music.example."), findsOneWidget);
    expect(service.did, ["open it"]);
    await tester.tap(find.text("Cancel"));
    await settle(tester);
    expect(service.did, ["open it"]);

    await openBackup(tester);
    await tester.tap(find.widgetWithText(TextButton, "Import"));
    await settle(tester);
    expect(service.did.skip(1), ["open it", "prepare import", "restart"]);
  });

  testWidgets("where the app can't restart itself, it asks to be opened again", (tester) async {
    service.restarts = false;
    await openBackup(tester);
    await tester.tap(find.widgetWithText(TextButton, "Import"));
    await settle(tester);
    expect(find.text("Close Finamp+ and open it again to finish."), findsOneWidget);
  });

  testWidgets("a wrong password is said, and nothing is imported", (tester) async {
    service.problem = SettingsBackupProblem.wrongPassword;
    await openBackup(tester);
    expect(find.text("Wrong password, or the file is damaged"), findsOneWidget);
    expect(service.did, ["open it"]);
  });

  testWidgets("undo is offered only after an import, and asks first", (tester) async {
    await show(tester);
    expect(find.text("Undo the last import"), findsNothing);
    await tester.pumpWidget(const SizedBox());
    service.undo = true;
    await show(tester);
    await tester.tap(find.text("Undo the last import"));
    await tester.pumpAndSettle();
    expect(service.did, isEmpty);
    await tester.tap(find.widgetWithText(TextButton, "Undo"));
    await settle(tester);
    expect(service.did, ["prepare undo", "restart"]);
  });
}
