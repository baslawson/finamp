import 'package:flutter/widgets.dart';

/// Whether the app is on screen in [state], if only behind a dialog of the system's.
bool isAppOnScreen(AppLifecycleState? state) =>
    state == AppLifecycleState.resumed || state == AppLifecycleState.inactive;

/// Calls [opened] each time the app comes on screen, until the listener is disposed. Unlike
/// [AppLifecycleListener.onShow], also when its screen had been closed, as by swiping the app away while music plays, or
/// when it was started without one, as by a car.
AppLifecycleListener onAppOpened(VoidCallback opened) {
  var onScreen = isAppOnScreen(WidgetsBinding.instance.lifecycleState);
  return AppLifecycleListener(
    onStateChange: (state) {
      final was = onScreen;
      onScreen = isAppOnScreen(state);
      if (onScreen && !was) opened();
    },
  );
}
