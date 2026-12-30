import 'dart:convert';
import 'dart:io';

import 'package:logging/logging.dart';

/// Files the app keeps things in that can't be made again. Android can end the app at any moment, also halfway through
/// writing one.
class SafeFile {
  SafeFile._();

  static final _logger = Logger("SafeFile");

  /// Replaces [file] with one holding [text]. Until that's complete, the old one stays. One at a time for each file.
  static Future<void> write(File file, String text) async {
    final part = File("${file.path}.part");
    await part.writeAsString(text, flush: true);
    await part.rename(file.path);
  }

  /// What [parse] makes of the JSON in [file], or null if there's none. When it can't be understood, it's moved aside,
  /// so that saving doesn't overwrite what may still be rescued. Throws when the file can't be reached at all: it may
  /// be fine, so nothing may be saved over it.
  static Future<T?> readJson<T extends Object>(File file, T Function(dynamic json) parse) async {
    if (!await file.exists()) return null;
    // Not readAsString: its error for text cut off within a letter is the same as for a file that can't be reached.
    final bytes = await file.readAsBytes();
    try {
      return parse(jsonDecode(utf8.decode(bytes)));
    } catch (e) {
      // Earlier ones stay too.
      var name = "${file.path}.unreadable";
      for (var i = 2; await File(name).exists(); i++) {
        name = "${file.path}.unreadable$i";
      }
      final aside = await file.rename(name);
      _logger.warning("Couldn't understand a saved file, it's now ${aside.uri.pathSegments.last}: ${e.runtimeType}");
      return null;
    }
  }
}
