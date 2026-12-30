import 'dart:async';
import 'dart:core';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:finamp/components/global_snackbar.dart';
import 'package:finamp/l10n/app_localizations.dart';
import 'package:finamp/services/app_opened.dart';
import 'package:finamp/services/auto_offline_switch.dart';
import 'package:finamp/services/downloads_service.dart';
import 'package:finamp/services/finamp_user_helper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:finamp/services/music_player_background_task.dart';
import 'package:finamp/services/playon_service.dart';
import 'package:flutter/foundation.dart' show setEquals, visibleForTesting;
import 'package:flutter/widgets.dart' show WidgetsBinding;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:get_it/get_it.dart';
import 'package:logging/logging.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

import '../models/finamp_models.dart';
import 'finamp_settings_helper.dart';

part 'network_manager.g.dart';

Logger _networkAutomationLogger = Logger("Network Automation");
Logger _autoOfflineLogger = Logger("Auto Offline");
Logger _networKSwitcherLogger = Logger("Network Switcher");

int activeDelayCounter = 0;

/// This stream receives update when autoOffline enters/exists the confirmation/validation timeout
final autoOfflineStatusStream = StreamController<int>.broadcast();
final autoOfflineStatusProvider = StreamProvider((ref) {
  return autoOfflineStatusStream.stream;
}).select((v) => v.valueOrNull ?? 0);

@riverpod
class AutoOffline extends _$AutoOffline {
  /// Follows the network from now on. Everything it switches must have been set up before.
  static void startWatching() {
    GetIt.instance<ProviderContainer>().listen(autoOfflineProvider, (_, automationState) {
      _networkAutomationLogger.info("${automationState > 0 ? "Enabled" : "Paused"} Automation");
      // instantly check if offline mode should be on
      if (automationState > 0) unawaited(_followNetwork());
    }, fireImmediately: true);

    Connectivity().onConnectivityChanged.listen((connections) {
      _networkAutomationLogger.info("Network Change: ${connections.map((element) => element.name).join(", ")}");
      if (_networks.isNew(connections)) GetIt.instance<JellyfinApiHelper>().renewConnections();
      unawaited(_followNetwork(connections));
    });

    // In the background it may have missed changes and lost the connections it kept open.
    onAppOpened(() {
      GetIt.instance<JellyfinApiHelper>().renewConnections();
      unawaited(_followNetwork());
    });
  }

  static final _networks = NetworkChanges();

  @override
  int build() {
    bool autoOfflineEnabled = ref.watch(finampSettingsProvider.autoOffline) != AutoOfflineOption.disabled;

    // false = user overwrote offline mode
    bool autoOfflineActive = ref.watch(finampSettingsProvider.autoOfflineListenerActive);

    bool preferLocalNetwork =
        ref.watch(FinampUserHelper.finampCurrentUserProvider)?.preferLocalNetwork ?? DefaultSettings.preferLocalNetwork;

    // Why this integer magic?
    // If the function would return a bool aka. `(autoOfflineEnabled && autoOfflineActive) || autoServerSwitch`
    // The container.listen would only trigger when the value actually changes (doesn't stay the same).
    // This means when preferLocalNetwork is true, the method will always return `true`. Thus not firing the listener.
    // Why does the listener need to trigger?
    // When the user paused automation by manually changing offline mode, and then reengages automation
    // The listener wouldn't fire (since the value doesn't actually change, it stays `true`), this results in _onConnectivityChange
    // not being called which means autoOffline wont reevaluate the offline-state immediately, meaning offlineMode stays where the
    // user last changed it to and wont update until a network change happens
    int state = 0;
    if (autoOfflineEnabled && autoOfflineActive) state += 1;
    if (preferLocalNetwork) state += 2;

    return state;
  }
}

/// Tells a change to another network from the many reports about the same one.
@visibleForTesting
class NetworkChanges {
  Set<ConnectivityResult>? _last;

  /// Whether [connections] are others than the last ones. The first ones aren't: nothing was connected before them.
  bool isNew(List<ConnectivityResult> connections) {
    final last = _last;
    _last = connections.toSet();
    return last != null && !setEquals(last, _last) && !connections.contains(ConnectivityResult.none);
  }
}

/// Has offline mode, the server's address and what depends on them fit the network, which just [changed] if given.
Future<void> _followNetwork([List<ConnectivityResult>? changed]) async {
  if (GetIt.instance<ProviderContainer>().read(autoOfflineProvider) == 0) return;
  try {
    // Not waited for by the rest: it can take minutes to be sure.
    unawaited(_followOfflineMode(changed));
    if (await changeTargetUrl()) await GetIt.instance<PlayOnService>().reconnect();
  } catch (e) {
    _networkAutomationLogger.warning("Couldn't follow the network: $e", e);
  }
}

