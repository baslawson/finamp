import 'package:finamp/extensions/localizations.dart';
import 'package:finamp/services/network_status.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Why one of [parts] of a page has nothing to show. Null while one is still loading, or when they all have something.
Object? loadFailure(List<AsyncValue<Object?>> parts) {
  if (parts.any((part) => part.isLoading)) return null;
  for (final part in parts) {
    if (part.hasError && !part.hasValue) return part.error;
  }
  return null;
}

/// In the place of something that couldn't be loaded: what went wrong, and a button to try again.
class LoadFailed extends StatelessWidget {
  const LoadFailed({super.key, required this.error, required this.onRetry});

  final Object error;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(20.0),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        spacing: 12.0,
        children: [
          Text(NetworkStatus.describe(error, context.l10n), textAlign: TextAlign.center),
          FilledButton(onPressed: onRetry, child: Text(context.l10n.retry)),
        ],
      ),
    ),
  );
}
