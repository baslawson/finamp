import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:finamp/components/finamp_app_bar_back_button.dart';
import 'package:finamp/components/global_snackbar.dart';
import 'package:finamp/extensions/localizations.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/settings_backup_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_tabler_icons/flutter_tabler_icons.dart';
import 'package:get_it/get_it.dart';
import 'package:intl/intl.dart';
import 'package:path/path.dart' as path_helper;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

/// Saving all settings to a file, and taking them over from one. Also opened from the login screen, on a new install.
class BackupSettingsScreen extends StatefulWidget {
  const BackupSettingsScreen({super.key, this.service});
  static const routeName = "/settings/backup";

  @visibleForTesting
  final SettingsBackupService? service;

  @override
  State<BackupSettingsScreen> createState() => _BackupSettingsScreenState();
}

class _BackupSettingsScreenState extends State<BackupSettingsScreen> {
  late final _service = widget.service ?? SettingsBackupService.instance;
  bool _busy = false;
  bool _canUndo = false;

  @override
  void initState() {
    super.initState();
    unawaited(_service.canUndo().then((value) => mounted ? setState(() => _canUndo = value) : null));
  }

  /// Runs [action] with the buttons off. If it fails, says what went wrong and returns null.
  Future<T?> _run<T>(Future<T> Function() action) async {
    setState(() => _busy = true);
    try {
      return await action();
    } on SettingsBackupException catch (e) {
      GlobalSnackbar.message(
        (context) => switch (e.problem) {
          SettingsBackupProblem.notABackup => context.l10n.settingsBackupNotABackup,
          SettingsBackupProblem.wrongPassword => context.l10n.settingsBackupWrongPassword,
          SettingsBackupProblem.newerVersion => context.l10n.settingsBackupNewerVersion,
          SettingsBackupProblem.unreadable => context.l10n.settingsBackupUnreadable,
          SettingsBackupProblem.tooLarge => context.l10n.settingsBackupTooLarge,
        },
      );
    } catch (e) {
      GlobalSnackbar.actionFailed(e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    return null;
  }

  Future<void> _save() async {
    final password = await showBackupPasswordDialog(context, choose: true);
    if (password == null) return;
    await _run(() async {
      final name = SettingsBackupService.fileName(DateTime.now());
      final path = await FilePicker.saveFile(fileName: name, bytes: await _service.export(password));
      if (path != null) GlobalSnackbar.message((context) => context.l10n.settingsBackupSaved, isConfirmation: true);
    });
  }

  Future<void> _share() async {
    final password = await showBackupPasswordDialog(context, choose: true);
    if (password == null) return;
    await _run(() async {
      final bytes = await _service.export(password);
      final folder = await getTemporaryDirectory();
      final file = File(path_helper.join(folder.path, SettingsBackupService.fileName(DateTime.now())));
      await file.writeAsBytes(bytes);
      try {
        await SharePlus.instance.share(ShareParams(files: [XFile(file.path, mimeType: "application/octet-stream")]));
      } finally {
        await file.delete();
      }
    });
  }

  Future<void> _import() async {
    final bytes = await _run(() async {
      // Any file: Android doesn't know this type, so it would grey out the backups.
      final path = (await FilePicker.pickFiles())?.files.single.path;
      if (path == null) return null;
      final file = File(path);
      if (await file.length() > SettingsBackupService.maxFileSize) {
        throw const SettingsBackupException(SettingsBackupProblem.notABackup);
      }
      return file.readAsBytes();
    });
    if (bytes == null || !mounted) return;
    final password = await showBackupPasswordDialog(context, choose: false);
    if (password == null || !mounted) return;
    final backup = await _run(() => _service.open(bytes, password));
    if (backup == null || !mounted || !await _confirmImport(backup.summary) || !mounted) return;
    await _run(() => _service.prepareImport(backup.contents).then((_) => _restart()));
  }

  Future<bool> _confirmImport(SettingsBackupSummary summary) {
    final user = GetIt.instance.isRegistered<FinampUserHelper>()
        ? GetIt.instance<FinampUserHelper>().currentUser
        : null;
    final otherAccount =
        user != null && summary.userId != null && (user.id != summary.userId || user.serverId != summary.serverId);
    final date = DateFormat.yMMMd(Localizations.localeOf(context).toString()).add_Hm().format(summary.created);
    return _confirm(
      title: context.l10n.settingsBackupConfirmTitle,
      text: [
        context.l10n.settingsBackupConfirm(date, summary.appVersion, summary.settings),
        summary.serverAddress == null
            ? context.l10n.settingsBackupConfirmNoServer
            : context.l10n.settingsBackupConfirmServer(summary.serverAddress!),
        if (otherAccount) context.l10n.settingsBackupConfirmOtherAccount,
        context.l10n.settingsBackupConfirmReplaces,
      ].join("\n\n"),
      button: context.l10n.settingsBackupImportButton,
    );
  }

  Future<void> _undo() async {
    final sure = await _confirm(
      title: context.l10n.settingsBackupUndo,
      text: context.l10n.settingsBackupUndoConfirm,
      button: context.l10n.settingsBackupUndoButton,
    );
    if (!sure || !mounted) return;
    await _run(() => _service.prepareUndo().then((_) => _restart()));
  }

  Future<bool> _confirm({required String title, required String text, required String button}) async =>
      await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(title),
          content: SingleChildScrollView(child: Text(text)),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: Text(MaterialLocalizations.of(context).cancelButtonLabel),
            ),
            TextButton(onPressed: () => Navigator.of(context).pop(true), child: Text(button)),
          ],
        ),
      ) ??
      false;

  Future<void> _restart() async {
    if (mounted) await restartForSettings(context, _service);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(context.l10n.settingsBackup), leading: const FinampAppBarBackButton()),
      body: ListView(
        padding: const EdgeInsets.only(bottom: 200),
        children: [
          if (_busy) const LinearProgressIndicator(),
          Padding(padding: const EdgeInsets.all(16), child: Text(context.l10n.settingsBackupExplanation)),
          ListTile(
            leading: const Icon(TablerIcons.device_floppy),
            title: Text(context.l10n.settingsBackupSave),
            enabled: !_busy,
            onTap: () => unawaited(_save()),
          ),
          ListTile(
            leading: const Icon(TablerIcons.share),
            title: Text(context.l10n.settingsBackupShare),
            enabled: !_busy,
            onTap: () => unawaited(_share()),
          ),
          const Divider(),
          ListTile(
            leading: const Icon(TablerIcons.database_import),
            title: Text(context.l10n.settingsBackupImport),
            subtitle: Text(context.l10n.settingsBackupImportSubtitle),
            enabled: !_busy,
            onTap: () => unawaited(_import()),
          ),
          if (_canUndo)
            ListTile(
              leading: const Icon(TablerIcons.arrow_back_up),
              title: Text(context.l10n.settingsBackupUndo),
              subtitle: Text(context.l10n.settingsBackupUndoSubtitle),
              enabled: !_busy,
              onTap: () => unawaited(_undo()),
            ),
        ],
      ),
    );
  }
}

