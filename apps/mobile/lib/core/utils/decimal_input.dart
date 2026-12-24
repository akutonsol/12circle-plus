import 'package:flutter/services.dart';

/// Number entry for measured values (a set's load, RPE and reps).
///
/// Failures this exists to stop:
///  * `TextInputType.number` on iOS has no decimal key, so 62.5 kg cannot be
///    typed at all;
///  * a comma decimal ("62,5", what a European keyboard produces) made
///    `double.tryParse` return null, and the caller then fell back to the
///    prescribed value: the member saw their number accepted and a different
///    one was logged;
///  * (source review, 2026-12-06) input formatters that refused a keystroke by
///    keeping the previous text, so the NEXT keystrokes built a different valid
///    number: "1,200" became "1,20" (1.2), "1.2" reps became 12, "-62" and
///    "6a2" became 62.
///
/// So nothing here rewrites input. A field holds exactly what was typed or
/// pasted; these functions only read it, and refuse (null) anything that is
/// not a plain number, for the caller to flag and not save.
///
/// A comma is read as the decimal separator only where it cannot be a
/// thousands separator: one comma, no point, and at most two digits after it.
/// "1,200" is refused rather than guessed, never read as 1.2.
///
/// An unfinished decimal ("1," or "1.") is not a number yet: it is refused
/// rather than read as 1, so a member who pauses after the separator does not
/// have 1 saved as their draft (owner instruction, 2026-12-06).

/// The keyboard for decimal fields: digits plus a decimal key on every
/// platform.
const TextInputType decimalKeyboard =
    TextInputType.numberWithOptions(decimal: true);

/// The value typed, or null when [text] is empty, is an unfinished decimal
/// (ends with the separator), or is not a plain non-negative decimal of at most
/// [maxWhole] whole digits and [maxDecimals] decimals. Too many digits are
/// refused, never truncated.
double? parseDecimalInput(String text, {int maxWhole = 4, int maxDecimals = 2}) {
  var t = text.trim();
  if (t.isEmpty) return null;
  final commas = ','.allMatches(t).length;
  if (commas > 0) {
    if (commas > 1 || t.contains('.')) return null;
    final after = t.substring(t.indexOf(',') + 1);
    if (after.length > 2) return null;
    t = t.replaceFirst(',', '.');
  }
  final shape = maxDecimals > 0
      ? RegExp('^\\d{0,$maxWhole}(\\.\\d{0,$maxDecimals})?\$')
      : RegExp('^\\d{0,$maxWhole}\$');
  if (!shape.hasMatch(t) || t.endsWith('.')) return null;
  final v = double.tryParse(t);
  if (v == null || v.isNaN || v.isInfinite || v < 0) return null;
  return v;
}

/// The whole number typed, or null when [text] is empty or is anything but
/// up to [maxDigits] digits: "1.2" is refused, never read as 12; "-8" is
/// refused, never read as 8.
int? parseWholeNumberInput(String text, {int maxDigits = 3}) {
  final t = text.trim();
  if (!RegExp('^\\d{1,$maxDigits}\$').hasMatch(t)) return null;
  return int.parse(t);
}

/// Why [text] cannot be logged as [what] ("weight", "reps", "RPE"), quoting it
/// exactly; null when it is empty (the caller decides what empty means) or
/// readable.
///
/// The message names the actual problem (mission 16): "1000" where three
/// digits are allowed is too large, not "not a whole number"; "-5" cannot be
/// negative, which no separator hint explains. What is accepted is decided by
/// [parseWholeNumberInput] and [parseDecimalInput] alone, unchanged.
String? numberInputProblem(String text, {
  required String what,
  bool whole = false,
  int maxWhole = 4,
  int maxDecimals = 2,
}) {
  final t = text.trim();
  if (t.isEmpty) return null;
  final readable = whole
      ? parseWholeNumberInput(t, maxDigits: maxWhole) != null
      : parseDecimalInput(t, maxWhole: maxWhole, maxDecimals: maxDecimals) != null;
  if (readable) return null;
  final check = 'Check the $what: "$t"';
  // A number with a minus sign. When the sign is the only thing wrong, say
  // so; otherwise the number itself is described below (sign aside), and the
  // sign after it: "-1000" (3 digits allowed) is told both at once, not
  // "too many digits" and then, for "-100", "cannot be negative"
  // (Mission 17 · M17-006).
  final unsigned = RegExp(r'^-\s*(\d+([.,]\d+)?)$').firstMatch(t)?.group(1);
  if (unsigned != null) {
    final rest = whole
        ? parseWholeNumberInput(unsigned, maxDigits: maxWhole)
        : parseDecimalInput(unsigned, maxWhole: maxWhole, maxDecimals: maxDecimals);
    if (rest != null) return '$check cannot be negative.';
  }
  final n = unsigned ?? t;
  final problem = _numberProblem(n, check,
      whole: whole, maxWhole: maxWhole, maxDecimals: maxDecimals);
  return unsigned == null ? problem : '$problem It also cannot be negative.';
}

