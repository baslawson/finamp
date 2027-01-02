import 'dart:async';

import 'package:finamp/services/recent_playlists.dart';
import 'package:finamp/components/global_snackbar.dart';
import 'package:finamp/extensions/localizations.dart';
import 'package:finamp/models/finamp_models.dart';
import 'package:finamp/models/jellyfin_models.dart';
import 'package:finamp/screens/alarm_screen.dart';
import 'package:finamp/services/alarm_mixes.dart';
import 'package:finamp/services/alarm_service.dart';
import 'package:finamp/services/downloads_service.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:finamp/services/jellyfin_api_helper.dart';
import 'package:flutter/material.dart';
import 'package:flutter_tabler_icons/flutter_tabler_icons.dart';
import 'package:get_it/get_it.dart';
import 'package:logging/logging.dart';

/// One alarm: its time and days, what it plays and how long it takes to reach full volume. Every change is saved at
/// once.
class AlarmEditScreen extends StatefulWidget {
  const AlarmEditScreen({super.key, required this.id});

  final int id;

  @override
  State<AlarmEditScreen> createState() => _AlarmEditScreenState();
}

class _AlarmEditScreenState extends State<AlarmEditScreen> with WidgetsBindingObserver {
  static final _logger = Logger("AlarmEditScreen");

  AlarmState? _state;
  Alarm? _alarm;
  AlarmMusic? _music;
  late final StreamSubscription<void> _changes;
  final _prompt = TextEditingController();
  Timer? _typing;

