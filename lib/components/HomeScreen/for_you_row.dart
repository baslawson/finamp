import 'dart:async';

import 'package:finamp/components/album_image.dart';
import 'package:finamp/components/global_snackbar.dart';
import 'package:finamp/extensions/localizations.dart';
import 'package:finamp/l10n/app_localizations.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/services/for_you_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_tabler_icons/flutter_tabler_icons.dart';

/// "For you" on Home: this week's mixes, each playing with a tap. Takes no room without any.
class ForYouRow extends ConsumerStatefulWidget {
  const ForYouRow({super.key});

  @override
  ConsumerState<ForYouRow> createState() => _ForYouRowState();
}

class _ForYouRowState extends ConsumerState<ForYouRow> {
  @override
  void initState() {
    super.initState();
    unawaited(ForYouService.loadShown());
  }

  Future<void> _hide() async {
    await ForYouService.show(false);
    GlobalSnackbar.message(
      (context) => context.l10n.forYouHidden,
      action: (context) =>
          SnackBarAction(label: context.l10n.undo, onPressed: () => unawaited(ForYouService.show(true))),
    );
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: ForYouService.shown,
    builder: (context, shown, _) {
      if (shown != true) return const SizedBox.shrink();
      final mixes = ref.watch(forYouProvider).valueOrNull ?? const {};
      if (mixes.isEmpty) return const SizedBox.shrink();
      final padding = MediaQuery.paddingOf(context);
      return Padding(
        padding: EdgeInsets.only(left: padding.left + 14.0, right: padding.right + 14.0, top: 16.0, bottom: 12.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(child: Text(context.l10n.forYou, style: TextTheme.of(context).titleLarge)),
                IconButton(
                  icon: const Icon(TablerIcons.eye_off, size: 20.0),
                  tooltip: context.l10n.forYouHide,
                  onPressed: () => GlobalSnackbar.trying(_hide),
                ),
              ],
            ),
            Row(
              spacing: 10.0,
              children: [
                for (final MapEntry(key: mix, value: tracks) in mixes.entries)
                  Expanded(
                    child: _MixCard(mix: mix, tracks: tracks),
                  ),
              ],
            ),
          ],
        ),
      );
    },
  );
}

String forYouTitle(ForYouMix mix, AppLocalizations l10n) => switch (mix) {
  ForYouMix.oldFavorites => l10n.forYouOldFavorites,
  ForYouMix.newToYou => l10n.forYouNewToYou,
};

class _MixCard extends StatelessWidget {
  const _MixCard({required this.mix, required this.tracks});

  final ForYouMix mix;
  final List<BaseItemDto> tracks;

  @override
  Widget build(BuildContext context) {
    final title = forYouTitle(mix, context.l10n);
    final text = TextTheme.of(context);
    return Card(
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => GlobalSnackbar.trying(() => ForYouService.play(tracks, name: title)),
        child: Padding(
          padding: const EdgeInsets.all(10.0),
          child: Row(
            spacing: 10.0,
            children: [
              SizedBox.square(dimension: 52.0, child: AlbumImage(item: tracks.first)),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(title, maxLines: 2, overflow: TextOverflow.ellipsis, style: text.titleSmall),
                    Text(
                      switch (mix) {
                        ForYouMix.oldFavorites => context.l10n.forYouOldFavoritesHelp,
                        ForYouMix.newToYou => context.l10n.forYouNewToYouHelp,
                      },
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: text.bodySmall,
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
