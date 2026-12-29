import 'package:finamp/components/SettingsScreen/saves_settings.dart';
import 'package:finamp/extensions/localizations.dart';
import 'package:finamp/screens/headphone_eq_screen.dart';
import 'package:finamp/services/car_mode_service.dart';
import 'package:finamp/services/device_sound_profiles.dart';
import 'package:flutter/material.dart';

/// A saved sound for each Bluetooth device: EQ, normalization and DJ, applied while it is connected.
class SoundProfilesScreen extends StatefulWidget {
  const SoundProfilesScreen({super.key});

  static const routeName = "/settings/sound-profiles";

  @override
  State<SoundProfilesScreen> createState() => _SoundProfilesScreenState();
}

class _SoundProfilesScreenState extends State<SoundProfilesScreen> with SavesSettings {
  @override
  Future<void> load() => DeviceSoundProfiles.initialize();

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(context.l10n.soundProfiles)),
    body: !ready
        ? const Center(child: CircularProgressIndicator())
        : ListenableBuilder(
            listenable: DeviceSoundProfiles.changed,
            builder: (context, _) => ListView(
              padding: const EdgeInsets.only(bottom: 40),
              children: [
                SwitchListTile(
                  title: Text(context.l10n.listeningDeviceProfiles),
                  subtitle: Text(context.l10n.listeningDeviceDescription),
                  value: DeviceSoundProfiles.enabled,
                  onChanged: saving ? null : (v) => save(() => DeviceSoundProfiles.setEnabled(v)),
                ),
                StreamBuilder<List<String>>(
                  stream: CarModeService.connectedChanges.stream,
                  initialData: CarModeService.connectedDevices,
                  builder: (context, snapshot) {
                    final connected = snapshot.data ?? [], devices = {...connected, ...DeviceSoundProfiles.devices};
                    return Column(
                      children: [
                        if (devices.isEmpty)
                          Padding(padding: const EdgeInsets.all(16), child: Text(context.l10n.listeningConnectDevice)),
                        for (final device in devices)
                          ListTile(
                            leading: Icon(
                              device == DeviceSoundProfiles.active ? Icons.volume_up : Icons.bluetooth_audio,
                            ),
                            title: Text(device),
                            subtitle: Text(
                              device == DeviceSoundProfiles.active
                                  ? context.l10n.listeningProfileActive
                                  : DeviceSoundProfiles.devices.contains(device)
                                  ? context.l10n.listeningProfileSaved
                                  : context.l10n.listeningProfileUnsaved,
                            ),
                            trailing: Wrap(
                              children: [
                                if (connected.contains(device))
                                  IconButton(
                                    tooltip: context.l10n.listeningSaveSound,
                                    icon: const Icon(Icons.save_outlined),
                                    onPressed: saving ? null : () => save(() => DeviceSoundProfiles.saveFor(device)),
                                  ),
                                if (DeviceSoundProfiles.devices.contains(device))
                                  IconButton(
                                    tooltip: context.l10n.listeningRemove,
                                    icon: const Icon(Icons.delete_outline),
                                    onPressed: saving ? null : () => save(() => DeviceSoundProfiles.remove(device)),
                                  ),
                              ],
                            ),
                          ),
                      ],
                    );
                  },
                ),
                ListTile(
                  leading: const Icon(Icons.headphones),
                  title: Text(context.l10n.listeningFineTune),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.of(context).pushNamed(HeadphoneEqScreen.routeName),
                ),
              ],
            ),
          ),
  );
}
