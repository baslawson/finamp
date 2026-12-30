import 'package:finamp/components/global_snackbar.dart';
import 'package:flutter/widgets.dart';

/// For a settings page that loads what it shows first, and saves each change straight away.
mixin SavesSettings<T extends StatefulWidget> on State<T> {
  /// What the page shows has been loaded.
  bool ready = false;

  /// A change is being saved, so the page takes no other one yet.
  bool saving = false;

  /// Loads what the page shows. Reports errors itself: the page then opens with what could be loaded.
  Future<void> load();

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      await load();
    } catch (e) {
      GlobalSnackbar.error(e);
    }
    if (mounted) setState(() => ready = true);
  }

  Future<void> save(Future<void> Function() action) async {
    setState(() => saving = true);
    try {
      await action();
    } catch (e) {
      GlobalSnackbar.actionFailed(e);
    }
    if (mounted) setState(() => saving = false);
  }
}
