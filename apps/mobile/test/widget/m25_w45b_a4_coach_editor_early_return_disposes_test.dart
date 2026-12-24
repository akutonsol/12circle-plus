import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/exercise_database/presentation/widgets/coach_focus_section.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/row_checking_postgrest.dart';

// Mission 25 · W45b · A4 (REVIEW_W4 F4; the I4A-10 residual): the coaching
// editor (Coach Focus, `_openEditor`) creates its four TextEditingControllers
// (focus, note, video, cue-pack name) before the packs are read. When the
// section had gone (or the coach changed) by the time the packs answered, it
// returned before the sheet was shown and the four were never disposed (W4
// gave them to the sheet's subtree, which on that path is never built).
//
// Now they are disposed on that path too. Observable through Flutter's own
// memory-allocation events (every ChangeNotifier reports its creation and its
// disposal in debug builds, which is what leak_tracker listens to). Nothing
// visible changes.
//
// MOCKED: a signed-in Supabase (support/row_checking_postgrest.dart); the
// packs read is held until the test lets it answer.
// HOW TO SEE IT FAIL: coach_focus_section.dart from
// cplus-run/mission25/impl/W45b/before/ (logs/A4_before.log).

const _uid = '00000000-0000-4000-8000-0000000a4a04';

/// RowCheckingPostgrest whose packs read waits for [packs] (when set).
class _Server extends RowCheckingPostgrest {
  _Server() : super(_uid);

  Completer<void>? packs;
  var packsAsked = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.method == 'GET' &&
        request.url.path.endsWith('/coach_coaching_packs')) {
      packsAsked++;
      if (packs != null) await packs!.future;
    }
    return super.send(request);
  }
}

void main() {
  final server = _Server();
  final reported = <AppFailure>[];

  /// The TextEditingControllers created, and those disposed, while recorded.
  final created = <TextEditingController>{};
  final disposed = <TextEditingController>{};
  void onEvent(ObjectEvent e) {
    final o = e.object;
    if (o is! TextEditingController) return;
    if (e is ObjectCreated) created.add(o);
    if (e is ObjectDisposed) disposed.add(o);
  }

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(server);
  });

  setUp(() {
    server
      ..reset()
      ..packs = null
      ..packsAsked = 0;
    reported.clear();
    setFailureSink(reported.add);
    created.clear();
    disposed.clear();
  });
  tearDown(() {
    resetFailureSink();
    FlutterMemoryAllocations.instance.removeListener(onEvent);
  });

  /// The section, showing the coach's own overlay (so it offers Edit).
  Future<void> show(WidgetTester t) async {
    server.reads['coach_exercise_media'] = {
      'coach_id': _uid,
      'exercise_id': 'ex-1',
      'focus': ['Brace hard'],
      'note': 'Slow down',
    };
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1200, 2600);
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider
            .overrideWithValue(Supabase.instance.client.auth.currentUser),
        currentUserProfileProvider
            .overrideWith((ref) async => {'id': _uid, 'role': 'coach'}),
      ],
      child: const MaterialApp(
          home: Scaffold(
              body: SingleChildScrollView(
                  child: CoachFocusSection(exerciseId: 'ex-1')))),
    ));
    await t.pumpAndSettle();
    expect(find.text('Edit'), findsOneWidget, reason: 'premise: Edit offered');
  }

  testWidgets(
      'the section is gone when the packs answer: the editor\'s four '
      'controllers are disposed, nothing is shown', (t) async {
    expect(kFlutterMemoryAllocationsEnabled, isTrue,
        reason: 'premise: debug builds report ChangeNotifier lifetimes');
    await show(t);
    server.packs = Completer<void>();
    FlutterMemoryAllocations.instance.addListener(onEvent);
    await t.tap(find.text('Edit'));
    await t.pump();
    expect(server.packsAsked, 1, reason: 'premise: the packs are being read');
    expect(created, hasLength(3),
        reason: 'premise: focus, note and video made before the packs read');
    await t.pumpWidget(const SizedBox()); // the section goes
    server.packs!.complete();
    await t.pump();
    await t.pump(const Duration(milliseconds: 50));
    expect(find.text('Coach this exercise'), findsNothing,
        reason: 'premise: the sheet is not shown');
    expect(created, hasLength(4), reason: 'premise: and the pack name');
    expect(created.difference(disposed), isEmpty,
        reason: 'THE defect: on this early return the editor\'s controllers '
            'were never disposed (${created.difference(disposed).length} '
            'left)');
    expect(reported, isEmpty);
  });

  testWidgets(
      'control: the packs answer while the section is shown: the sheet '
      'opens with its controllers alive', (t) async {
    await show(t);
    FlutterMemoryAllocations.instance.addListener(onEvent);
    await t.tap(find.text('Edit'));
    await t.pumpAndSettle();
    expect(find.text('Coach this exercise'), findsOneWidget);
    final fields = [
      for (final w in t.widgetList<TextField>(find.descendant(
          of: find.byType(BottomSheet), matching: find.byType(TextField))))
        w.controller!
    ];
    expect(fields, hasLength(3), reason: 'premise: focus, note, video');
    expect(fields.where(disposed.contains), isEmpty,
        reason: 'in use: not disposed');
    expect(fields.first.text, 'Brace hard');
  });
}
