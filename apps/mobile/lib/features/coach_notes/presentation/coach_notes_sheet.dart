import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/identity/account_scope.dart' show refreshForAccount;
import '../../../core/observability/app_failure.dart';
import '../../../core/observability/network_failure.dart';
import '../../../core/theme/app_theme.dart';
import '../../dashboard/domain/still_reading.dart';
import '../data/coach_note_service.dart';
import '../domain/coach_note_provider.dart';

/// Coach: private notes about a client (Module 29). Opens a bottom sheet with
/// the existing notes and an inline composer.
/// [owner] is the coach whose page opens it (P0-FL-59f); whoever is signed in
/// now, if the page does not say.
Future<void> showCoachNotesSheet(
    BuildContext context, WidgetRef ref, String clientId, String clientName,
    {String? owner}) async {
  final opener = owner ?? signedInUid();
  if (stoppedFor(opener, 'CoachNotesSheet.open', 'open sheet')) return;
  // Read on each opening. The family outlives the sheet, so a failed read
  // would otherwise be shown again every time it is opened.
  ref.invalidate(clientNotesProvider(clientId));
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (_) => OpenedByAccount(
        owner: opener,
        child: _NotesSheet(clientId: clientId, clientName: clientName)),
  );
}

class _NotesSheet extends ConsumerStatefulWidget {
  final String clientId;
  final String clientName;
  const _NotesSheet({required this.clientId, required this.clientName});
  @override
  ConsumerState<_NotesSheet> createState() => _NotesSheetState();
}

class _NotesSheetState extends ConsumerState<_NotesSheet> {
  final _ctrl = TextEditingController();
  String _tag = 'general';
  bool _saving = false;

  /// P0-FL-59f: whose notes these are. Written and deleted as them, or not at
  /// all; the sheet closes when they leave ([OpenedByAccount]).
  final String? _owner = signedInUid();

  /// M26 · FOLLOW3 (REVIEW_FOLLOW2 F1): the notes whose delete is out, or done
  /// and still drawn until the list is read again. A second tap on one removed
  /// no row, and was said as a delete that failed.
  final _deleting = <String>{};

  /// Set while the list is read again after a failed delete: if that read fails
  /// too, the notes already drawn stay.
  bool _keepDrawn = false;

  /// M26 · FIXR5 · R3: the list held when a note was last saved, so one without
  /// that note. It is never kept drawn through a failed read, whichever of the
  /// save and a delete ends first.
  List<CoachNote>? _beforeSave;

  static const _tags = [
    ('general', '📝'),
    ('injury', '🩹'),
    ('motivation', '🔥'),
    ('adherence', '📊'),
    ('program', '🏋️'),
  ];

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  Future<void> _add() async {
    if (_ctrl.text.trim().isEmpty) return;
    setState(() => _saving = true);
    // M26 · W1 · M26-TRI-04: taken before the wait; the refresh follows the
    // account (refreshForAccount). The sheet closes at a switch, so after
    // A -> B -> A `if (mounted)` skipped it, and the notes A reopened
    // meanwhile kept the list from before the note landed.
    final container = ProviderScope.containerOf(context, listen: false);
    final service = ref.read(coachNoteServiceProvider);
    final saved = await service.addNote(widget.clientId, _ctrl.text.trim(),
        owner: _owner, tag: _tag);
    // M32 · LA-1 (M27R B4-F4 class): an answer that was lost may hide a
    // stored note: the notes are read again as after a save, so the list
    // shows what the server holds. The coach is still told it was not saved
    // (below), and a refusal the server answered reads nothing.
    final lost = !saved && isNetworkFailure(service.lastError);
    if (saved || lost) {
      // M26 · FIXR4 · R4A-5: the notes held now are the ones without this note:
      // a read that fails from here is said.
      if (mounted) {
        _beforeSave =
            container.read(clientNotesProvider(widget.clientId)).valueOrNull;
      }
      refreshForAccount(container, _owner,
          (live) => live.invalidate(clientNotesProvider(widget.clientId)));
    }
    if (!mounted) return;
    if (stoppedFor(_owner, 'CoachNotesSheet.add', 'report saved note')) {
      _ctrl.clear();
      return;
    }
    setState(() => _saving = false);
    if (!saved) {
      // Keep what the coach typed: clearing it on a failed save lost the note
      // with nothing to say it was never kept.
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not save note. Try again.')));
      return;
    }
    _ctrl.clear();
  }

