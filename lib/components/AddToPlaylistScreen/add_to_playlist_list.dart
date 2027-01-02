import 'dart:async';

import 'package:collection/collection.dart';
import 'package:finamp/components/load_failed.dart';
import 'package:finamp/services/recent_playlists.dart';
import 'package:finamp/components/Buttons/cta_medium.dart';
import 'package:finamp/components/PlayerScreen/queue_source_helper.dart';
import 'package:finamp/components/album_image.dart';
import 'package:finamp/l10n/app_localizations.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/services/downloads_service.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_tabler_icons/flutter_tabler_icons.dart';
import 'package:get_it/get_it.dart';
import 'package:logging/logging.dart';

import '../../menus/playlist_actions_menu.dart';
import '../../models/jellyfin_models.dart';
import '../../services/album_screen_provider.dart';
import '../confirmation_prompt_dialog.dart';
import '../global_snackbar.dart';
import 'new_playlist_dialog.dart';

final _logger = Logger("AddToPlaylist");

class AddToPlaylistList extends StatefulWidget {
  const AddToPlaylistList({super.key, required this.itemsToAdd, required this.playlistsFuture, this.reload});

  final List<BaseItemDto> itemsToAdd;
  final Future<List<BaseItemDto>> playlistsFuture;

  /// Asks for them again, after [playlistsFuture] failed.
  final Future<List<BaseItemDto>> Function()? reload;

  @override
  State<AddToPlaylistList> createState() => _AddToPlaylistListState();
}

class _AddToPlaylistListState extends State<AddToPlaylistList> {
  /// From this many playlists on, there's a box to find one.
  static const _findFrom = 8;

  /// The playlists on the server: those last used, and the others.
  late Future<(List<BaseItemDto>, List<BaseItemDto>)> _playlists = _load(widget.playlistsFuture);

  /// Made here, the last one first: playlist, isLoading, playlistItemId.
  final List<(BaseItemDto, bool, String?)> _created = [];

  /// What became of the playlists ticked here, as their tiles come and go while searching and scrolling.
  final Map<BaseItemId, AddedToPlaylist> _changed = {};

  /// Being ticked or unticked now, also when their tiles are gone.
  final Set<BaseItemId> _busy = {};

  final _find = TextEditingController();

  Future<(List<BaseItemDto>, List<BaseItemDto>)> _load(Future<List<BaseItemDto>> asked) async {
    // Waited for first: if it fails, that's what's told.
    final playlists = await asked;
    return RecentPlaylists.split(playlists, await RecentPlaylists.load());
  }