/// What is wrong with [n] (a number without a sign), as a sentence after
/// [check].
String _numberProblem(String n, String check, {
  required bool whole,
  required int maxWhole,
  required int maxDecimals,
}) {
  if (whole) {
    if (RegExp(r'^\d+$').hasMatch(n)) {
      return '$check has too many digits: use at most $maxWhole.';
    }
    return '$check is not a whole number.';
  }
  // A plain decimal ("12345", "62.555", "7,25"): too many digits on one side
  // of the separator. A comma followed by three or more digits ("1,200") may
  // be a thousands separator and keeps the separator hint below.
  final plain = RegExp(r'^(\d+)(?:([.,])(\d+))?$').firstMatch(n);
  if (plain != null && !(plain.group(2) == ',' && plain.group(3)!.length > 2)) {
    if (plain.group(1)!.length > maxWhole) {
      return '$check has too many digits: use at most $maxWhole before the '
          'decimal point.';
    }
    final decimals = plain.group(3)?.length ?? 0;
    if (decimals > maxDecimals) {
      return maxDecimals == 0
          ? '$check is not a whole number.'
          : '$check has too many decimals: use at most $maxDecimals '
              '${maxDecimals == 1 ? 'decimal' : 'decimals'}.';
    }
  }
  return '$check is not a number that can be logged. '
      'Use a point or a comma for decimals (62.5 or 62,5).';
}

// ── Prices (Mission 17 · MNY-1) ────────────────────────────────────────────
//
// A price typed into a coach's package, monthly price or class, or a vendor's
// event, was read with `double.tryParse`: "49,99", "$49" and "abc" came back
// null and were saved as 0 (a session tier at 0 is DELETED) or as no price (a
// paid class became free); "-5" was saved as -5; the vendor's own comma rule
// read "1,200" as 1.2. And a stored price was put back in its field rounded to
// whole dollars, so opening a $49.99 package and saving it wrote $50.

/// The most whole digits a typed price may have. A bound against a slip of
/// the keyboard only: the price columns are unbounded `numeric`.
const int priceMaxWhole = 9;

/// The price typed, read as every measured value is ([parseDecimalInput]):
/// a point or a comma for the cents, at most two decimals; null when it is
/// empty or not a plain non-negative price.
double? parsePriceInput(String text) =>
    parseDecimalInput(text, maxWhole: priceMaxWhole);

/// Why [text] cannot be read as a price, in [numberInputProblem]'s words; null
/// when it is empty (the caller decides what empty means) or readable.
String? priceInputProblem(String text, {String what = 'price'}) =>
    numberInputProblem(text, what: what, maxWhole: priceMaxWhole);

/// A stored price as its field shows it: whole dollars as "49", anything else
/// with its cents, "49.99". Saved unchanged, it is the same price.
/// M17 · MNY-2: a price as it is shown — whole dollars as "$249", anything
/// else to the cent ("$49.99", "$24.50"). `toStringAsFixed(0)` showed a
/// $49.99 package as "$50" and a $24.50 session as "$25".
String dollarText(num price) => '\$${priceFieldText(price)}';

String priceFieldText(num price) => price == price.roundToDouble()
    ? price.toStringAsFixed(0)
    : price.toStringAsFixed(2);

/// A stored measurement as its field shows it (Mission 17 · RM-4): to the two
/// decimals [parseDecimalInput] reads, with trailing zeros dropped down to
/// [minDecimals] — 172.5 as "172.5", 72.25 as "72.25", 180 as "180", and 78
/// as "78.0" with `minDecimals: 1`. Saved unchanged it is the stored value (one
/// stored with more decimals, as "72.5747", is shown and saved to two: the
/// field reads no more, and showing all four would make the form unsavable).
String decimalFieldText(num value, {int minDecimals = 0, int maxDecimals = 2}) {
  var s = value.toStringAsFixed(maxDecimals);
  if (!s.contains('.')) return s;
  while (s.endsWith('0') && s.length - s.indexOf('.') - 1 > minDecimals) {
    s = s.substring(0, s.length - 1);
  }
  return s.endsWith('.') ? s.substring(0, s.length - 1) : s;
}
