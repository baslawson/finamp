import 'dart:async';

import 'package:finamp/components/finamp_app_bar_back_button.dart';
import 'package:finamp/components/global_snackbar.dart';
import 'package:finamp/extensions/localizations.dart';
import 'package:finamp/screens/backup_settings_screen.dart';
import 'package:finamp/services/server_hub_service.dart';
import 'package:finamp/services/settings_backup_service.dart';
import 'package:finamp/services/settings_sync_service.dart';
import 'package:finamp/services/settings_vault.dart';
import 'package:flutter/material.dart';
import 'package:flutter_tabler_icons/flutter_tabler_icons.dart';
import 'package:intl/intl.dart';

/// Keeping the settings the same on all the user's devices.
class SettingsSyncScreen extends StatefulWidget {
  const SettingsSyncScreen({super.key, this.service, this.backup});
  static const routeName = "/settings/sync";

  @visibleForTesting
  final SettingsSyncService? service;
  @visibleForTesting
  final SettingsBackupService? backup;

  @override
  State<SettingsSyncScreen> createState() => _SettingsSyncScreenState();
}

class _SettingsSyncScreenState extends State<SettingsSyncScreen> {
  late final _service = widget.service ?? SettingsSyncService.instance;
  bool _busy = false;
  bool? _withKeys;
  bool _withHistory = true;

  @override
  void initState() {
    super.initState();
    unawaited(_service.sync());
  }