  @override
  Widget build(BuildContext context) {
    final notesAsync = heldFor(
        _owner, ref.watch(clientNotesProvider(widget.clientId)));
    return Container(
      height: MediaQuery.of(context).size.height * 0.8,
      padding: EdgeInsets.only(
          left: 20,
          right: 20,
          top: 16,
          bottom: MediaQuery.of(context).viewInsets.bottom + 12),
      decoration: const BoxDecoration(
        color: AppColors.bgDarkSecondary,
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      child: Column(children: [
        Center(
          child: Container(
            width: 40, height: 4,
            decoration: BoxDecoration(
                color: AppColors.surfaceDarkElevated,
                borderRadius: BorderRadius.circular(2)),
          ),
        ),
        const SizedBox(height: 14),
        Row(children: [
          const Icon(Icons.lock_outline, color: AppColors.purple, size: 18),
          const SizedBox(width: 8),
          Expanded(
            child: Text('Private Notes · ${widget.clientName}',
                style: const TextStyle(
                    color: AppColors.white,
                    fontSize: 16,
                    fontWeight: FontWeight.bold)),
          ),
        ]),
        const SizedBox(height: 4),
        const Align(
          alignment: Alignment.centerLeft,
          child: Text('Only you can see these — never the client.',
              style: TextStyle(color: AppColors.textTertiary, fontSize: 11)),
        ),
        const SizedBox(height: 12),
        Expanded(
          child: notesAsync.when(
            skipError: _keepDrawn &&
                !identical(notesAsync.valueOrNull, _beforeSave),
            loading: () => const Center(
                child: CircularProgressIndicator(color: AppColors.purple)),
            error: (_, __) => const Center(
                child: Text('Could not load notes',
                    style: TextStyle(color: AppColors.textTertiary))),
            data: (notes) => notes.isEmpty
                ? const Center(
                    child: Text('No notes yet. Add your first below.',
                        style: TextStyle(color: AppColors.textTertiary, fontSize: 13)))
                : ListView.builder(
                    itemCount: notes.length,
                    itemBuilder: (_, i) => _NoteTile(
                        note: notes[i],
                        deleting: _deleting.contains(notes[i].id),
                        // A delete that failed escaped unhandled with nothing
                        // said (and `ref` was used after the sheet might have
                        // closed); save and read already report (#78).
                        onDelete: () async {
                          final messenger = ScaffoldMessenger.of(context);
                          // M26 · W1 · M26-TRI-04: as in `_add`.
                          final container = ProviderScope.containerOf(context,
                              listen: false);
                          if (stoppedFor(_owner, 'CoachNotesSheet.delete',
                              'delete note')) {
                            return;
                          }
                          final id = notes[i].id;
                          if (!_deleting.add(id)) return;
                          setState(() {});
                          void reread() => refreshForAccount(
                              container,
                              _owner,
                              (live) => live.invalidate(
                                  clientNotesProvider(widget.clientId)));
                          try {
                            await ref
                                .read(coachNoteServiceProvider)
                                .deleteNote(id);
                          } catch (e, st) {
                            reportError('CoachNotesSheet.delete', e, st);
                            // The read below redraws the tile as pressable.
                            _deleting.remove(id);
                            // M26 · FOLLOW3: the row may be gone all the same
                            // (deleted elsewhere, or the answer was lost): what
                            // is stored is read, not assumed.
                            _keepDrawn = true;
                            reread();
                            if (!mounted || !stillSignedIn(_owner)) return;
                            messenger.showSnackBar(const SnackBar(
                                content: Text("Couldn't delete the note — try again.")));
                            return;
                          }
                          if (stoppedFor(_owner, 'CoachNotesSheet.delete',
                              'report deleted note')) {
                            return;
                          }
                          _keepDrawn = false;
                          reread();
                        }),
                  ),
          ),
        ),
        // ── Composer ──
        Wrap(
          spacing: 6,
          children: _tags.map((tg) {
            final sel = _tag == tg.$1;
            // M26 · W1 · EA-I4-08: the tag chosen is said, not only drawn.
            return MergeSemantics(child: Semantics(
              button: true, selected: sel, inMutuallyExclusiveGroup: true,
              child: GestureDetector(
              onTap: () => setState(() => _tag = tg.$1),
              child: Container(
                margin: const EdgeInsets.only(bottom: 6),
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                decoration: BoxDecoration(
                  color: sel ? AppColors.purple : AppColors.surfaceDark,
                  borderRadius: BorderRadius.circular(16),
                ),
                child: Text('${tg.$2} ${tg.$1}',
                    style: TextStyle(
                        color: sel ? Colors.white : AppColors.textSecondary,
                        fontSize: 11)),
              ),
            )));
          }).toList(),
        ),
        Row(children: [
          Expanded(
            child: TextField(
              controller: _ctrl,
              minLines: 1,
              maxLines: 3,
              style: const TextStyle(color: AppColors.white, fontSize: 14),
              decoration: InputDecoration(
                hintText: 'Add a private note…',
                hintStyle:
                    const TextStyle(color: AppColors.textTertiary, fontSize: 13),
                filled: true,
                fillColor: AppColors.surfaceDark,
                border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(14),
                    borderSide: BorderSide.none),
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              ),
            ),
          ),
          const SizedBox(width: 8),
          // M18 · CW-4: named, as every other send control ("Send"): a bare
          // GestureDetector gave a screen reader nothing to announce or press.
          Semantics(
            button: true,
            label: 'Send',
            enabled: !_saving,
            onTap: _saving ? null : _add,
            excludeSemantics: true,
            child: GestureDetector(
              onTap: _saving ? null : _add,
              child: Container(
                width: 44, height: 44,
                decoration: const BoxDecoration(
                    color: AppColors.purple, shape: BoxShape.circle),
                child: _saving
                    ? const Padding(
                        padding: EdgeInsets.all(12),
                        child: CircularProgressIndicator(
                            strokeWidth: 2, color: Colors.white))
                    : const Icon(Icons.send, color: Colors.white, size: 20),
              ),
            ),
          ),
        ]),
      ]),
    );
  }
}

