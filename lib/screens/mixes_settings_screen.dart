import 'package:finamp/components/global_snackbar.dart';
import 'package:finamp/components/harmonic_mixing_switch.dart';
import 'package:finamp/extensions/localizations.dart';
import 'package:finamp/screens/radio_controls_screen.dart';
import 'package:finamp/services/analyzer_service.dart';
import 'package:finamp/services/listening_preferences.dart';
import 'package:finamp/services/radio_tuning.dart';
import 'package:flutter/material.dart';

/// How Radio and mixes choose their songs, apart from Radio controls, which tunes the Radio that's playing.
class MixesSettingsScreen extends StatefulWidget {
  const MixesSettingsScreen({super.key});

  static const routeName = "/settings/mixes";

  @override
  State<MixesSettingsScreen> createState() => _MixesSettingsScreenState();
}

class _MixesSettingsScreenState extends State<MixesSettingsScreen> {
  bool _harmonic = HarmonicMixing.enabled;

  @override
  void initState() {
    super.initState();
    HarmonicMixing.load().then((enabled) {
      if (mounted) setState(() => _harmonic = enabled);
    });
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(context.l10n.radioAndMixes)),
    body: ListView(
      padding: const EdgeInsets.only(bottom: 40),
      children: [
        SwitchListTile(
          title: Text(context.l10n.harmonicMixingRadio),
          subtitle: Text(context.l10n.harmonicMixingDescription),
          value: _harmonic,
          onChanged: (enabled) async {
            if (enabled && !await AnalyzerService.isConfigured()) {
              GlobalSnackbar.message((context) => context.l10n.analyzerNotSetUp);
            }
            await HarmonicMixing.setEnabled(enabled);
            if (mounted) setState(() => _harmonic = enabled);
          },
        ),
        if (_harmonic) const HarmonicStrengthSlider(),
        const Divider(),
        ValueListenableBuilder(
          valueListenable: ListeningSession.excludeFromLearning,
          builder: (context, exclude, _) => SwitchListTile(
            title: Text(context.l10n.listeningDontLearn),
            subtitle: Text(context.l10n.listeningDontLearnDescription),
            value: exclude,
            onChanged: (value) => ListeningSession.excludeFromLearning.value = value,
          ),
        ),
        const Divider(),
        ListTile(
          leading: const Icon(Icons.radio),
          title: Text(context.l10n.radioControls),
          subtitle: Text(context.l10n.radioAndMixesControls),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const RadioControlsScreen())),
        ),
      ],
    ),
  );
}
