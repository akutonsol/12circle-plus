import 'package:flutter/widgets.dart';

/// The width [text] takes on one line in [style] — merged, as a `Text` merges
/// it, over the ambient [DefaultTextStyle] — at the text size the member has
/// set (MediaQuery's text scaler).
///
/// Mission 17: a row decides from this whether an item still fits beside its
/// neighbour or goes under it, instead of overflowing at large text. (Several
/// screens fixed earlier keep a private copy of this; see the M17 report.)
///
/// Mission 18 · L-2: and in bold when the platform's Bold Text setting is on,
/// as `Text` draws it then (`MediaQuery.boldTextOf`); it was measured at the
/// regular weight, a narrower line than the one drawn.
double lineWidth(BuildContext context, String text, TextStyle style) {
  var drawn = DefaultTextStyle.of(context).style.merge(style);
  if (MediaQuery.boldTextOf(context)) {
    drawn = drawn.merge(const TextStyle(fontWeight: FontWeight.bold));
  }
  final p = TextPainter(
    text: TextSpan(text: text, style: drawn),
    textDirection: TextDirection.ltr,
    textScaler: MediaQuery.textScalerOf(context),
    maxLines: 1,
  )..layout();
  final w = p.width;
  p.dispose();
  return w;
}