/// Starts the app again, or where it can't do that itself, asks the user to.
Future<void> restartForSettings(BuildContext context, SettingsBackupService service) async {
  if (await service.restart() || !context.mounted) return;
  await showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (context) => PopScope(canPop: false, child: AlertDialog(content: Text(context.l10n.settingsBackupReopen))),
  );
}

/// Says how an import went, once the app is up.
void showRestoreResult(SettingsRestoreResult result) => GlobalSnackbar.message(
  (context) => switch (result) {
    SettingsRestoreResult.imported => context.l10n.settingsBackupImported,
    SettingsRestoreResult.undone => context.l10n.settingsBackupUndone,
    SettingsRestoreResult.failed => context.l10n.settingsBackupImportFailed,
    SettingsRestoreResult.incomplete => context.l10n.settingsBackupImportIncomplete,
  },
);

/// Asks for a password, by default a backup's, twice to [choose] one. Returns null when cancelled.
Future<String?> showBackupPasswordDialog(BuildContext context, {required bool choose, String? title, String? help}) =>
    showDialog<String>(
      context: context,
      builder: (context) => _PasswordDialog(choose: choose, title: title, help: help),
    );

class _PasswordDialog extends StatefulWidget {
  const _PasswordDialog({required this.choose, this.title, this.help});
  final bool choose;
  final String? title, help;

  @override
  State<_PasswordDialog> createState() => _PasswordDialogState();
}

class _PasswordDialogState extends State<_PasswordDialog> {
  final _form = GlobalKey<FormState>();
  final _password = TextEditingController();
  bool _hidden = true;

  @override
  void dispose() {
    _password.dispose();
    super.dispose();
  }

  void _submit() {
    if (_form.currentState!.validate()) Navigator.of(context).pop(_password.text);
  }

  @override
  Widget build(BuildContext context) {
    const minimum = SettingsBackupService.minimumPasswordLength;
    return AlertDialog(
      title: Text(
        widget.title ??
            (widget.choose ? context.l10n.settingsBackupChoosePassword : context.l10n.settingsBackupEnterPassword),
      ),
      content: SingleChildScrollView(
        child: Form(
          key: _form,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (widget.choose)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Text(widget.help ?? context.l10n.settingsBackupChoosePasswordHelp),
                ),
              TextFormField(
                key: const ValueKey("backupPassword"),
                controller: _password,
                autofocus: true,
                obscureText: _hidden,
                enableSuggestions: false,
                autocorrect: false,
                decoration: InputDecoration(
                  labelText: context.l10n.password,
                  suffixIcon: IconButton(
                    icon: Icon(_hidden ? TablerIcons.eye : TablerIcons.eye_off),
                    onPressed: () => setState(() => _hidden = !_hidden),
                  ),
                ),
                validator: (value) => widget.choose
                    ? ((value ?? "").length < minimum ? context.l10n.settingsBackupPasswordTooShort(minimum) : null)
                    : ((value ?? "").isEmpty ? context.l10n.settingsBackupEnterPassword : null),
                textInputAction: widget.choose ? TextInputAction.next : TextInputAction.done,
                onFieldSubmitted: widget.choose ? null : (_) => _submit(),
              ),
              if (widget.choose)
                TextFormField(
                  key: const ValueKey("backupPasswordRepeat"),
                  obscureText: _hidden,
                  enableSuggestions: false,
                  autocorrect: false,
                  decoration: InputDecoration(labelText: context.l10n.settingsBackupRepeatPassword),
                  validator: (value) => value == _password.text ? null : context.l10n.settingsBackupPasswordsDiffer,
                  textInputAction: TextInputAction.done,
                  onFieldSubmitted: (_) => _submit(),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(MaterialLocalizations.of(context).cancelButtonLabel),
        ),
        TextButton(onPressed: _submit, child: Text(context.l10n.settingsBackupContinue)),
      ],
    );
  }
}
