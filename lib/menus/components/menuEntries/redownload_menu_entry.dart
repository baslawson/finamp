import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:file_sizes/file_sizes.dart';
import 'package:finamp/components/confirmation_prompt_dialog.dart';
import 'package:finamp/components/global_snackbar.dart';
import 'package:finamp/extensions/localizations.dart';
import 'package:finamp/menus/components/menuEntries/adaptive_download_lock_delete_menu_entry.dart';
import 'package:finamp/menus/components/menuEntries/menu_entry.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/services/downloads_service.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_tabler_icons/flutter_tabler_icons.dart';
import 'package:get_it/get_it.dart';

/// Replaces the downloaded files with new ones, as when the songs were changed on the server or a file is damaged.
class RedownloadMenuEntry extends ConsumerWidget implements HideableMenuEntry {
  RedownloadMenuEntry({super.key, required BaseItemDto baseItem}) : downloadStub = downloadStubFor(baseItem);

  final DownloadStub downloadStub;

  static bool _visible(DownloadItemStatus? status, {required bool isOffline}) =>
      !isOffline && (status?.isDownloaded ?? false);

  @override
  bool get isVisible => _visible(
    GetIt.instance<DownloadsService>().getStatus(downloadStub, null),
    isOffline: FinampSettingsHelper.finampSettings.isOffline,
  );

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final status = ref.watch(GetIt.instance<DownloadsService>().statusProvider((downloadStub, null)));
    return Visibility(
      visible: _visible(status, isOffline: ref.watch(finampSettingsProvider.isOffline)),
      child: MenuEntry(
        icon: TablerIcons.replace,
        title: context.l10n.redownloadItem,
        onTap: () async {
          if (await startRedownload(context, downloadStub) && context.mounted) Navigator.pop(context);
        },
      ),
    );
  }
}

/// What's larger than this is asked about first.
const _askAboveBytes = 500 * 1024 * 1024;

/// Downloads [stub] again, asking first if that's a lot. Returns whether it was started.
///
/// The files there are now go first, so it isn't started where the new ones would have to wait.
Future<bool> startRedownload(BuildContext context, DownloadStub stub) async {
  if (!await _canDownload()) return false;
  final size = await GetIt.instance<DownloadsService>().getFileSize(stub);
  if (size > _askAboveBytes) {
    if (!context.mounted) return false;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => ConfirmationPromptDialog(
        promptText: context.l10n.redownloadConfirmation(FileSize.getSize(size)),
        confirmButtonText: context.l10n.redownloadItem,
        centerText: true,
      ),
    );
    // Answering can have taken a while.
    if (confirmed != true || !await _canDownload()) return false;
  }
  unawaited(_redownload(stub));
  return true;
}

/// Whether the server can be reached and downloads don't wait for Wi-Fi. Says so if not.
Future<bool> _canDownload() async {
  if (FinampSettingsHelper.finampSettings.requireWifiForDownloads) {
    final networks = await Connectivity().checkConnectivity();
    if (!networks.contains(ConnectivityResult.wifi) && !networks.contains(ConnectivityResult.ethernet)) {
      GlobalSnackbar.message((context) => context.l10n.redownloadNeedsWifi);
      return false;
    }
  }
  if (FinampSettingsHelper.finampSettings.isOffline || !await GetIt.instance<JellyfinApiHelper>().pingActiveServer()) {
    GlobalSnackbar.message((context) => context.l10n.connectionFailed);
    return false;
  }
  return true;
}

Future<void> _redownload(DownloadStub stub) async {
  GlobalSnackbar.message((context) => context.l10n.redownloadQueued, isConfirmation: true);
  try {
    await GetIt.instance<DownloadsService>().redownload(stub, stillPossible: _canDownload);
  } catch (e) {
    GlobalSnackbar.actionFailed(e);
  }
}
