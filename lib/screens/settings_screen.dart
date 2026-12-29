import 'package:finamp/components/SettingsScreen/app_places.dart';
import 'package:finamp/components/SettingsScreen/settings_places.dart';
import 'package:finamp/components/finamp_app_bar_back_button.dart';
import 'package:finamp/components/finamp_icon.dart';
import 'package:finamp/l10n/app_localizations.dart';
import 'package:finamp/menus/side_menu_places.dart';
import 'package:finamp/services/finamp_settings_helper.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});

  static const routeName = "/settings";

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  static const repoLink = "https://github.com/finamp-app/finamp";
  static const releaseNotesLink = "https://github.com/finamp-app/finamp/releases";
  static const translationsLink = "https://hosted.weblate.org/projects/finamp";

  final _search = TextEditingController();

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Scaffold(
      appBar: AppBar(
        title: Text(AppLocalizations.of(context)!.settings),
        leading: FinampAppBarBackButton(),
        actions: [
          FinampSettingsHelper.makeSettingsResetButtonWithDialog(
            context,
            FinampSettingsHelper.resetAllSettings,
            isGlobal: true,
          ),
          Semantics.fromProperties(
            properties: SemanticsProperties(label: AppLocalizations.of(context)!.about, button: true),
            excludeSemantics: true,
            container: true,
            child: IconButton(
              icon: const Icon(Icons.info),
              onPressed: () async {
                final localizations = AppLocalizations.of(context)!;
                final applicationLegalese = AppLocalizations.of(context)!.applicationLegalese(repoLink);
                PackageInfo packageInfo = await PackageInfo.fromPlatform();
                if (!context.mounted) return;

                ThemeData theme = Theme.of(context);
                const linkStyle = TextStyle(color: Colors.blue, decoration: TextDecoration.underline);

                showAboutDialog(
                  context: context,
                  applicationName: packageInfo.appName,
                  applicationVersion: packageInfo.version,
                  applicationIcon: Padding(padding: const EdgeInsets.only(top: 8.0), child: FinampIcon(56, 56)),
                  applicationLegalese: applicationLegalese,
                  children: [
                    const SizedBox(height: 20),
                    RichText(
                      textAlign: TextAlign.center,
                      text: TextSpan(
                        style: TextStyle(color: theme.textTheme.bodyMedium!.color),
                        children: [
                          TextSpan(
                            text: localizations.finampTagline,
                            style: const TextStyle(fontStyle: FontStyle.italic, fontWeight: FontWeight.w500),
                          ),
                          const TextSpan(text: '\n\n'),
                          TextSpan(text: localizations.aboutContributionPrompt),
                          const TextSpan(text: '\n\n'),
                          TextSpan(text: '${localizations.aboutContributionLink}\n'),
                          TextSpan(
                            text: repoLink,
                            style: linkStyle,
                            recognizer: TapGestureRecognizer()
                              ..onTap = () async {
                                await launchUrl(Uri.parse(repoLink));
                              },
                          ),
                          const TextSpan(text: '\n\n'),
                          TextSpan(text: '${localizations.aboutTranslations}\n'),
                          TextSpan(
                            text: translationsLink,
                            style: linkStyle,
                            recognizer: TapGestureRecognizer()
                              ..onTap = () async {
                                await launchUrl(Uri.parse(translationsLink));
                              },
                          ),
                          const TextSpan(text: '\n\n'),
                          TextSpan(text: '${localizations.aboutReleaseNotes}\n'),
                          TextSpan(
                            text: releaseNotesLink,
                            style: linkStyle,
                            recognizer: TapGestureRecognizer()
                              ..onTap = () async {
                                await launchUrl(Uri.parse(releaseNotesLink));
                              },
                          ),
                          const TextSpan(text: '\n\n\n'),
                          TextSpan(
                            text: localizations.aboutThanks,
                            style: const TextStyle(fontWeight: FontWeight.w600),
                          ),
                        ],
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: TextField(
              controller: _search,
              autocorrect: false,
              textInputAction: TextInputAction.search,
              onChanged: (_) => setState(() {}),
              // Lets go of the field for good: otherwise the keyboard comes back on returning from a page.
              onTapOutside: (_) => FocusManager.instance.primaryFocus?.unfocus(),
              decoration: InputDecoration(
                hintText: l10n.settingsSearchHint,
                prefixIcon: const Icon(Icons.search),
                suffixIcon: _search.text.isEmpty
                    ? null
                    : IconButton(
                        tooltip: l10n.clear,
                        icon: const Icon(Icons.clear),
                        onPressed: () => setState(_search.clear),
                      ),
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(28)),
                isDense: true,
              ),
            ),
          ),
          Expanded(child: _search.text.trim().isEmpty ? _groups(l10n) : _found(l10n, _search.text.trim())),
        ],
      ),
    );
  }

  static Widget _row(BuildContext context, AppPlace place) =>
      place.tile ??
      ListTile(
        leading: Icon(place.icon),
        title: Text(place.title),
        subtitle: place.summary == null ? null : Text(place.summary!),
        onTap: () => place.open(context),
      );

  Widget _groups(AppLocalizations l10n) => ListView(
    key: const PageStorageKey("settings-groups"),
    padding: const EdgeInsets.only(bottom: 200.0),
    children: [
      for (final group in settingsGroups(l10n)) ...[
        if (group.title != null) PlaceGroupHeading(group.title!),
        for (final place in group.places) _row(context, place),
      ],
    ],
  );

  /// What the search finds, in Settings first and then among the features in the side menu.
  Widget _found(AppLocalizations l10n, String query) {
    final hits = [
      ...searchPlaces(settingsGroups(l10n), query, within: l10n.settings),
      ...searchPlaces(sideMenuGroups(l10n), query, path: [l10n.sideMenu]),
    ];
    if (hits.isEmpty) {
      return Padding(
        padding: const EdgeInsets.all(32),
        child: Text(l10n.settingsSearchNone(query), textAlign: TextAlign.center),
      );
    }
    return ListView(
      // Each search starts at the top.
      key: ValueKey(query),
      padding: const EdgeInsets.only(bottom: 200.0),
      children: [
        for (final hit in hits)
          if (hit.option == null && hit.place.tile != null)
            hit.place.tile!
          else
            ListTile(
              leading: Icon(hit.place.icon),
              title: Text(hit.name),
              subtitle: hit.path.isEmpty ? null : Text(hit.path.join(" › ")),
              onTap: () {
                // A screen reader opens it without touching the screen.
                FocusManager.instance.primaryFocus?.unfocus();
                hit.place.open(context);
              },
            ),
      ],
    );
  }
}
