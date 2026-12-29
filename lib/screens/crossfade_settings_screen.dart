import 'package:finamp/components/global_snackbar.dart';
import 'package:finamp/extensions/localizations.dart';
import 'package:finamp/services/analyzer_service.dart';
import 'package:finamp/services/crossfade_service.dart';
import 'package:finamp/services/dj_transition_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_tabler_icons/flutter_tabler_icons.dart';

/// How one song goes over into the next: crossfade and DJ transitions.
class CrossfadeSettingsScreen extends StatefulWidget {
  const CrossfadeSettingsScreen({super.key});

  static const routeName = "/settings/crossfade";

  @override
  State<CrossfadeSettingsScreen> createState() => _CrossfadeSettingsScreenState();
}

class _CrossfadeSettingsScreenState extends State<CrossfadeSettingsScreen> {
  CrossfadeSettings? _settings;
  bool _tempoMatching = false;
  bool _djTransitions = false;

  @override
  void initState() {
    super.initState();
    CrossfadeService.loadSettings().then((settings) {
      if (mounted) setState(() => _settings = settings);
    });
    CrossfadeService.loadTempoMatching().then((enabled) {
      if (mounted) setState(() => _tempoMatching = enabled);
    });
    DjTransitionService.isEnabled().then((enabled) {
      if (mounted) setState(() => _djTransitions = enabled);
    });
  }

  Future<void> _save(CrossfadeSettings settings) async {
    setState(() => _settings = settings);
    await CrossfadeService.saveSettings(settings);
  }

  @override
  Widget build(BuildContext context) {
    final settings = _settings;
    final textTheme = Theme.of(context).textTheme;
    return Scaffold(
      appBar: AppBar(title: Text(context.l10n.songTransitions)),
      body: settings == null
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              children: [
                Text(context.l10n.crossfade, style: textTheme.titleLarge),
                const SizedBox(height: 4),
                Text(context.l10n.crossfadeDescription),
                const SizedBox(height: 16),
                Text(context.l10n.crossfadeLength(settings.seconds), style: textTheme.titleMedium),
                Slider(
                  value: settings.seconds.toDouble(),
                  max: CrossfadeService.maxSeconds.toDouble(),
                  divisions: CrossfadeService.maxSeconds,
                  onChanged: (seconds) => setState(
                    () => _settings = (seconds: seconds.round(), keepAlbumsGapless: settings.keepAlbumsGapless),
                  ),
                  onChangeEnd: (seconds) =>
                      _save((seconds: seconds.round(), keepAlbumsGapless: settings.keepAlbumsGapless)),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(context.l10n.crossfadeKeepAlbums),
                  subtitle: Text(context.l10n.crossfadeKeepAlbumsSubtitle),
                  value: settings.keepAlbumsGapless,
                  onChanged: settings.seconds == 0
                      ? null
                      : (keep) => _save((seconds: settings.seconds, keepAlbumsGapless: keep)),
                ),
                const SizedBox(height: 16),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(context.l10n.tempoMatchedTransitions),
                  subtitle: Text(context.l10n.tempoMatchedTransitionsHelp),
                  value: _tempoMatching,
                  onChanged: settings.seconds == 0 || !CrossfadeService.tempoMatchingSupported
                      ? null
                      : (value) async {
                          setState(() => _tempoMatching = value);
                          await CrossfadeService.saveTempoMatching(value);
                        },
                ),
                OutlinedButton.icon(
                  onPressed: settings.seconds == 0
                      ? null
                      : () async {
                          if (!await CrossfadeService.tryNow()) {
                            GlobalSnackbar.message((context) => context.l10n.crossfadeTryNowUnavailable);
                          }
                        },
                  icon: const Icon(TablerIcons.player_track_next),
                  label: Text(context.l10n.crossfadeTryNow),
                ),
                const Divider(height: 32),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(context.l10n.djTransitions),
                  subtitle: Text(context.l10n.djTransitionsDescription),
                  value: _djTransitions,
                  onChanged: (enabled) async {
                    if (enabled && !await AnalyzerService.isConfigured()) {
                      GlobalSnackbar.message((context) => context.l10n.analyzerNotSetUp);
                    }
                    await DjTransitionService.setEnabled(enabled);
                    if (mounted) setState(() => _djTransitions = enabled);
                  },
                ),
                Text(context.l10n.crossfadeDjTransitionsNote, style: textTheme.bodySmall),
                const SizedBox(height: 24),
              ],
            ),
    );
  }
}