  /// Runs [action] with the buttons off. If it fails, says what went wrong and returns null.
  Future<T?> _run<T>(Future<T> Function() action) async {
    setState(() => _busy = true);
    try {
      return await action();
    } on SettingsVaultException catch (e) {
      GlobalSnackbar.message(
        (context) => switch (e.problem) {
          SettingsVaultProblem.wrongPassword => context.l10n.settingsBackupWrongPassword,
          SettingsVaultProblem.unreadable => context.l10n.settingsSyncNewerVersion,
        },
      );
    } on SettingsSyncException catch (e) {
      GlobalSnackbar.message((context) => _problemText(context, e.problem));
    } on ServerHubException catch (e) {
      GlobalSnackbar.message((context) => e.status == 413 ? context.l10n.settingsSyncTooLarge : e.message);
    } catch (e) {
      GlobalSnackbar.actionFailed(e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    return null;
  }

  static String _problemText(BuildContext context, SettingsSyncProblem problem) => switch (problem) {
    SettingsSyncProblem.passwordChanged => context.l10n.settingsSyncPasswordChanged,
    SettingsSyncProblem.removed => context.l10n.settingsSyncRemoved,
    SettingsSyncProblem.newerVersion => context.l10n.settingsSyncNewerVersion,
    SettingsSyncProblem.tooLarge => context.l10n.settingsSyncTooLarge,
  };

  Future<void> _turnOn() async {
    final exists = await _run(_service.exists);
    if (exists == null || !mounted) return;
    if (!exists) return _start();
    final use = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(context.l10n.settingsSyncChooseTitle),
        content: Text(context.l10n.settingsSyncChoose),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(MaterialLocalizations.of(context).cancelButtonLabel),
          ),
          TextButton(onPressed: () => Navigator.of(context).pop(false), child: Text(context.l10n.settingsSyncReplace)),
          TextButton(onPressed: () => Navigator.of(context).pop(true), child: Text(context.l10n.settingsSyncUseSynced)),
        ],
      ),
    );
    if (use == null || !mounted) return;
    use ? await _join() : await _replace();
  }

  Future<void> _start() async {
    final password = await showBackupPasswordDialog(
      context,
      choose: true,
      title: context.l10n.settingsSyncChoosePassword,
      help: context.l10n.settingsSyncChoosePasswordHelp,
    );
    if (password == null || !mounted) return;
    await _run(() async {
      await _service.start(password, withKeys: _keysWanted, withHistory: _historyWanted);
      // What was listened to follows.
      unawaited(_service.sync());
      GlobalSnackbar.message((context) => context.l10n.settingsSyncStarted, isConfirmation: true);
    });
  }

  Future<void> _replace() async {
    if (await _confirm(context.l10n.settingsSyncReplaceConfirm, context.l10n.settingsBackupContinue) && mounted) {
      await _start();
    }
  }

  Future<void> _join() async {
    final password = await showBackupPasswordDialog(context, choose: false, title: context.l10n.settingsSyncPassword);
    if (password == null || !mounted) return;
    if (!await _confirm(context.l10n.settingsSyncUseConfirm, context.l10n.settingsBackupContinue) || !mounted) return;
    await _run(() async {
      await _service.join(password, withKeys: _keysWanted, withHistory: _historyWanted);
      await _restart();
    });
  }

  bool get _keysWanted => _service.enabled ? _service.withKeys : _withKeys ?? _service.withKeys;

  bool get _historyWanted => _service.enabled ? _service.withHistory : _withHistory;

  Future<void> _setWithHistory(bool value) async {
    if (!_service.enabled) return setState(() => _withHistory = value);
    await _run(() => _service.setWithHistory(value));
    unawaited(_service.sync());
  }

  Future<void> _remove() async {
    if (await _confirm(context.l10n.settingsSyncRemoveConfirm, context.l10n.settingsSyncRemoveButton) && mounted) {
      await _run(_service.removeFromHub);
    }
  }

  Future<void> _restart() async {
    if (mounted) await restartForSettings(context, widget.backup ?? SettingsBackupService.instance);
  }

  Future<bool> _confirm(String text, String button) async =>
      await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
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

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(context.l10n.settingsSync), leading: const FinampAppBarBackButton()),
      body: ListenableBuilder(
        listenable: _service,
        builder: (context, _) => ListView(
          padding: const EdgeInsets.only(bottom: 200),
          children: [
            if (_busy) const LinearProgressIndicator(),
            Padding(padding: const EdgeInsets.all(16), child: Text(context.l10n.settingsSyncExplanation)),
            SwitchListTile(
              title: Text(context.l10n.settingsSyncWithKeys),
              subtitle: Text(
                _service.othersKeys && !_keysWanted
                    ? context.l10n.settingsSyncOthersKeys
                    : context.l10n.settingsSyncWithKeysSubtitle,
              ),
              value: _keysWanted,
              onChanged: _busy
                  ? null
                  : (value) => _service.enabled
                        ? unawaited(_run(() => _service.setWithKeys(value)))
                        : setState(() => _withKeys = value),
            ),
            SwitchListTile(
              title: Text(context.l10n.settingsSyncWithHistory),
              subtitle: Text(context.l10n.settingsSyncWithHistorySubtitle),
              value: _historyWanted,
              onChanged: _busy ? null : (value) => unawaited(_setWithHistory(value)),
            ),
            if (_service.enabled)
              ..._on(context)
            else
              ListTile(
                leading: const Icon(TablerIcons.refresh),
                title: Text(context.l10n.settingsSyncTurnOn),
                enabled: !_busy,
                onTap: () => unawaited(_turnOn()),
              ),
          ],
        ),
      ),
    );
  }

  List<Widget> _on(BuildContext context) {
    final problem = _service.problem, lastSync = _service.lastSync;
    final locale = Localizations.localeOf(context).toString();
    return [
      const Divider(),
      if (_service.joining || _service.waiting > 0)
        ListTile(
          leading: const Icon(TablerIcons.download),
          title: Text(
            _service.joining ? context.l10n.settingsSyncJoining : context.l10n.settingsSyncWaiting(_service.waiting),
          ),
          trailing: TextButton(
            onPressed: _busy ? null : () => unawaited(_run(_restart)),
            child: Text(context.l10n.settingsSyncRestart),
          ),
        ),
      if (problem != null)
        ListTile(
          leading: Icon(TablerIcons.alert_triangle, color: Theme.of(context).colorScheme.error),
          title: Text(_problemText(context, problem)),
        ),
      if (problem == SettingsSyncProblem.passwordChanged)
        ListTile(
          leading: const Icon(TablerIcons.key),
          title: Text(context.l10n.settingsSyncEnterPassword),
          enabled: !_busy,
          onTap: () => unawaited(_join()),
        ),
      if (problem == SettingsSyncProblem.passwordChanged || problem == SettingsSyncProblem.removed)
        ListTile(
          leading: const Icon(TablerIcons.upload),
          title: Text(context.l10n.settingsSyncStartAgain),
          enabled: !_busy,
          onTap: () => unawaited(problem == SettingsSyncProblem.removed ? _start() : _replace()),
        ),
      if (!_service.joining)
        ListTile(
          leading: const Icon(TablerIcons.refresh),
          title: Text(context.l10n.settingsSyncNow),
          subtitle: lastSync == null
              ? null
              : Text(context.l10n.settingsSyncLast(DateFormat.MMMd(locale).add_Hm().format(lastSync))),
          enabled: !_busy,
          onTap: () => unawaited(
            _run(() async {
              await _service.sync(force: true);
              if (_service.problem == null && _service.waiting == 0) {
                GlobalSnackbar.message((context) => context.l10n.settingsSyncUpToDate, isConfirmation: true);
              }
            }),
          ),
        ),
      if (_service.leftOut > 0)
        ListTile(
          leading: const Icon(TablerIcons.info_circle),
          title: Text(context.l10n.settingsSyncLeftOut(_service.leftOut)),
        ),
      ListTile(
        leading: const Icon(TablerIcons.refresh_off),
        title: Text(context.l10n.settingsSyncTurnOff),
        subtitle: Text(context.l10n.settingsSyncTurnOffSubtitle),
        enabled: !_busy,
        onTap: () => unawaited(_run(_service.turnOff)),
      ),
      ListTile(
        leading: const Icon(TablerIcons.trash),
        title: Text(context.l10n.settingsSyncRemove),
        subtitle: Text(context.l10n.settingsSyncRemoveSubtitle),
        enabled: !_busy,
        onTap: () => unawaited(_remove()),
      ),
    ];
  }
}

/// Says that changes from another device are there, and offers to take them over now.
void showSettingsSyncWaiting() => GlobalSnackbar.message(
  (context) => context.l10n.settingsSyncArrived,
  action: (context) => SnackBarAction(
    label: context.l10n.settingsSyncRestart,
    onPressed: () => unawaited(restartForSettings(context, SettingsBackupService.instance)),
  ),
);

/// Says how taking over the synced settings went, once the app is up.
void showSettingsSyncResult(({SettingsRestoreResult result, bool joining}) synced) => GlobalSnackbar.message(
  (context) => switch (synced.result) {
    SettingsRestoreResult.imported || SettingsRestoreResult.undone => context.l10n.settingsSyncJoined,
    SettingsRestoreResult.failed =>
      synced.joining ? context.l10n.settingsSyncJoinFailed : context.l10n.settingsSyncApplyFailed,
    SettingsRestoreResult.incomplete => context.l10n.settingsBackupImportIncomplete,
  },
);
