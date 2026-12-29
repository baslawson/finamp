import 'package:finamp/components/SettingsScreen/saves_settings.dart';
import 'package:finamp/components/block_artist_dialog.dart';
import 'package:finamp/extensions/localizations.dart';
import 'package:finamp/screens/skipped_songs_screen.dart';
import 'package:finamp/services/list_duplicates.dart';
import 'package:finamp/services/listening_preferences.dart';
import 'package:finamp/services/played_recently.dart';
import 'package:flutter/material.dart';
import 'package:flutter_tabler_icons/flutter_tabler_icons.dart';

/// Which songs new queues and mixes leave out: ones heard lately, other versions, and blocked artists.
class SongsToLeaveOutScreen extends StatefulWidget {
  const SongsToLeaveOutScreen({super.key});

  static const routeName = "/settings/leave-out";

  /// This page's options were on "Listening enhancements" before; its route still leads here.
  static const oldRouteName = "/settings/listening-enhancements";

  @override
  State<SongsToLeaveOutScreen> createState() => _SongsToLeaveOutScreenState();
}

class _SongsToLeaveOutScreenState extends State<SongsToLeaveOutScreen> with SavesSettings {
  @override
  Future<void> load() async {
    await ListeningPreferences.ensureLoaded();
    await PlayedRecently.ensureLoaded();
    await ListDuplicates.ensureLoaded();
  }

  /// Asks for a custom number of hours to leave heard songs out for.
  Future<void> _chooseCustomHours() async {
    final hours = await showDialog<int>(context: context, builder: (_) => const _CustomHoursDialog());
    if (hours != null) await save(() => PlayedRecently.setHours(hours));
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(context.l10n.songsToLeaveOut)),
    body: !ready
        ? const Center(child: CircularProgressIndicator())
        : ListenableBuilder(
            listenable: Listenable.merge([
              ListeningPreferences.changed,
              PlayedRecently.changed,
              ListDuplicates.changed,
            ]),
            builder: (context, _) => ListView(
              children: [
                SwitchListTile(
                  title: Text(context.l10n.noRepeatsTitle),
                  subtitle: Text(context.l10n.noRepeatsDescription),
                  value: PlayedRecently.isOn,
                  onChanged: saving ? null : (v) => save(() => PlayedRecently.setOn(v)),
                ),
                if (PlayedRecently.isOn)
                  ListTile(
                    title: Text(context.l10n.noRepeatsFor),
                    subtitle: Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Wrap(
                        spacing: 8,
                        runSpacing: 4,
                        children: [
                          for (final hours in PlayedRecently.presets)
                            ChoiceChip(
                              label: Text(context.l10n.noRepeatsHours(hours)),
                              selected: PlayedRecently.hours == hours,
                              onSelected: saving ? null : (_) => save(() => PlayedRecently.setHours(hours)),
                            ),
                          ChoiceChip(
                            label: Text(
                              PlayedRecently.presets.contains(PlayedRecently.hours)
                                  ? context.l10n.noRepeatsCustom
                                  : "${context.l10n.noRepeatsCustom}: ${context.l10n.noRepeatsHours(PlayedRecently.hours)}",
                            ),
                            selected: !PlayedRecently.presets.contains(PlayedRecently.hours),
                            onSelected: saving ? null : (_) => _chooseCustomHours(),
                          ),
                        ],
                      ),
                    ),
                  ),
                ListTile(
                  title: Text(
                    context.l10n.noRepeatsHeardCount(
                      PlayedRecently.heardCount,
                      context.l10n.noRepeatsHours(PlayedRecently.hours),
                    ),
                  ),
                  trailing: TextButton(
                    onPressed: saving || PlayedRecently.heardCount == 0 ? null : () => save(PlayedRecently.clear),
                    child: Text(context.l10n.noRepeatsClear),
                  ),
                ),
                const Divider(),
                ListTile(
                  title: Text(context.l10n.oneVersionTitle),
                  subtitle: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(context.l10n.oneVersionDescription),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 8,
                        runSpacing: 4,
                        children: [
                          for (final (mode, label) in [
                            (ListDuplicatesMode.off, context.l10n.oneVersionOff),
                            (ListDuplicatesMode.playlists, context.l10n.oneVersionPlaylists),
                            (ListDuplicatesMode.everyList, context.l10n.oneVersionEveryList),
                          ])
                            ChoiceChip(
                              label: Text(label),
                              selected: ListDuplicates.mode == mode,
                              onSelected: saving ? null : (_) => save(() => ListDuplicates.setMode(mode)),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
                const Divider(),
                ListTile(
                  title: Text(context.l10n.listeningResting),
                  subtitle: Text(context.l10n.listeningRestDescription),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(context.l10n.listeningBlockScope),
                      Wrap(
                        spacing: 8,
                        children: [
                          for (final (everywhere, label) in [
                            (false, context.l10n.listeningBlockMixes),
                            (true, context.l10n.listeningBlockEverything),
                          ])
                            ChoiceChip(
                              label: Text(label),
                              selected: ListeningPreferences.everywhere == everywhere,
                              onSelected: saving
                                  ? null
                                  : (_) => save(() => ListeningPreferences.setEverywhere(everywhere)),
                            ),
                        ],
                      ),
                      Text(context.l10n.listeningBlockScopeHelp, style: Theme.of(context).textTheme.bodySmall),
                    ],
                  ),
                ),
                for (final rest
                    in ListeningPreferences.rests..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase())))
                  ListTile(
                    leading: Icon(rest.artist ? Icons.person_off_outlined : Icons.music_note),
                    title: Text(rest.name),
                    subtitle: Text(
                      rest.artist
                          ? blockedText(context, rest)
                          : context.l10n.listeningRestUntil(whenText(context, rest.until)),
                    ),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (rest.artist)
                          IconButton(
                            tooltip: context.l10n.listeningChangeTime,
                            icon: const Icon(Icons.edit_calendar),
                            onPressed: saving
                                ? null
                                : () async {
                                    await showBlockArtistDialog(context, [(name: rest.name, id: rest.artistId)]);
                                    if (mounted) setState(() {});
                                  },
                          ),
                        IconButton(
                          tooltip: rest.artist ? context.l10n.unblock : context.l10n.listeningRemove,
                          icon: const Icon(Icons.close),
                          onPressed: saving ? null : () => save(() => ListeningPreferences.removeRest(rest.key)),
                        ),
                      ],
                    ),
                  ),
                if (ListeningPreferences.rests.length > 1)
                  Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      child: TextButton(
                        onPressed: saving ? null : () => save(ListeningPreferences.clearRests),
                        child: Text(context.l10n.listeningClearAll),
                      ),
                    ),
                  ),
                const Divider(),
                ListTile(
                  leading: const Icon(TablerIcons.player_skip_forward),
                  title: Text(context.l10n.skippedSongs),
                  subtitle: Text(context.l10n.skippedSongsDescription),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.of(context).pushNamed(SkippedSongsScreen.routeName),
                ),
                const SizedBox(height: 40),
              ],
            ),
          ),
  );
}

