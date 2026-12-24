import 'dart:async';

import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_provider.dart';
import 'package:circle_fitness/features/messaging/domain/messaging_provider.dart';
import 'package:circle_fitness/features/messaging/presentation/messaging_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show User;

// M15 · the inbox claimed everyone was online.
//
// Every conversation row drew a green dot on the avatar — the "online" badge —
// on every conversation, always. Nothing in this repository tracks presence
// (no `is_online`, no `last_seen`, no realtime channel for it); the same claim
// was already taken out of the chat header (F-28, `chatSubtitle`). A client
// could message their coach at midnight believing they were there. The dot is
// gone; the row says only what is known.
//
// HOW TO SEE IT FAIL: copy the pre-M15 messaging_screen.dart in — both
// presence assertions find the dot.

const _presenceGreen = Color(0xFF22C55E);

Color? _fill(Widget w) {
  final Decoration? d = switch (w) {
    Container(:final decoration) => decoration,
    DecoratedBox(:final decoration) => decoration,
    _ => null,
  };
  return d is BoxDecoration ? d.color : null;
}

void main() {
  Widget harness(List<Map<String, dynamic>> convs) => ProviderScope(
        overrides: [
          currentUserProvider.overrideWithValue(_me),
          conversationsProvider.overrideWith((ref) async => convs),
          myCoachesProvider.overrideWith((ref) async => [
                {'id': 'c1'}
              ]),
          currentUserProfileProvider
              .overrideWith((ref) => Completer<Map<String, dynamic>?>().future),
        ],
        child: const MaterialApp(home: MessagingScreen()),
      );

  Finder tileOf(String name) => find
      .ancestor(of: find.text(name), matching: find.byType(GestureDetector))
      .first;

  testWidgets('a conversation row draws no presence dot', (t) async {
    await t.pumpWidget(harness([
      {
        'id': 'conv-1',
        'participant': {
          'first_name': 'Nadia',
          'last_name': 'Rahman',
          'role': 'coach'
        },
        'last_message': 'See you Thursday',
      }
    ]));
    await t.pump();

    // Positive control: the row and its avatar are drawn.
    final tile = tileOf('Nadia Rahman');
    expect(tile, findsOneWidget);
    expect(find.descendant(of: tile, matching: find.text('N')), findsOneWidget,
        reason: 'the avatar initial is still there');
    expect(find.descendant(of: tile, matching: find.text('See you Thursday')),
        findsOneWidget);

    // THE defect: a green dot on the avatar claimed the coach was online.
    expect(
        find.descendant(
            of: tile,
            matching: find.byWidgetPredicate((w) => _fill(w) == _presenceGreen)),
        findsNothing,
        reason: 'nothing tracks presence: no "online" dot');
    // Nor any other small circle laid over the avatar, whatever its colour.
    expect(
        find.descendant(
            of: tile,
            matching: find.byWidgetPredicate((w) =>
                w is Container &&
                w.decoration is BoxDecoration &&
                (w.decoration as BoxDecoration).shape == BoxShape.circle &&
                (w.constraints?.maxWidth ?? double.infinity) < 20)),
        findsNothing,
        reason: 'no presence badge of any colour');
  });

  testWidgets('nowhere on the inbox: several rows, no green presence fill',
      (t) async {
    await t.pumpWidget(harness([
      for (final (i, n) in ['Ada', 'Ben', 'Cleo'].indexed)
        {
          'id': 'conv-$i',
          'participant': {'first_name': n, 'last_name': 'X', 'role': 'client'},
          'last_message': 'hello $n',
        }
    ]));
    await t.pump();

    expect(find.text('Ada X'), findsOneWidget);
    expect(find.text('Cleo X'), findsOneWidget);
    expect(find.byWidgetPredicate((w) => _fill(w) == _presenceGreen),
        findsNothing);
  });
}

final _me = User(
  id: 'u1',
  appMetadata: const {},
  userMetadata: const {},
  aud: 'authenticated',
  createdAt: '2026-11-01T00:00:00Z',
);
