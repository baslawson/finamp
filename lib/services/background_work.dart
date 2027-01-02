import 'dart:async';
import 'dart:io';

import 'package:finamp/components/global_snackbar.dart';
import 'package:finamp/l10n/app_localizations.dart';
import 'package:finamp/services/app_opened.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:logging/logging.dart';

/// Something the user started, that goes on when they leave the app. [progress] is 0 to 1, or null when unknown.
class BackgroundTask {
  BackgroundTask._(this._title);

  final String Function(AppLocalizations l10n) _title;
  double? _progress;

  set progress(double? value) {
    final before = _percent;
    _progress = value;
    if (_percent != before) BackgroundWork._show();
  }

  int get _percent => _progress == null ? -1 : (_progress! * 100).clamp(0, 100).floor();
}

/// Finishes what the user started after they leave the app. Android takes an app's network away 5 seconds after it
/// leaves the screen, unless it shows a notification that it's still at work. That shows only while the app is away.
class BackgroundWork {
  BackgroundWork._();

  static const _channel = MethodChannel("com.unicornsonlsd.finamp/background_work");
  static final _logger = Logger("BackgroundWork");

  @visibleForTesting
  static bool android = Platform.isAndroid;

  static final _tasks = <BackgroundTask>[];
  static AppLifecycleListener? _listener;
  static bool _away = false, _showing = false;

  /// Android said no, or ended it. It only allows a start as the app leaves the screen, so not before the next time.
  static bool _refused = false;

  /// Whether the app is off the screen.
  static bool get away => _away;

  /// Runs [work], and keeps the app connected for it when it's left meanwhile.
  static Future<T> run<T>(
    String Function(AppLocalizations l10n) title,
    Future<T> Function(BackgroundTask task) work,
  ) async {
    _listen();
    final task = BackgroundTask._(title);
    _tasks.add(task);
    _show();
    try {
      return await work(task);
    } finally {
      _tasks.remove(task);
      _show();
    }
  }

  static void _listen() {
    if (_listener != null) return;
    final state = WidgetsBinding.instance.lifecycleState;
    _away = state != null && !isAppOnScreen(state);
    _listener = AppLifecycleListener(
      onStateChange: (state) {
        final away = !isAppOnScreen(state);
        if (away == _away) return;
        _away = away;
        _refused = false;
        _show();
      },
    );
  }

  /// Shows or takes away the notification, as it should be now.
  static void _show() {
    if (!android) return;
    final task = _tasks.lastOrNull;
    if (!_away || task == null) {
      if (_showing) unawaited(_call("stop"));
      _showing = false;
      return;
    }
    if (_refused) return;
    _showing = true;
    unawaited(_call("show", {"title": task._title(GlobalSnackbar.requireL10n), "progress": task._percent}));
  }

  static Future<void> _call(String method, [Map<String, Object?>? arguments]) async {
    try {
      if (await _channel.invokeMethod<bool>(method, arguments) == false) {
        _refused = true;
        _logger.info("Android didn't allow going on in the background");
      }
    } catch (e) {
      _logger.info("Couldn't go on in the background: $e");
    }
  }

  @visibleForTesting
  static void reset() {
    _listener?.dispose();
    _listener = null;
    _tasks.clear();
    _away = _showing = _refused = false;
  }
}
