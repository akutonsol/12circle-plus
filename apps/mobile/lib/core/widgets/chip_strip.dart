import 'dart:math' as math;

import 'package:flutter/widgets.dart';

/// Mission 17 · UX-48 · the size of one line of chip text, measured.
///
/// A strip of chips is a horizontal list, and a horizontal list needs a fixed
/// height. Written as a constant (34, 36, 40) it is right at normal text and,
/// from about 1.3x–2x, cuts each chip's words off at the bottom: the chip is
/// held to the strip's height and its text is clipped. Flutter reports no
/// overflow for it, so nothing said so.
///
/// This lays out one line of [text] in [style], merged with the default text
/// style of [context] and at its text scale — what a `Text(text, style:)`
/// placed there draws. [context] must be where the text is drawn (under the
/// screen's Scaffold), not the screen's own `build` context: see [ChipStrip].
Size textLineSize(BuildContext context, String text, TextStyle style) {
  final inherited = DefaultTextStyle.of(context);
  final painter = TextPainter(
    text: TextSpan(text: text, style: inherited.style.merge(style)),
    textScaler: MediaQuery.textScalerOf(context),
    textDirection: Directionality.maybeOf(context) ?? TextDirection.ltr,
    textHeightBehavior: inherited.textHeightBehavior,
    maxLines: 1,
  )..layout();
  final size = painter.size;
  painter.dispose();
  return size;
}

/// The height of a strip of one-line chips whose text is in [style]: [base]
/// while that fits, otherwise a line of the text plus [padding] (the chip's
/// vertical padding, border and margin, top and bottom together). At normal
/// text every strip keeps its height.
double chipStripHeight(
  BuildContext context, {
  required double base,
  required TextStyle style,
  required double padding,
}) =>
    math.max(base, textLineSize(context, 'Hg', style).height + padding);

/// The side of a square badge that holds one line of [text] in [style] (a
/// step number, an initial, an emoji): [base] while that fits, otherwise the
/// line's larger dimension plus [padding]. Mission 17 · UX-50.
double textFitSide(
  BuildContext context,
  String text,
  TextStyle style, {
  required double base,
  required double padding,
}) {
  final line = textLineSize(context, text, style);
  return math.max(base, math.max(line.width, line.height) + padding);
}

/// A square badge [textFitSide] on a side, its [text] centred: a fixed
/// 24–52 dp badge cut its number or letter off from about 2x.
class TextFitSquare extends StatelessWidget {
  final double base;
  final double padding;
  final String text;
  final TextStyle style;
  final Decoration? decoration;

  const TextFitSquare({
    super.key,
    required this.base,
    required this.padding,
    required this.text,
    required this.style,
    this.decoration,
  });

  @override
  Widget build(BuildContext context) {
    final side =
        textFitSide(context, text, style, base: base, padding: padding);
    return Container(
      width: side,
      height: side,
      decoration: decoration,
      alignment: Alignment.center,
      child: Text(text, style: style),
    );
  }
}

/// A strip of one-line chips, [chipStripHeight] tall.
///
/// Measured from this widget's own place in the tree: a screen's `build`
/// context sits above the screen's own Scaffold, so the text style found from
/// there is not the one its chips are drawn in (it lacks Material's line
/// height).
class ChipStrip extends StatelessWidget {
  final double base;
  final TextStyle style;
  final double padding;
  final Widget child;

  const ChipStrip({
    super.key,
    required this.base,
    required this.style,
    required this.padding,
    required this.child,
  });

  @override
  Widget build(BuildContext context) => SizedBox(
        height: chipStripHeight(context,
            base: base, style: style, padding: padding),
        child: child,
      );
}
