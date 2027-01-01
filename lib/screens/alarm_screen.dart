import 'dart:async';

import 'package:finamp/components/global_snackbar.dart';
import 'package:finamp/extensions/localizations.dart';
import 'package:finamp/screens/alarm_edit_screen.dart';
import 'package:finamp/services/alarm_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_tabler_icons/flutter_tabler_icons.dart';
import 'package:intl/intl.dart';
import 'package:permission_handler/permission_handler.dart';

/// The music alarms, and what goes for all of them.
class AlarmScreen extends StatefulWidget {
  const AlarmScreen({super.key});

  static const routeName = "/alarm";

  /// Short names of the days, Monday first like the bit mask.
  static List<String> dayNames(BuildContext context) {
    final monday = DateTime(2024, 1, 1);
    return [
      for (var day = 0; day < 7; day++)
        DateFormat.E(Localizations.localeOf(context).toString()).format(monday.add(Duration(days: day))),
    ];
  }

  static String untilText(BuildContext context, DateTime next) {
    final until = next.difference(DateTime.now());
    return context.l10n.alarmRingsIn(until.inHours, until.inMinutes % 60);
  }

  /// Like "Mon 06:30".
  static String dayAndTime(BuildContext context, DateTime time) =>
      "${dayNames(context)[time.weekday - 1]} ${TimeOfDay.fromDateTime(time).format(context)}";

  static String musicText(BuildContext context, AlarmMusic music) => switch (music.source) {
    AlarmSource.favorites => context.l10n.alarmSourceFavorites,
    AlarmSource.shuffleAll => context.l10n.alarmSourceShuffleAll,
    AlarmSource.playlist => music.playlistName ?? context.l10n.alarmSourcePlaylist,
    AlarmSource.aiDj => context.l10n.alarmSourceAiDj,
  };

  @override
  State<AlarmScreen> createState() => _AlarmScreenState();
}

class _AlarmScreenState extends State<AlarmScreen> with WidgetsBindingObserver {
  AlarmState? _state;