  void _setBusy(BaseItemId playlist, bool busy) {
    busy ? _busy.add(playlist) : _busy.remove(playlist);
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _find.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return FutureBuilder(
      future: _playlists,
      builder: (context, snapshot) {
        final (recent, others) = snapshot.data ?? (const <BaseItemDto>[], const <BaseItemDto>[]);
        bool found(BaseItemDto playlist) =>
            findsWords(_find.text, [playlist.name]) && !_created.any((made) => made.$1.id == playlist.id);
        Widget tile(BaseItemDto playlist, {bool isLoading = false, String? itemId}) => AddToPlaylistTile(
          key: ValueKey(playlist.id),
          playlist: playlist,
          itemsToBeAdded: widget.itemsToAdd,
          playlistItemId: itemId,
          isLoading: isLoading,
          changed: _changed[playlist.id],
          onChanged: (change) => _changed[playlist.id] = change,
          isBusy: _busy.contains(playlist.id),
          onBusy: (busy) => _setBusy(playlist.id, busy),
        );
        Widget heading(String text) => Padding(
          padding: const EdgeInsets.fromLTRB(16.0, 12.0, 16.0, 4.0),
          child: Text(text, style: Theme.of(context).textTheme.titleSmall),
        );
        final foundRecent = recent.where(found).toList();
        final foundOthers = others.where(found).toList();
        final rows = [
          createNewPlaylistButton(context),
          if (recent.length + others.length >= _findFrom)
            Padding(
              padding: const EdgeInsets.fromLTRB(16.0, 12.0, 16.0, 4.0),
              child: TextField(
                controller: _find,
                textInputAction: TextInputAction.search,
                decoration: InputDecoration(
                  isDense: true,
                  hintText: l10n.findPlaylist,
                  prefixIcon: const Icon(TablerIcons.search),
                  suffixIcon: _find.text.isEmpty
                      ? null
                      : IconButton(
                          icon: const Icon(TablerIcons.x),
                          tooltip: l10n.clear,
                          onPressed: () => setState(_find.clear),
                        ),
                ),
                onChanged: (_) => setState(() {}),
              ),
            ),
          for (final (playlist, isLoading, itemId) in _created) tile(playlist, isLoading: isLoading, itemId: itemId),
          if (foundRecent.isNotEmpty && foundOthers.isNotEmpty) heading(l10n.recentPlaylists),
          ...foundRecent.map(tile),
          if (foundRecent.isNotEmpty && foundOthers.isNotEmpty) heading(l10n.otherPlaylists),
          ...foundOthers.map(tile),
          if (snapshot.hasError && snapshot.connectionState == ConnectionState.done)
            LoadFailed(
              error: snapshot.error!,
              onRetry: () {
                final reload = widget.reload;
                if (reload == null) return;
                setState(() {
                  _playlists = _load(reload());
                });
              },
            )
          else if (!snapshot.hasData)
            const Padding(
              padding: EdgeInsets.only(top: 16.0),
              child: Center(child: CircularProgressIndicator.adaptive()),
            )
          else if (_find.text.trim().isNotEmpty && foundRecent.isEmpty && foundOthers.isEmpty)
            Padding(
              padding: const EdgeInsets.all(20.0),
              child: Text(l10n.emptyFilteredListTitle, textAlign: TextAlign.center),
            ),
          // Room for what's found above the keyboard.
          SizedBox(height: MediaQuery.viewInsetsOf(context).bottom),
        ];
        return SliverList(
          delegate: SliverChildBuilderDelegate((context, index) => rows[index], childCount: rows.length),
        );
      },
    );
  }

  Widget createNewPlaylistButton(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 16.0),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          CTAMedium(
            text: AppLocalizations.of(context)!.newPlaylist,
            icon: TablerIcons.plus,
            //accentColor: Theme.of(context).colorScheme.primary,
            onPressed: () async {
              var itemsToAdd = widget.itemsToAdd;
              // Albums and playlists do not seem to add in the correct order, so manually fetch and add all children instead of
              // relying on server to do that.
              if (itemsToAdd.length == 1 &&
                  [
                    BaseItemDtoType.album,
                    BaseItemDtoType.playlist,
                  ].contains(BaseItemDtoType.fromItem(itemsToAdd.first))) {
                try {
                  final children = await GetIt.instance<ProviderContainer>().read(
                    getAlbumOrPlaylistTracksProvider(itemsToAdd.first).future,
                  );
                  itemsToAdd = children.$1;
                } catch (e) {
                  GlobalSnackbar.actionFailed(e);
                  return;
                }
              }

              if (!context.mounted) return;

              var dialogResult = await showDialog<(Future<BaseItemId>, String?)?>(
                context: context,
                builder: (context) => NewPlaylistDialog(
                  itemsToAdd: itemsToAdd.map((item) {
                    return item.id;
                  }).toList(),
                ),
              );
              if (dialogResult != null) {
                final pending = (
                  BaseItemDto(id: BaseItemId("pending ${_created.length}"), name: dialogResult.$2),
                  true,
                  null as String?,
                );
                setState(() => _created.insert(0, pending));
                final BaseItemId newId;
                try {
                  newId = await dialogResult.$1;
                } catch (e) {
                  GlobalSnackbar.actionFailed(e);
                  if (!mounted) return;
                  setState(() => _created.remove(pending));
                  return;
                }
                unawaited(RecentPlaylists.note(newId));
                // It's there now, whatever happens to finding out more about it.
                var playlist = BaseItemDto(id: newId, name: dialogResult.$2, type: "Playlist");
                // Empty means that it holds the item, but not under which id.
                var trackId = "";
                try {
                  // Give the server time to calculate an initial playlist image
                  await Future<void>.delayed(const Duration(seconds: 1));
                  final jellyfinApiHelper = GetIt.instance<JellyfinApiHelper>();
                  playlist = await jellyfinApiHelper.getItemById(newId);

                  if (widget.itemsToAdd.length == 1 &&
                      BaseItemDtoType.fromItem(widget.itemsToAdd.first) == BaseItemDtoType.track) {
                    var playlistItems = await jellyfinApiHelper.getItems(parentItem: playlist, fields: "");
                    trackId =
                        playlistItems
                            ?.firstWhereOrNull((element) => element.id == widget.itemsToAdd.first.id)
                            ?.playlistItemId ??
                        "";
                  }
                } catch (e) {
                  _logger.warning("Couldn't load the new playlist", e);
                }
                if (!mounted) return;
                setState(() => _created[_created.indexOf(pending)] = (playlist, false, trackId));
              }
            },
          ),
        ],
      ),
    );
  }
}

