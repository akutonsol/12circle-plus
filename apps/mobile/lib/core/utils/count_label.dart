/// A count and its noun, in the singular for exactly one: "1 day", "3 days".
///
/// Mission 17 · UX-24: about thirty labels said "1 days", "1 members",
/// "1 weeks ago"… The app already wrote "exercise${n == 1 ? '' : 's'}" in a
/// dozen places; this is that rule in one place. [many] defaults to [one] +
/// "s".
String countLabel(int n, String one, [String? many]) =>
    '$n ${n == 1 ? one : many ?? '${one}s'}';
