import 'package:finamp/components/SettingsScreen/saves_settings.dart';
import 'package:finamp/extensions/localizations.dart';
import 'package:finamp/services/rolling_reserve_service.dart';
import 'package:flutter/material.dart';

/// Keeps the next few songs of the queue on this device, so a lost signal does not stop the music.
class OfflineReserveScreen extends StatefulWidget {
  const OfflineReserveScreen({super.key});

  static const routeName = "/settings/offline-reserve";

  @override
  State<OfflineReserveScreen> createState() => _OfflineReserveScreenState();
}

class _OfflineReserveScreenState extends State<OfflineReserveScreen> with SavesSettings {
  @override
  Future<void> load() => RollingReserveService.initialize();

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(context.l10n.keepSongsReady)),
    body: !ready
        ? const Center(child: CircularProgressIndicator())
        : ListenableBuilder(
            listenable: RollingReserveService.status,
            builder: (context, _) => ListView(
              padding: const EdgeInsets.only(bottom: 40),
              children: [
                SwitchListTile(
                  title: Text(context.l10n.listeningReserve),
                  subtitle: Text(context.l10n.listeningReserveDescription),
                  value: RollingReserveService.enabled,
                  onChanged: saving ? null : (v) => save(() => RollingReserveService.configure(on: v)),
                ),
                if (RollingReserveService.enabled) ...[
                  ListTile(
                    title: Text(context.l10n.listeningReserveSongs),
                    trailing: DropdownButton<int>(
                      value: RollingReserveService.count,
                      items: [
                        for (final n in RollingReserveService.counts) DropdownMenuItem(value: n, child: Text('$n')),
                      ],
                      onChanged: saving ? null : (v) => save(() => RollingReserveService.configure(songs: v)),
                    ),
                  ),
                  SwitchListTile(
                    title: Text(context.l10n.listeningWifiOnly),
                    value: RollingReserveService.wifiOnly,
                    onChanged: saving ? null : (v) => save(() => RollingReserveService.configure(wifi: v)),
                  ),
                  SwitchListTile(
                    title: Text(context.l10n.listeningReserveDj),
                    subtitle: Text(context.l10n.listeningReserveDjDescription),
                    value: RollingReserveService.includeDj,
                    onChanged: saving ? null : (v) => save(() => RollingReserveService.configure(voices: v)),
                  ),
                  ListTile(
                    leading: const Icon(Icons.offline_pin_outlined),
                    title: Text(
                      context.l10n.listeningReserveReady(
                        RollingReserveService.status.value.$1,
                        RollingReserveService.status.value.$2,
                      ),
                    ),
                    subtitle: Text(context.l10n.listeningReserveLimit),
                    trailing: RollingReserveService.status.value.$3
                        ? const SizedBox.square(dimension: 20, child: CircularProgressIndicator(strokeWidth: 2))
                        : null,
                  ),
                ],
              ],
            ),
          ),
  );
}