/// A number of hours, from 1 to [PlayedRecently.maxHours]. Its own state owns the text field, so it's only disposed
/// once the dialog has finished closing.
class _CustomHoursDialog extends StatefulWidget {
  const _CustomHoursDialog();

  @override
  State<_CustomHoursDialog> createState() => _CustomHoursDialogState();
}

class _CustomHoursDialogState extends State<_CustomHoursDialog> {
  late final _field = TextEditingController(text: "${PlayedRecently.hours}");

  int? get _hours {
    final value = int.tryParse(_field.text.trim());
    return value != null && value >= 1 && value <= PlayedRecently.maxHours ? value : null;
  }

  @override
  void dispose() {
    _field.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(context.l10n.noRepeatsFor),
    content: TextField(
      controller: _field,
      autofocus: true,
      keyboardType: TextInputType.number,
      decoration: InputDecoration(labelText: context.l10n.noRepeatsCustomLabel(PlayedRecently.maxHours)),
      onChanged: (_) => setState(() {}),
      onSubmitted: (_) {
        if (_hours case final hours?) Navigator.pop(context, hours);
      },
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: Text(MaterialLocalizations.of(context).cancelButtonLabel),
      ),
      TextButton(
        onPressed: _hours == null ? null : () => Navigator.pop(context, _hours),
        child: Text(MaterialLocalizations.of(context).okButtonLabel),
      ),
    ],
  );
}
