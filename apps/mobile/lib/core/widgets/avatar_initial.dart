import 'package:flutter/widgets.dart';

/// The initial drawn inside a fixed-size avatar circle or tile.
///
/// Mission 17 · UX-59: Flutter's own `CircleAvatar` draws its child with no
/// text scaling (`MediaQuery.withNoTextScaling`), because the circle does not
/// grow with the text: at 2x and 3x a scaled initial runs out of it. The
/// hand-drawn avatars and initial tiles follow the same rule. The name, which
/// sits beside them, still scales.
class AvatarInitial extends StatelessWidget {
  final String text;
  final TextStyle style;
  const AvatarInitial(this.text, {super.key, required this.style});

  @override
  Widget build(BuildContext context) =>
      MediaQuery.withNoTextScaling(child: Text(text, style: style));
}