/// What became of a playlist by ticking or unticking it: whether it holds the song, under which id, and how many it has.
typedef AddedToPlaylist = ({bool included, String? playlistItemId, int? childCount});

class AddToPlaylistTile extends ConsumerStatefulWidget {
  const AddToPlaylistTile({
    super.key,
    required this.playlist,
    this.playlistItemId,
    required this.itemsToBeAdded,
    this.isLoading = false,
    this.changed,
    this.onChanged,
    this.isBusy = false,
    this.onBusy,
  });

  final BaseItemDto playlist;
  final List<BaseItemDto> itemsToBeAdded;
  final String? playlistItemId;
  final bool isLoading;

  /// What was made of the playlist before this tile was there.
  final AddedToPlaylist? changed;
  final void Function(AddedToPlaylist change)? onChanged;

  /// Whether it's being ticked or unticked, here or in a tile that was there before.
  final bool isBusy;
  final void Function(bool busy)? onBusy;

  @override
  ConsumerState<AddToPlaylistTile> createState() => _AddToPlaylistTileState();
}

class _AddToPlaylistTileState extends ConsumerState<AddToPlaylistTile> {
  String? playlistItemId;
  int? childCount;
  bool? itemIsIncluded;

  @override
  void initState() {
    super.initState();
    _updateState();
  }

  @override
  void didUpdateWidget(AddToPlaylistTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    _updateState();
  }

  /// Ticked or unticked by this tile now.
  bool _toggling = false;

  Future<bool> _toggle(bool alreadyInPlaylist) async {
    final onBusy = widget.onBusy;
    _toggling = true;
    onBusy?.call(true);
    try {
      return await _change(alreadyInPlaylist);
    } finally {
      _toggling = false;
      onBusy?.call(false);
    }
  }

