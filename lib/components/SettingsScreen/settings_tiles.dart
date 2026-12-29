import 'package:finamp/components/global_snackbar.dart';
import 'package:finamp/extensions/localizations.dart';
import 'package:finamp/menus/client_certificate_authentication_menu.dart';
import 'package:finamp/screens/language_selection_screen.dart';
import 'package:finamp/screens/view_selector.dart';
import 'package:finamp/services/client_certificate_installer.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/lock_screen_lyrics_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_tabler_icons/flutter_tabler_icons.dart';
import 'package:locale_names/locale_names.dart';

// The rows of the Settings screen that do more than open a page.

/// Lets go of the search field, which a screen reader doesn't do by itself when it opens a row: otherwise the keyboard
/// comes back on returning.
void _leaveSearch() => FocusManager.instance.primaryFocus?.unfocus();

class LockScreenLyricsSwitch extends StatefulWidget {
  const LockScreenLyricsSwitch({super.key});

  @override
  State<LockScreenLyricsSwitch> createState() => _LockScreenLyricsSwitchState();
}

class _LockScreenLyricsSwitchState extends State<LockScreenLyricsSwitch> {
  @override
  Widget build(BuildContext context) => SwitchListTile(
    secondary: const Icon(TablerIcons.lock_square),
    title: Text(context.l10n.lockScreenLyrics),
    subtitle: Text(context.l10n.lockScreenLyricsDescription),
    value: LockScreenLyricsService.enabled,
    onChanged: (enabled) async {
      if (!await LockScreenLyricsService.setEnabled(enabled)) {
        GlobalSnackbar.message((context) => context.l10n.lockScreenLyricsNoPermission);
      }
      if (mounted) setState(() {});
    },
  );
}

class SelectLibrariesTile extends ConsumerWidget {
  const SelectLibrariesTile({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final offline = ref.watch(finampSettingsProvider.isOffline);
    return ListTile(
      leading: const Icon(Icons.library_music),
      title: Text(context.l10n.selectMusicLibraries),
      subtitle: offline ? Text(context.l10n.notAvailableInOfflineMode) : null,
      enabled: !offline,
      onTap: () {
        _leaveSearch();
        Navigator.of(context).pushNamed(ViewSelector.routeName);
      },
    );
  }
}

class LanguageTile extends ConsumerWidget {
  const LanguageTile({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) => ListTile(
    leading: const Icon(Icons.language),
    title: Text(context.l10n.language),
    subtitle: Text(ref.watch(finampSettingsProvider.locale)?.nativeDisplayLanguage ?? context.l10n.system),
    onTap: () {
      _leaveSearch();
      Navigator.of(context).pushNamed(LanguageSelectionScreen.routeName);
    },
  );
}

class ClientCertificateTile extends ConsumerWidget {
  const ClientCertificateTile({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) => ListTile(
    leading: const Icon(TablerIcons.certificate),
    title: Text(context.l10n.clientCertificate),
    subtitle: Text(
      !ClientCertificateInstaller.isSupported
          ? context.l10n.clientCertificatesUnsupported
          : ref.watch(finampSettingsProvider.clientCertificate) != null
          ? context.l10n.clientCertificateInstalled
          : context.l10n.clientCertificateUnavailable,
    ),
    enabled: ClientCertificateInstaller.isSupported,
    onTap: () {
      _leaveSearch();
      showClientCertificateMenu(context: context);
    },
  );
}
