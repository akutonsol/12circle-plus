import 'package:flutter/widgets.dart';

/// Items spread to the two ends of a line while they fit, and wrapped onto
/// further lines when they do not — a `Row(mainAxisAlignment: spaceBetween)`
/// that cannot overflow.
///
/// Mission 17 · UX-21: a bare `Wrap(alignment: WrapAlignment.spaceBetween)`
/// is only as wide as its items unless its parent forces a width (a Column
/// that does not stretch does not), so there is no space to put between them:
/// the right-hand item sat right after the left-hand one instead of at the
/// right edge. This takes the full width it is offered. Use it where the
/// width is bounded (it is in every Column on a screen).
class SpreadWrap extends StatelessWidget {
  final List<Widget> children;
  final double spacing;
  final double runSpacing;
  final WrapCrossAlignment crossAxisAlignment;

  const SpreadWrap({
    super.key,
    required this.children,
    this.spacing = 0,
    this.runSpacing = 0,
    this.crossAxisAlignment = WrapCrossAlignment.start,
  });

  @override
  Widget build(BuildContext context) => SizedBox(
        width: double.infinity,
        child: Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: crossAxisAlignment,
          spacing: spacing,
          runSpacing: runSpacing,
          children: children,
        ),
      );
}
