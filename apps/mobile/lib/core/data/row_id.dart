import 'dart:math';

final Random _secure = Random.secure();

/// A new row id: a random (version 4) UUID, chosen by the app before the
/// INSERT that creates the row.
///
/// E4 (scoring integrity): an award must name the row it was earned by -- the
/// meal, the booked call -- so a server that checks the reference can find it.
/// Choosing the id here names the row without asking PostgREST to return it, so
/// the write itself (and every reader of its answer) is unchanged. The column's
/// own default is only skipped, never relied on: a collision with any existing
/// row is refused by its primary key (23505), and RLS still decides whose row
/// it may be.
String newRowId() {
  final b = List<int>.generate(16, (_) => _secure.nextInt(256));
  b[6] = (b[6] & 0x0f) | 0x40; // version 4
  b[8] = (b[8] & 0x3f) | 0x80; // RFC 4122 variant
  String hex(int from, int to) => [
        for (var i = from; i < to; i++) b[i].toRadixString(16).padLeft(2, '0')
      ].join();
  return '${hex(0, 4)}-${hex(4, 6)}-${hex(6, 8)}-${hex(8, 10)}-${hex(10, 16)}';
}
