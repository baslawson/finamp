import 'dart:async';

import 'package:finamp/components/global_snackbar.dart';
import 'package:finamp/extensions/localizations.dart';
import 'package:finamp/services/running_service.dart';
import 'package:finamp/services/screen_wakelock.dart';
import 'package:flutter/material.dart';
import 'package:flutter_tabler_icons/flutter_tabler_icons.dart';
import 'package:rxdart/rxdart.dart';

/// Running mode: music that follows your steps.
class RunningScreen extends StatefulWidget {
  const RunningScreen({super.key});

  static const routeName = "/running";

  @override
  State<RunningScreen> createState() => _RunningScreenState();
}

class _RunningScreenState extends State<RunningScreen> {
  bool _sensor = true;
  // As it was set, when the page is opened again during a run.
  late bool _manual = _running && RunningService.manualPace != null;
  late double _manualPace = (_running ? RunningService.manualPace : null) ?? RunningService.defaultPace;

  static bool get _running => RunningService.active.value || RunningService.starting.value;

  @override
  void initState() {
    super.initState();
    RunningService.sensorAvailable().then((available) {
      if (mounted) setState(() => _sensor = available);
    });
    unawaited(keepScreenOn(true, by: this));
  }

  @override
  void dispose() {
    unawaited(keepScreenOn(false, by: this));
    // Or it would replace what's playing minutes later, out of nowhere.
    unawaited(RunningService.cancelStart());
    super.dispose();
  }

  Future<void> _start() async {
    try {
      await RunningService.start(manualPace: _manual || !_sensor ? _manualPace : null);
    } on RunningException catch (e) {
      GlobalSnackbar.message(
        (context) => switch (e.problem) {
          RunningProblem.noTempos => context.l10n.runningNoTempos,
          RunningProblem.noSongs => context.l10n.runningNoSongs,
        },
      );
    } catch (e) {
      GlobalSnackbar.actionFailed(e);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final textTheme = Theme.of(context).textTheme;
    final colors = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: Text(l10n.runningMode)),
      body: StreamBuilder<(bool, bool, double, double?, double?)>(
        stream: Rx.combineLatest5(
          RunningService.active,
          RunningService.starting,
          RunningService.pace,
          RunningService.cadence,
          RunningService.currentTempo,
          (active, starting, pace, cadence, tempo) => (active, starting, pace, cadence, tempo),
        ),
        builder: (context, snapshot) {
          final (active, starting, pace, cadence, tempo) =
              snapshot.data ?? (false, false, RunningService.defaultPace, null, null);
          final followsSteps = _sensor && !_manual;
          return ListView(
            padding: const EdgeInsets.all(24),
            children: [
              Text(l10n.runningDescription),
              const SizedBox(height: 32),
              Center(
                child: Column(
                  children: [
                    Text(
                      (active || followsSteps ? pace : _manualPace).round().toString(),
                      style: textTheme.displayLarge?.copyWith(fontWeight: FontWeight.bold, color: colors.primary),
                    ),
                    Text(l10n.runningStepsPerMinute, style: textTheme.titleMedium),
                    const SizedBox(height: 16),
                    Wrap(
                      spacing: 24,
                      children: [
                        if (followsSteps)
                          _Stat(
                            icon: TablerIcons.shoe,
                            label: l10n.runningMeasured,
                            value: cadence == null ? "–" : cadence.round().toString(),
                          ),
                        _Stat(
                          icon: TablerIcons.metronome,
                          label: l10n.runningSongTempo,
                          value: tempo == null ? "–" : "${tempo.round()} BPM",
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 24),
              if (_sensor)
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(l10n.runningSetPaceManually),
                  subtitle: Text(l10n.runningSetPaceManuallyDescription),
                  value: _manual,
                  onChanged: (manual) {
                    setState(() => _manual = manual);
                    if (!active && !starting) return;
                    unawaited(manual ? RunningService.setManualPace(_manualPace) : RunningService.followSteps());
                  },
                )
              else
                Text(l10n.runningNoSensor, style: textTheme.bodySmall),
              if (!followsSteps) ...[
                Slider(
                  value: _manualPace,
                  min: 100,
                  max: 200,
                  divisions: 20,
                  label: _manualPace.round().toString(),
                  onChanged: (value) => setState(() => _manualPace = value),
                  onChangeEnd: (value) {
                    if (active || starting) RunningService.setManualPace(value);
                  },
                ),
              ],
              const SizedBox(height: 16),
              active
                  ? OutlinedButton.icon(
                      onPressed: RunningService.stop,
                      icon: const Icon(TablerIcons.player_stop),
                      label: Text(l10n.runningStop),
                    )
                  : FilledButton.icon(
                      onPressed: starting ? null : _start,
                      icon: starting
                          ? const SizedBox.square(dimension: 18, child: CircularProgressIndicator(strokeWidth: 2))
                          : const Icon(TablerIcons.run),
                      label: Text(starting ? l10n.runningPreparing : l10n.runningStart),
                    ),
            ],
          );
        },
      ),
    );
  }
}

class _Stat extends StatelessWidget {
  const _Stat({required this.icon, required this.label, required this.value});

  final IconData icon;
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Icon(icon),
        Text(value, style: Theme.of(context).textTheme.titleLarge),
        Text(label, style: Theme.of(context).textTheme.bodySmall),
      ],
    );
  }
}
