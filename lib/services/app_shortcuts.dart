import 'dart:io';

import 'package:finamp/l10n/app_localizations.dart';
import 'package:finamp/screens/downloads_screen.dart';
import 'package:finamp/screens/library_search_screen.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:logging/logging.dart';

/// What holding the app's icon offers, on Android: links the app opens as any other.
class AppShortcuts {
  AppShortcuts._();

  static const _channel = MethodChannel("com.unicornsonlsd.finamp/home_widget");

  @visibleForTesting
  static bool android = Platform.isAndroid;

  static String? _sent;

  @visibleForTesting
  static List<Map<String, String>> list(AppLocalizations l10n) => [
    {"id": "shuffle", "label": l10n.shuffleAll, "link": "finamp://play/shuffle"},
    {"id": "rightnow", "label": l10n.rightNowAction, "link": "finamp://play/rightnow"},
    {"id": "search", "label": l10n.search, "link": "finamp://internal${LibrarySearchScreen.routeName}"},
    {"id": "downloads", "label": l10n.downloads, "link": "finamp://internal${DownloadsScreen.routeName}"},
  ];

  /// Sets them in the app's language: once, and again when that changes.
  static Future<void> update(AppLocalizations l10n) async {
    if (!android || _sent == l10n.localeName) return;
    _sent = l10n.localeName;
    try {
      await _channel.invokeMethod("shortcuts", {"shortcuts": list(l10n)});
    } catch (e) {
      Logger("AppShortcuts").info("Couldn't set the app icon's shortcuts: $e");
    }
  }
}
