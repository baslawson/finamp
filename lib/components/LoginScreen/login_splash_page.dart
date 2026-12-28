import 'package:finamp/components/Buttons/cta_huge.dart';
import 'package:finamp/components/finamp_icon.dart';
import 'package:finamp/l10n/app_localizations.dart';
import 'package:finamp/screens/backup_settings_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_tabler_icons/flutter_tabler_icons.dart';

class LoginSplashPage extends StatelessWidget {
  static const routeName = "login/splash";

  final VoidCallback onGetStartedPressed;

  const LoginSplashPage({super.key, required this.onGetStartedPressed});

  @override
  Widget build(BuildContext context) {
    final placeholder = "FINAMP_PLACEHOLDER";
    final welcomeString = AppLocalizations.of(context)!.loginFlowWelcomeHeading(placeholder).split(placeholder);
    return SingleChildScrollView(
      padding: const EdgeInsets.symmetric(horizontal: 32.0),
      child: Center(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 80.0, bottom: 40.0),
              child: Hero(tag: "finamp_logo", child: FinampIcon(150, 150)),
            ),
            RichText(
              text: TextSpan(
                style: Theme.of(context).textTheme.headlineMedium,
                children: [
                  TextSpan(text: welcomeString[0]),
                  TextSpan(
                    text: "Finamp",
                    style: Theme.of(context).textTheme.headlineMedium!.copyWith(
                      // color: Theme.of(context).colorScheme.secondary,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  TextSpan(
                    // Avoid crashing on incorrect translations without placeholder
                    text: welcomeString.length > 1 ? welcomeString[1] : "",
                  ),
                ],
              ),
            ),
            const SizedBox(height: 60),
            Text(AppLocalizations.of(context)!.loginFlowSlogan, style: Theme.of(context).textTheme.bodyLarge),
            const SizedBox(height: 80),
            CTAHuge(
              text: AppLocalizations.of(context)!.loginFlowGetStarted,
              icon: TablerIcons.music,
              onPressed: onGetStartedPressed,
            ),
            const SizedBox(height: 16),
            TextButton.icon(
              icon: const Icon(TablerIcons.database_import),
              label: Text(AppLocalizations.of(context)!.settingsBackupFromLogin),
              // The login pages have a navigator of their own, which doesn't know the app's other screens.
              onPressed: () => Navigator.of(context, rootNavigator: true).pushNamed(BackupSettingsScreen.routeName),
            ),
          ],
        ),
      ),
    );
  }
}
