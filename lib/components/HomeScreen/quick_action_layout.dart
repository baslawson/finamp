import 'dart:math';

/// Room on each side of Home's quick actions; centres them when the screen is wider than [maxWidth]. Should be enough
/// to clear the scrollbar.
double quickActionsHorizontalPadding({required double usableWidth, required double maxWidth}) =>
    max(0, (usableWidth - maxWidth) / 2) + 14.0;

/// The width of the quick action at [index] of [count], and whether it's in the tall (vertical) style. Rows are always
/// filled completely: three tall buttons, two wide ones, or one over the full width.
({double width, bool vertical}) quickActionLayout({
  required double usableWidth,
  required double maxWidth,
  required int count,
  required int index,
}) {
  final padding = quickActionsHorizontalPadding(usableWidth: usableWidth, maxWidth: maxWidth);
  final rowWidth = min(usableWidth - 2 * padding, maxWidth);
  final left = count - index;
  final (width, vertical) = switch (count) {
    1 => (rowWidth, false),
    _ when count % 3 == 0 => (rowWidth / 3 - 10, true),
    4 => (rowWidth / 2 - 8, false),
    _ when (count % 3 == 1 && left <= 4) || (count % 3 == 2 && left < 3) => (rowWidth / 2 - 8, false),
    _ => (rowWidth / 3 - 10, true),
  };
  // Without a screen yet, as when a car starts Finamp+ in the background, there's no room at all.
  return (width: max(0, width), vertical: vertical);
}