String _mdy(DateTime d) => '${d.month}/${d.day}/${d.year}';

class _NoteTile extends StatelessWidget {
  final CoachNote note;
  /// M26 · FIXR4 · R4X-3: its delete is out, or done and it is still drawn.
  final bool deleting;
  final VoidCallback onDelete;
  const _NoteTile(
      {required this.note, required this.deleting, required this.onDelete});
  @override
  Widget build(BuildContext context) => Container(
        margin: const EdgeInsets.only(bottom: 10),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: AppColors.surfaceDark,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: AppColors.surfaceDarkElevated),
        ),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(note.emoji, style: const TextStyle(fontSize: 18)),
          const SizedBox(width: 10),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(note.body,
                  style: const TextStyle(color: AppColors.white, fontSize: 13, height: 1.4)),
              const SizedBox(height: 4),
              // M18 · CW-2: the coach's own day; the parsed timestamptz is UTC.
              Text(
                  '${note.tag} · ${_mdy(note.createdAt.toLocal())}',
                  style: const TextStyle(color: AppColors.textTertiary, fontSize: 11)),
            ]),
          ),
          // M23 · C-12: named, with a 44 dp target (as the composer's Send,
          // M18 · CW-4): a bare 16 dp cross gave a screen reader nothing to
          // announce or press. The cross stays drawn where it was, top right.
          // Its own node (`container`): otherwise it merges into the note's
          // text and the whole tile reads as one "Delete note" button.
          Semantics(
            container: true,
            button: true,
            // M26 · FIXR4 · R4X-3: said to be disabled while a second press
            // does nothing (not drawn differently).
            enabled: deleting ? false : null,
            label: 'Delete note',
            onTap: deleting ? null : onDelete,
            excludeSemantics: true,
            child: GestureDetector(
              onTap: onDelete,
              behavior: HitTestBehavior.opaque,
              child: const SizedBox(
                width: 44,
                height: 44,
                child: Align(
                  alignment: Alignment.topRight,
                  child: Icon(Icons.close, color: AppColors.textTertiary, size: 16),
                ),
              ),
            ),
          ),
        ]),
      );
}