Future<void> _followOfflineMode(List<ConnectivityResult>? changed) async {
  try {
    await autoOfflineSwitch.check();
    if (changed != null) _notifyOfPausedDownloads(changed);
  } catch (e) {
    _networkAutomationLogger.warning("Couldn't check for offline mode: $e", e);
  }
}

bool featureEnabled() {
  return FinampSettingsHelper.finampSettings.autoOffline != AutoOfflineOption.disabled &&
      FinampSettingsHelper.finampSettings.autoOfflineListenerActive;
}

/// Sets the offline mode based on the current connectivity and user settings
@visibleForTesting
final autoOfflineSwitch = AutoOfflineSwitch(
  enabled: featureEnabled,
  wanted: () async => _shouldBeOffline(await Connectivity().checkConnectivity()),
  isOffline: () => FinampSettingsHelper.finampSettings.isOffline,
  set: (offline) {
    GlobalSnackbar.message(
      (context) => AppLocalizations.of(context)!.autoOfflineNotification(offline ? "enabled" : "disabled"),
    );
    _autoOfflineLogger.info("Automatically ${offline ? "Enabled" : "Disabled"} Offline Mode");
    FinampSetters.setIsOffline(offline);
  },
  cutOff: () => (Platform.isAndroid || Platform.isIOS) && !isAppOnScreen(WidgetsBinding.instance.lifecycleState),
  streaming: () {
    final player = GetIt.instance<MusicPlayerBackgroundTask>();
    return player.playbackState.value.playing && player.mediaItem.valueOrNull?.extras?['downloadedTrackPath'] == null;
  },
  onWaiting: (waiting) => autoOfflineStatusStream.add(waiting ? ++activeDelayCounter : --activeDelayCounter),
);

Future<bool> _shouldBeOffline(List<ConnectivityResult> connections) async {
  switch (FinampSettingsHelper.finampSettings.autoOffline) {
    case AutoOfflineOption.disconnected:
      // A VPN stays up without a network underneath, where it leads nowhere.
      return connections.every((it) => it == ConnectivityResult.none || it == ConnectivityResult.vpn);
    case AutoOfflineOption.network:
      return !connections.contains(ConnectivityResult.ethernet) && !connections.contains(ConnectivityResult.wifi);
    case AutoOfflineOption.unreachable:
      return !await GetIt.instance<JellyfinApiHelper>().pingActiveServer();
    default:
      return false;
  }
}

Future<bool> changeTargetUrl({bool? isLocal}) async {
  FinampUser? user = GetIt.instance<FinampUserHelper>().currentUser;
  if (user == null) return false;

  if (isLocal != null && isLocal != user.isLocal) {
    _networKSwitcherLogger.info("Changed active network to ${isLocal ? "local" : "public"} address");
    GetIt.instance<FinampUserHelper>().currentUser?.update(newIsLocal: isLocal);
    return true;
  }

  // this avoids an infinite loop... again :)
  if (isLocal != null) {
    return false;
  }

  // Disable this feature
  if (!user.preferLocalNetwork) return changeTargetUrl(isLocal: false);

  bool reachable = await GetIt.instance<JellyfinApiHelper>().pingLocalServer();
  return await changeTargetUrl(isLocal: reachable);
}

int _getDownloads() {
  final downloadsService = GetIt.instance<DownloadsService>();
  downloadsService.updateDownloadCounts();

  final nodesSyncing = downloadsService.downloadCounts["sync"]!;
  final downloadingEnqueued = downloadsService.downloadStatuses[DownloadItemState.enqueued]!;
  final downloadingRunning = downloadsService.downloadStatuses[DownloadItemState.downloading]!;

  final activeDownloads = nodesSyncing + downloadingEnqueued + downloadingRunning;
  return activeDownloads;
}

void _notifyOfPausedDownloads(List<ConnectivityResult> connections) async {
  if (!FinampSettingsHelper.finampSettings.isOffline) return;

  if (connections.contains(ConnectivityResult.none)) {
    if (_getDownloads() == 0) return;
    GlobalSnackbar.message((context) => AppLocalizations.of(context)!.downloadPaused);
    return;
  }

  // desktop doesn't have this setting
  if (!(Platform.isAndroid || Platform.isIOS)) return;

  if (FinampSettingsHelper.finampSettings.requireWifiForDownloads) {
    final connectedToWifi = connections.contains(ConnectivityResult.wifi);
    if (connectedToWifi) return;

    if (_getDownloads() == 0) return;

    GlobalSnackbar.message((context) => AppLocalizations.of(context)!.downloadPaused);
  }
}