  Future<bool> _change(bool alreadyInPlaylist) async {
    final single = BaseItemDtoType.fromItem(widget.itemsToBeAdded.first) == BaseItemDtoType.track;
    final willAddMultipleTracks = widget.itemsToBeAdded.length > 1 || !single;
    final isMultipleTracks = widget.itemsToBeAdded.length > 1 && single;
    if (alreadyInPlaylist) {
      // Only single tracks can be removed from playlists
      if (willAddMultipleTracks) {
        return true;
      }
      // If playlistItemId is null, we need to fetch from the server before we can remove
      if (playlistItemId == null) {
        final jellyfinApiHelper = GetIt.instance<JellyfinApiHelper>();
        var newItems = await jellyfinApiHelper.getItems(parentItem: widget.playlist, fields: "");

        playlistItemId = newItems?.firstWhereOrNull((x) => x.id == widget.itemsToBeAdded.first.id)?.playlistItemId;
        if (playlistItemId == null) {
          // We were already not part of the playlist,. so removal is complete
          _noteChange(included: false, itemId: null, count: newItems?.length ?? 0);
          return false;
        }
      }
      // part of playlist, remove, also when the menu was closed meanwhile
      bool removed = await removeFromPlaylistNow(widget.playlist, playlistItemId!);
      if (removed) {
        _noteChange(included: false, itemId: null, count: childCount == null ? null : childCount! - 1);
      }
      return !removed;
    } else {
      // add item collection or multiple tracks to playlist
      if (willAddMultipleTracks) {
        bool confirmed = false;
        String promptText;
        if (isMultipleTracks) {
          promptText = AppLocalizations.of(context)!.confirmAddMultipleTracksToPlaylist(widget.itemsToBeAdded.length);
        } else {
          String itemType = switch (BaseItemDtoType.fromItem(widget.itemsToBeAdded.first)) {
            BaseItemDtoType.album => "album",
            BaseItemDtoType.artist => "artist",
            BaseItemDtoType.genre => "genre",
            BaseItemDtoType.playlist => "playlist",
            _ => "unknown",
          };
          promptText = AppLocalizations.of(
            context,
          )!.confirmAddCollectionItemToPlaylist(itemType, widget.itemsToBeAdded.first.name ?? "Unknown");
        }
        await showDialog<void>(
          context: context,
          builder: (context) => ConfirmationPromptDialog(
            promptText: promptText,
            confirmButtonText: AppLocalizations.of(context)!.addButtonLabel,
            onConfirmed: () => confirmed = true,
          ),
        );
        if (!confirmed) return false;
      }
      bool added = await addItemsToPlaylist(widget.itemsToBeAdded, widget.playlist);
      if (added) {
        final jellyfinApiHelper = GetIt.instance<JellyfinApiHelper>();
        List<BaseItemDto>? newItems;
        try {
          newItems = await jellyfinApiHelper.getItems(parentItem: widget.playlist, fields: "");
        } catch (e) {
          // It's been added all the same. Its place in the playlist is looked up when it's taken out again.
          _logger.warning("Couldn't load the playlist it was added to", e);
        }
        _noteChange(
          included: true,
          itemId: newItems?.firstWhereOrNull((x) => x.id == widget.itemsToBeAdded.first.id)?.playlistItemId,
          count: newItems?.length ?? childCount,
        );
        return true; // this is called before the state is updated
      }
      return added;
    }
  }

  /// Also when this tile is gone by now, as while searching: the next one for this playlist has to know.
  void _noteChange({required bool included, required String? itemId, required int? count}) {
    void change() {
      itemIsIncluded = included;
      playlistItemId = itemId;
      childCount = count;
    }

    mounted ? setState(change) : change();
    widget.onChanged?.call((included: included, playlistItemId: itemId, childCount: count));
  }

  void _updateState() {
    if (widget.changed case final changed?) {
      playlistItemId = changed.playlistItemId;
      childCount = changed.childCount;
      itemIsIncluded = changed.included;
    } else if (!widget.isLoading) {
      // Without an id it's looked up when it's needed.
      playlistItemId = widget.playlistItemId == "" ? null : widget.playlistItemId;
      childCount = widget.playlist.childCount;
      if (widget.playlistItemId != null) {
        itemIsIncluded = true;
      } else {
        final downloadsService = GetIt.instance<DownloadsService>();
        if (widget.itemsToBeAdded.length > 1) {
          itemIsIncluded = false;
        } else {
          itemIsIncluded = downloadsService.checkIfInCollection(widget.playlist, widget.itemsToBeAdded.first);
        }
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final isOffline = ref.watch(finampSettingsProvider.isOffline);
    return PlaylistActionsPlaylistListTile(
      forceLoading: widget.isLoading || (widget.isBusy && !_toggling),
      title: widget.playlist.name ?? AppLocalizations.of(context)!.unknownName,
      subtitle: AppLocalizations.of(context)!.trackCount(childCount ?? 0),
      leading: AlbumImage(item: widget.playlist),
      positiveIcon: TablerIcons.circle_check_filled,
      negativeIcon: itemIsIncluded == null
          // we don't actually know if the track is part of the playlist
          ? TablerIcons.circle_dashed_plus
          : TablerIcons.circle_plus,
      initialState: itemIsIncluded ?? false,
      onToggle: _toggle,
      enabled: !isOffline && !widget.isLoading && (!widget.isBusy || _toggling),
    );
  }
}