  /// Whether the AI has chosen the songs already.
  bool _mixReady = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _changes = AlarmService.changes.listen((_) => unawaited(_load()));
    AlarmMixes.changed.addListener(_checkMix);
    unawaited(_load());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_changes.cancel());
    AlarmMixes.changed.removeListener(_checkMix);
    if (_typing?.isActive ?? false) unawaited(_savePrompt());
    _typing?.cancel();
    _prompt.dispose();
    super.dispose();
  }

  // It may have rung, or been snoozed.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(_load());
  }

  Future<void> _load() async {
    final state = await AlarmService.load();
    final alarm = state.alarms.where((alarm) => alarm.id == widget.id).firstOrNull;
    final music = await AlarmService.musicOf(alarm);
    if (!mounted || alarm == null) return;
    // Not while it's being typed.
    if (!(_typing?.isActive ?? false)) _prompt.text = music.aiPrompt;
    setState(() {
      _state = state;
      _alarm = alarm;
      _music = music;
    });
    await _checkMix();
  }

  Future<void> _checkMix() async {
    final music = _music;
    final ready =
        music?.source == AlarmSource.aiDj && await AlarmMixes.ready(widget.id, music!.aiPrompt.trim()) != null;
    if (mounted) setState(() => _mixReady = ready);
  }

  Future<void> _change(Alarm Function(Alarm alarm) change, {bool tell = false}) async {
    setState(() => _alarm = change(_alarm!));
    final state = await AlarmService.change(widget.id, change);
    final alarm = state.alarms.where((alarm) => alarm.id == widget.id).firstOrNull;
    if (!mounted || alarm == null) return;
    setState(() {
      _state = state;
      _alarm = alarm;
    });
    final next = state.next(alarm);
    if (tell && next != null) {
      GlobalSnackbar.message((context) => context.l10n.alarmSetFor(AlarmScreen.untilText(context, next)));
    }
  }

  Future<void> _saveMusic(AlarmMusic music) async {
    setState(() => _music = music);
    await _change((alarm) => alarm.copyWith(music: music));
    await _checkMix();
  }

  // Also called while the page closes, so it sets no state.
  Future<void> _savePrompt() async {
    final music = _music = (
      source: _music!.source,
      playlistId: _music!.playlistId,
      playlistName: _music!.playlistName,
      aiPrompt: _prompt.text,
      fadeMinutes: _music!.fadeMinutes,
    );
    await AlarmService.change(widget.id, (alarm) => alarm.copyWith(music: music));
    await _checkMix();
  }

  Future<void> _delete() async {
    _typing?.cancel();
    await AlarmService.delete(widget.id);
    if (mounted) Navigator.of(context).pop();
  }

  /// The server's, or what's downloaded when it can't be reached.
  Future<({bool connected, List<BaseItemDto> playlists})> _playlists() async {
    if (!FinampSettingsHelper.finampSettings.isOffline) {
      try {
        final playlists = await GetIt.instance<JellyfinApiHelper>()
            .getItems(includeItemTypes: BaseItemDtoType.playlist.jellyfinName, recursive: true, sortBy: "SortName")
            .timeout(const Duration(seconds: 15));
        return (connected: true, playlists: playlists ?? <BaseItemDto>[]);
      } catch (e) {
        _logger.warning("Couldn't load the playlists, showing the downloaded ones", e);
      }
    }
    final downloaded = await GetIt.instance<DownloadsService>().getAllCollections(
      includeItemTypes: [BaseItemDtoType.playlist],
    );
    return (
      connected: false,
      playlists: downloaded.map((stub) => stub.baseItem).nonNulls.toList()
        ..sort((a, b) => (a.name ?? "").toLowerCase().compareTo((b.name ?? "").toLowerCase())),
    );
  }

  Future<void> _pickPlaylist() async {
    final (:connected, :playlists) = await _playlists();
    if (!mounted) return;
    if (playlists.isEmpty) {
      GlobalSnackbar.message((context) => connected ? context.l10n.alarmNoPlaylistsYet : context.l10n.alarmNoPlaylists);
      return;
    }
    final picked = await showDialog<BaseItemDto>(
      context: context,
      builder: (context) => _PlaylistPicker(playlists: playlists),
    );
    if (picked == null || !mounted) return;
    await _saveMusic((
      source: AlarmSource.playlist,
      playlistId: picked.id.raw,
      playlistName: picked.name,
      aiPrompt: _prompt.text,
      fadeMinutes: _music!.fadeMinutes,
    ));
  }

  @override
  Widget build(BuildContext context) {
    final state = _state;
    final alarm = _alarm;
    final music = _music;
    if (state == null || alarm == null || music == null) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    final textTheme = Theme.of(context).textTheme;
    final time = TimeOfDay(hour: alarm.hour, minute: alarm.minute);
    final next = state.next(alarm);
    final skipped = state.skipped(alarm);

    AlarmMusic withMusic({AlarmSource? source, int? fadeMinutes}) => (
      source: source ?? music.source,
      playlistId: music.playlistId,
      playlistName: music.playlistName,
      aiPrompt: _prompt.text,
      fadeMinutes: fadeMinutes ?? music.fadeMinutes,
    );

    return Scaffold(
      appBar: AppBar(
        title: Text(context.l10n.alarm),
        actions: [
          IconButton(icon: const Icon(TablerIcons.trash), tooltip: context.l10n.alarmDelete, onPressed: _delete),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        children: [
          Row(
            children: [
              Expanded(
                child: InkWell(
                  borderRadius: BorderRadius.circular(12),
                  onTap: () async {
                    final picked = await showTimePicker(context: context, initialTime: time);
                    if (picked == null || !mounted) return;
                    await _change(
                      (alarm) => alarm.copyWith(enabled: true, hour: picked.hour, minute: picked.minute),
                      tell: true,
                    );
                  },
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Text(
                      time.format(context),
                      style: textTheme.displayMedium?.copyWith(
                        fontWeight: FontWeight.bold,
                        color: alarm.enabled ? null : Theme.of(context).colorScheme.outline,
                      ),
                    ),
                  ),
                ),
              ),
              Switch(
                value: alarm.enabled,
                onChanged: (enabled) => _change((alarm) => alarm.copyWith(enabled: enabled), tell: true),
              ),
            ],
          ),
          Text(
            next == null ? context.l10n.alarmOff : AlarmScreen.untilText(context, next),
            style: textTheme.bodyMedium,
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final (day, name) in AlarmScreen.dayNames(context).indexed)
                FilterChip(
                  label: Text(name),
                  selected: alarm.days & (1 << day) != 0,
                  onSelected: (_) => _change((alarm) => alarm.copyWith(days: alarm.days ^ (1 << day)), tell: true),
                ),
            ],
          ),
          if (alarm.days == 0)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(context.l10n.alarmOnce, style: textTheme.bodySmall),
            )
          else if (skipped != null)
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(TablerIcons.player_skip_forward),
              title: Text(context.l10n.alarmSkips(AlarmScreen.dayAndTime(context, skipped))),
              trailing: TextButton(
                onPressed: () => _change((alarm) => alarm.copyWith(skipDay: 0)),
                child: Text(MaterialLocalizations.of(context).cancelButtonLabel),
              ),
            )
          else if (next != null)
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: TextButton.icon(
                onPressed: () => _change((alarm) => alarm.skipping(next)),
                icon: const Icon(TablerIcons.player_skip_forward),
                label: Text(context.l10n.alarmSkipNext(AlarmScreen.dayAndTime(context, next))),
              ),
            ),
          const Divider(height: 32),
          Text(context.l10n.alarmWakeUpTo, style: textTheme.titleMedium),
          RadioGroup<AlarmSource>(
            groupValue: music.source,
            onChanged: (source) async {
              if (source == AlarmSource.playlist) {
                await _pickPlaylist();
              } else if (source != null) {
                await _saveMusic(withMusic(source: source));
              }
            },
            child: Column(
              children: [
                RadioListTile(
                  contentPadding: EdgeInsets.zero,
                  value: AlarmSource.favorites,
                  title: Text(context.l10n.alarmSourceFavorites),
                ),
                RadioListTile(
                  contentPadding: EdgeInsets.zero,
                  value: AlarmSource.shuffleAll,
                  title: Text(context.l10n.alarmSourceShuffleAll),
                ),
                RadioListTile(
                  contentPadding: EdgeInsets.zero,
                  value: AlarmSource.playlist,
                  title: Text(context.l10n.alarmSourcePlaylist),
                  subtitle: music.playlistName == null ? null : Text(music.playlistName!),
                  secondary: music.source == AlarmSource.playlist
                      ? IconButton(
                          icon: const Icon(TablerIcons.edit),
                          tooltip: context.l10n.alarmPickPlaylist,
                          onPressed: _pickPlaylist,
                        )
                      : null,
                ),
                RadioListTile(
                  contentPadding: EdgeInsets.zero,
                  value: AlarmSource.aiDj,
                  title: Text(context.l10n.alarmSourceAiDj),
                ),
              ],
            ),
          ),
          if (music.source == AlarmSource.aiDj) ...[
            TextField(
              controller: _prompt,
              decoration: InputDecoration(
                labelText: context.l10n.aiDjPrompt,
                hintText: context.l10n.alarmAiDjHint,
                border: const OutlineInputBorder(),
              ),
              onChanged: (_) {
                _typing?.cancel();
                _typing = Timer(const Duration(milliseconds: 500), () => unawaited(_savePrompt()));
              },
            ),
            if (_mixReady || AlarmMixes.isChoosing(widget.id))
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  _mixReady ? context.l10n.alarmSongsReady : context.l10n.alarmChoosingSongs,
                  style: textTheme.bodySmall,
                ),
              ),
          ],
          const SizedBox(height: 16),
          Text(context.l10n.alarmFadeIn(music.fadeMinutes), style: textTheme.titleMedium),
          Slider(
            value: music.fadeMinutes.toDouble(),
            max: 15,
            divisions: 15,
            onChanged: (minutes) => setState(() => _music = withMusic(fadeMinutes: minutes.round())),
            onChangeEnd: (minutes) => _saveMusic(withMusic(fadeMinutes: minutes.round())),
          ),
          const SizedBox(height: 8),
          OutlinedButton.icon(
            onPressed: () async {
              if (_typing?.isActive ?? false) {
                _typing?.cancel();
                await _savePrompt();
              }
              if (context.mounted) await AlarmService.ring(Navigator.of(context), id: alarm.id);
            },
            icon: const Icon(TablerIcons.alarm),
            label: Text(context.l10n.alarmTest),
          ),
          const SizedBox(height: 24),
        ],
      ),
    );
  }
}

/// Picks one of [playlists], with a box to find it when there are many.
class _PlaylistPicker extends StatefulWidget {
  const _PlaylistPicker({required this.playlists});

  final List<BaseItemDto> playlists;

  @override
  State<_PlaylistPicker> createState() => _PlaylistPickerState();
}

class _PlaylistPickerState extends State<_PlaylistPicker> {
  String _find = "";

  @override
  Widget build(BuildContext context) => SimpleDialog(
    title: Text(context.l10n.alarmPickPlaylist),
    children: [
      if (widget.playlists.length >= 8)
        Padding(
          padding: const EdgeInsets.fromLTRB(24.0, 0.0, 24.0, 8.0),
          child: TextField(
            decoration: InputDecoration(
              isDense: true,
              hintText: context.l10n.findPlaylist,
              prefixIcon: const Icon(Icons.search),
            ),
            onChanged: (text) => setState(() => _find = text),
          ),
        ),
      for (final playlist in widget.playlists)
        if (findsWords(_find, [playlist.name]))
          SimpleDialogOption(onPressed: () => Navigator.of(context).pop(playlist), child: Text(playlist.name ?? "")),
    ],
  );
}
