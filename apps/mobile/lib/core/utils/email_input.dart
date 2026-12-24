/// A light, client-side check that [text] is shaped like an email address:
/// something, one '@', a domain with a dot, no spaces. Not a deliverability
/// check -- the server and the mail provider remain the authority -- only
/// enough to stop a blank or mistyped address from being written (J3: the
/// invite sheet wrote a Pending invite for any text, then blamed the
/// connection when its email could not be sent).
bool isPlausibleEmail(String text) =>
    RegExp(r'^[^\s@]+@[^\s@.]+(\.[^\s@.]+)+$').hasMatch(text.trim());