  /// What the one alarm there was before 1.6.115 plays.
  AlarmMusic? _firstMusic;
  int? _volume;
  bool _notificationsAllowed = true;
  bool _fullScreenAllowed = true;
  late final StreamSubscription<void> _changes;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _changes = AlarmService.changes.listen((_) => unawaited(_load()));
    unawaited(_load());
    unawaited(_checkPermissions());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_changes.cancel());
    super.dispose();
  }

  // Permissions may have been changed in Android's settings, and an alarm may have rung.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    unawaited(_checkPermissions());
    unawaited(_load());
  }

  Future<void> _load() async {
    final state = await AlarmService.load();
    final music = await AlarmService.musicOf(null);
    if (!mounted) return;
    setState(() {
      _state = state;
      _firstMusic = music;
    });
  }

  Future<void> _checkPermissions() async {
    final notifications = await Permission.notification.isGranted;
    final fullScreen = await AlarmService.canUseFullScreenIntent();
    if (!mounted) return;
    setState(() {
      _notificationsAllowed = notifications;
      _fullScreenAllowed = fullScreen;
    });
  }

  Future<void> _askForNotifications() async {
    if (_notificationsAllowed) return;
    await Permission.notification.request();
    await _checkPermissions();
  }

  Future<void> _turn(Alarm alarm, bool enabled) async {
    if (enabled) await _askForNotifications();
    final state = await AlarmService.change(alarm.id, (alarm) => alarm.copyWith(enabled: enabled));
    if (!mounted) return;
    setState(() => _state = state);
    if (state.next(alarm) case final next?) {
      GlobalSnackbar.message((context) => context.l10n.alarmSetFor(AlarmScreen.untilText(context, next)));
    }
  }

  Future<void> _add() async {
    final picked = await showTimePicker(context: context, initialTime: const TimeOfDay(hour: 7, minute: 0));
    if (picked == null) return;
    await _askForNotifications();
    final music = await AlarmService.musicOf(_state?.alarms.lastOrNull);
    final state = await AlarmService.save(Alarm(enabled: true, hour: picked.hour, minute: picked.minute, music: music));
    if (!mounted) return;
    setState(() => _state = state);
    await _edit(state.alarms.last);
  }

  Future<void> _edit(Alarm alarm) async {
    await Navigator.of(context).push(MaterialPageRoute<void>(builder: (context) => AlarmEditScreen(id: alarm.id)));
    await _load();
  }

  Future<void> _setSnooze(int minutes) async {
    await AlarmService.saveOptions(snoozeMinutes: minutes);
    await _load();
  }

  String _daysText(Alarm alarm) => switch (alarm.days) {
    0 => context.l10n.alarmOnceShort,
    127 => context.l10n.alarmEveryDay,
    31 => context.l10n.alarmWeekdays,
    96 => context.l10n.alarmWeekend,
    final days => [
      for (final (day, name) in AlarmScreen.dayNames(context).indexed)
        if (days & (1 << day) != 0) name,
    ].join(", "),
  };

  Widget _alarmCard(Alarm alarm, AlarmState state) {
    final theme = Theme.of(context);
    final next = state.next(alarm);
    final skipped = state.skipped(alarm);
    final music = alarm.music ?? _firstMusic;
    return Card(
      margin: const EdgeInsets.only(top: 12),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => _edit(alarm),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 12, 12),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      TimeOfDay(hour: alarm.hour, minute: alarm.minute).format(context),
                      style: theme.textTheme.displaySmall?.copyWith(
                        fontWeight: FontWeight.bold,
                        color: alarm.enabled ? null : theme.colorScheme.outline,
                      ),
                    ),
                    Text(
                      [_daysText(alarm), if (music != null) AlarmScreen.musicText(context, music)].join(" · "),
                      style: theme.textTheme.bodyMedium,
                    ),
                    Text(
                      next == null ? context.l10n.alarmOff : AlarmScreen.untilText(context, next),
                      style: theme.textTheme.bodySmall,
                    ),
                    if (skipped != null)
                      Text(
                        context.l10n.alarmSkips(AlarmScreen.dayAndTime(context, skipped)),
                        style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.primary),
                      ),
                  ],
                ),
              ),
              Switch(value: alarm.enabled, onChanged: (enabled) => _turn(alarm, enabled)),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final state = _state;
    if (state == null) return const Scaffold(body: Center(child: CircularProgressIndicator()));
    final textTheme = Theme.of(context).textTheme;
    final volume = _volume ?? state.volume;

    return Scaffold(
      appBar: AppBar(title: Text(context.l10n.alarm)),
      body: ListView(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        children: [
          if (!_notificationsAllowed || !_fullScreenAllowed)
            Card(
              margin: const EdgeInsets.only(top: 12),
              color: Theme.of(context).colorScheme.errorContainer,
              child: ListTile(
                leading: const Icon(TablerIcons.alert_triangle),
                title: Text(
                  !_notificationsAllowed ? context.l10n.alarmNeedsNotifications : context.l10n.alarmNeedsFullScreen,
                ),
                trailing: TextButton(
                  onPressed: () async {
                    if (!_notificationsAllowed) {
                      // Android stops showing the prompt after it was declined, so fall back to the app's settings.
                      if (!await Permission.notification.request().isGranted) await openAppSettings();
                    } else {
                      await AlarmService.openFullScreenIntentSettings();
                    }
                    await _checkPermissions();
                  },
                  child: Text(context.l10n.alarmAllow),
                ),
              ),
            ),
          for (final MapEntry(key: id, value: until) in state.snoozes.entries)
            Card(
              margin: const EdgeInsets.only(top: 12),
              child: ListTile(
                leading: const Icon(TablerIcons.zzz),
                title: Text(context.l10n.alarmSnoozedUntil(TimeOfDay.fromDateTime(until).format(context))),
                trailing: TextButton(
                  onPressed: () async {
                    await AlarmService.cancelSnooze(id);
                    await _load();
                  },
                  child: Text(MaterialLocalizations.of(context).cancelButtonLabel),
                ),
              ),
            ),
          if (state.alarms.isEmpty)
            Padding(padding: const EdgeInsets.only(top: 24, bottom: 8), child: Text(context.l10n.alarmNone)),
          for (final alarm in state.alarms) _alarmCard(alarm, state),
          const SizedBox(height: 12),
          OutlinedButton.icon(onPressed: _add, icon: const Icon(TablerIcons.plus), label: Text(context.l10n.alarmAdd)),
          const Divider(height: 32),
          Text(context.l10n.alarmForAll, style: textTheme.titleMedium),
          const SizedBox(height: 12),
          Text(context.l10n.alarmSnoozeLength),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            children: [
              for (final minutes in const [5, 10, 15, 20])
                ChoiceChip(
                  label: Text(context.l10n.alarmMinutes(minutes)),
                  selected: state.snoozeMinutes == minutes,
                  onSelected: (_) => _setSnooze(minutes),
                ),
            ],
          ),
          const SizedBox(height: 16),
          Text(context.l10n.alarmVolume(volume)),
          Slider(
            value: volume.toDouble().clamp(10, 100),
            min: 10,
            max: 100,
            divisions: 9,
            onChanged: (percent) => setState(() => _volume = percent.round()),
            onChangeEnd: (percent) => AlarmService.saveOptions(volume: percent.round()),
          ),
          Text(context.l10n.alarmVolumeHint, style: textTheme.bodySmall),
          const SizedBox(height: 24),
        ],
      ),
    );
  }
}
