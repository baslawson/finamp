import 'package:finamp/services/finamp_user_helper.dart';
import 'package:collection/collection.dart';
import 'package:finamp/components/global_snackbar.dart';
import 'package:finamp/extensions/localizations.dart';
import 'package:finamp/menus/ai_dj_menu.dart';
import 'package:finamp/menus/output_menu.dart';
import 'package:finamp/menus/smart_shuffle_menu.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/screens/playback_history_screen.dart';
import 'package:finamp/screens/queue_restore_screen.dart';
import 'package:finamp/services/audio_service_helper.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/item_by_id_provider.dart';
import 'package:finamp/services/queue_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:finamp/services/on_this_day_service.dart';
import 'package:finamp/services/right_now_service.dart';
import 'package:get_it/get_it.dart';
import 'package:hive_ce/hive.dart';
import 'package:logging/logging.dart';

import 'item_helper.dart';

class QuickActionsService {
  QuickActionsService._();

  static final _quickActionsServiceLogger = Logger("QuickActionsService");

  static Future<void> _playRightNow(BuildContext context) async {
    final l10n = context.l10n;
    final part = switch (RightNowService.dayPart(DateTime.now())) {
      DayPart.morning => l10n.rightNowMorning,
      DayPart.afternoon => l10n.rightNowAfternoon,
      DayPart.evening => l10n.rightNowEvening,
      DayPart.night => l10n.rightNowNight,
    };
    try {
      if (await RightNowService.play(name: l10n.rightNowMixName(part))) {
        GlobalSnackbar.message((context) => context.l10n.rightNowPlaying(part), isConfirmation: true);
      } else {
        GlobalSnackbar.message((context) => context.l10n.rightNowNotEnoughHistory);
      }
    } catch (e) {
      GlobalSnackbar.actionFailed(e);
    }
  }

  static Future<void> _playOnThisDay(BuildContext context) async {
    final name = context.l10n.onThisDay;
    try {
      if (await OnThisDayService.play(name: name)) {
        GlobalSnackbar.message((context) => context.l10n.onThisDayPlaying, isConfirmation: true);
      } else {
        GlobalSnackbar.message((context) => context.l10n.onThisDayEmpty);
      }
    } catch (e) {
      GlobalSnackbar.actionFailed(e);
    }
  }

  static Future<void> handleAction(QuickActionConfig action, BuildContext context) async {
    final audioServiceHelper = GetIt.instance<AudioServiceHelper>();
    final queueService = GetIt.instance<QueueService>();

    _quickActionsServiceLogger.info("Handling quick action: $action");
    switch (action.action) {
      case FinampQuickActions.shuffleTracks:
        await audioServiceHelper.shuffleAll(onlyShowFavorites: FinampSettingsHelper.finampSettings.onlyShowFavorites);
        break;
      case FinampQuickActions.browseRecentQueues:
        await Navigator.pushNamed(context, QueueRestoreScreen.routeName);
        break;
      case FinampQuickActions.browsePlaybackHistory:
        await Navigator.pushNamed(context, PlaybackHistoryScreen.routeName);
        break;
      case FinampQuickActions.playRandomItem:
        await audioServiceHelper.playRandomItem(limitContentTypes: action.itemTypes);
        break;
      case FinampQuickActions.playRandomFavoriteItem:
        await audioServiceHelper.playRandomItem(favoritesOnly: true, limitContentTypes: action.itemTypes);
        break;
      case FinampQuickActions.playPreviousQueue:
        {
          final currentQueue = queueService.getQueue();
          final currentQueueSource = currentQueue.trackCount == 0 ? null : currentQueue.source;
          final latest = Hive.box<FinampStorableQueueInfo>("Queues").get("latest");
          final queueList = [
            if (latest != null && latest.isFor(GetIt.instance<FinampUserHelper>().currentUser?.id)) latest,
            ...QueueService.savedQueues(),
          ];
          // We will define the previous queue as the latest real stored queue with a different source.
          // This should hopefully make the button more useful by avoiding loading different versions of the
          // same queue from previous app sessions.  If the user wants one of those for some reason, they can just
          // use the full queue restore screen.
          final previousQueue = queueList.firstWhereOrNull((x) => x.source != currentQueueSource && x.trackCount > 0);
          if (previousQueue == null) {
            GlobalSnackbar.message((context) => context.l10n.noPreviousQueueFoundToPlay);
            return;
          }
          queueService.archiveSavedQueue();
          await queueService.loadSavedQueue(previousQueue).catchError(GlobalSnackbar.actionFailed);
        }
        break;
      case FinampQuickActions.configureOutput:
        await showOutputMenu(context: context);
        break;
      case FinampQuickActions.playSpecificItem:
        assert(action.itemId != null);
        final item = await GetIt.instance<ProviderContainer>().read(itemByIdProvider(action.itemId!).future);
        if (item == null) {
          GlobalSnackbar.message((_) => "Failed to load item '${action.itemName}*'");
        } else {
          await queueService.startPlayback(
            items: await loadChildTracksFromBaseItem(
              item: item,
              sortConfig: SortAndFilterConfiguration.defaultForItem(item),
            ),
            // TODO quick-action specific source?
            source: QueueItemSource.fromBaseItem(item),
            order: FinampPlaybackOrder.linear,
          );
        }
        _quickActionsServiceLogger.warning("Quick action $action is not implemented yet.");
        break;
      case FinampQuickActions.surpriseMe:
        await audioServiceHelper.startSurpriseMeMix();
        break;
      case FinampQuickActions.smartShuffle:
        await showSmartShuffleMenu(context: context);
        break;
      case FinampQuickActions.aiDj:
        await showAiDjMenu(context: context);
        break;
      case FinampQuickActions.rightNow:
        await _playRightNow(context);
        break;
      case FinampQuickActions.onThisDay:
        await _playOnThisDay(context);
        break;
      case FinampQuickActions.playRandomAlbum:
      case FinampQuickActions.playRandomTrack:
        // deprecated, nop
        break;
    }
  }
}
