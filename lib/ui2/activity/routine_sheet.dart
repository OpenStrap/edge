import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../l10n/app_localizations.dart';
import '../../l10n/display_text.dart';
import '../grammar.dart';
import '../screens/journal_compose.dart' show OsTextField;
import '../theme.dart';
import 'catalogue.dart';
import 'exercise_icon.dart';
import 'exercise_picker.dart';
import 'routines.dart';

String exerciseLabel(BuildContext c, String key) =>
    exerciseByKey(key)?.labelFor(Localizations.localeOf(c).languageCode) ?? key;

/// What a routine is called on screen: its name, or its exercises when nobody
/// gave it one.
String routineLabel(BuildContext c, Routine r) => r.name.isNotEmpty
    ? r.name
    : [for (final k in r.keys) exerciseLabel(c, k)].join(', ');

/// Edits [routine], or names it before its first save when [isNew]. [save] gets
/// the routine to keep, or one with no exercises to delete it, and says whether
/// it was stored. The sheet stays until it was, so a refused write keeps what
/// was typed, and nothing under it can be edited while a write is pending.
Future<void> showRoutineSheet(
  BuildContext c,
  Routine routine, {
  required Future<bool> Function(Routine) save,
  bool isNew = false,
}) => showModalBottomSheet<void>(
  context: c,
  isScrollControlled: true,
  // A drag closes a sheet past its PopScope.
  enableDrag: false,
  sheetAnimationStyle: sheetMotion(c),
  backgroundColor: P.of(c).card,
  shape: const RoundedRectangleBorder(
    borderRadius: BorderRadius.vertical(top: Radius.circular(R.xxl)),
  ),
  builder: (_) => _RoutineSheet(routine, isNew, save),
);

class _RoutineSheet extends StatefulWidget {
  const _RoutineSheet(this.routine, this.isNew, this.save);
  final Routine routine;
  final bool isNew;
  final Future<bool> Function(Routine) save;

  @override
  State<_RoutineSheet> createState() => _RoutineSheetState();
}

class _RoutineSheetState extends State<_RoutineSheet> {
  late final _name = TextEditingController(text: widget.routine.name);
  late final _keys = [...widget.routine.keys];

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _add() async {
    final picked = await showExercisePicker(
      context,
      mode: ExercisePickMode.add,
      selectedKeys: _keys.toSet(),
    );
    if (!mounted || picked == null || _keys.contains(picked)) return;
    setState(() => _keys.add(picked));
  }

  Future<void> _delete() async {
    final l = AppLocalizations.of(context);
    final ok = await confirmRemove(
      context,
      title: l?.activityRoutineDeleteTitle ?? 'Delete this routine?',
      body:
          l?.activityRoutineDeleteBody ?? 'The workouts you did with it stay.',
      remove: l?.strengthDelete ?? 'Delete',
    );
    if (ok && mounted) await _finish(const Routine([]));
  }

  bool _saving = false, _failed = false;

  Future<void> _finish(Routine r) async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _failed = false;
    });
    final ok = await widget.save(r);
    if (!mounted) return;
    setState(() {
      _saving = false;
      _failed = !ok;
    });
    if (ok) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final media = MediaQuery.of(c);
    return PopScope(
      canPop: !_saving,
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          S.x5,
          S.x5,
          S.x5,
          S.x5 + math.max(media.viewInsets.bottom, media.viewPadding.bottom),
        ),
        // The list is the sheet's one scroll view, so dragging an exercise to
        // the edge of a long routine scrolls it.
        child: AbsorbPointer(
          absorbing: _saving,
          child: ReorderableListView(
            header: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  widget.isNew
                      ? (l?.activityRoutineSave ?? 'Save as routine')
                      : (l?.activityRoutineEdit ?? 'Edit routine'),
                  style: F.head.copyWith(color: p.ink),
                ),
                const SizedBox(height: S.x4),
                OsTextField(
                  controller: _name,
                  label: l?.wellnessNameLabel ?? 'Name',
                  maxLength: 40,
                ),
                const SizedBox(height: S.x4),
                Text(
                  l?.activityRoutineExercisesHeader ?? 'EXERCISES',
                  style: F.over.copyWith(color: p.ink3),
                ),
              ],
            ),
            footer: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Pressable(
                  onTap: _add,
                  child: Row(
                    children: [
                      Icon(LucideIcons.plus, size: 15, color: p.on(C.purple)),
                      const SizedBox(width: S.x1),
                      Flexible(
                        child: Text(
                          l?.activityLiveAddExerciseTitle ?? 'Add exercise',
                          style: F.cap.copyWith(
                            color: p.on(C.purple),
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: S.x4),
                if (_failed) ...[
                  Semantics(
                    liveRegion: true,
                    child: Text(
                      uiText(c, 'Failed to save changes'),
                      style: F.cap.copyWith(color: p.on(C.red)),
                    ),
                  ),
                  const SizedBox(height: S.x2),
                ],
                BigButton(
                  l?.actionSave ?? 'Save',
                  color: C.purple,
                  soft: _keys.isEmpty,
                  onTap: _keys.isEmpty
                      ? null
                      : () => _finish(
                          Routine([..._keys], name: _name.text.trim()),
                        ),
                ),
                if (!widget.isNew) ...[
                  const SizedBox(height: S.x3),
                  BigButton(
                    l?.activityRoutineDelete ?? 'Delete routine',
                    icon: LucideIcons.trash2,
                    color: C.red,
                    soft: true,
                    onTap: _delete,
                  ),
                ],
              ],
            ),
            shrinkWrap: true,
            buildDefaultDragHandles: false,
            onReorder: (from, to) => setState(() {
              // `to` is the index before removal.
              _keys.insert(to > from ? to - 1 : to, _keys.removeAt(from));
            }),
            children: [
              for (final (i, k) in _keys.indexed)
                Row(
                  key: ValueKey(k),
                  children: [
                    ReorderableDragStartListener(
                      index: i,
                      child: SizedBox(
                        height: 44,
                        width: 32,
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: Icon(
                            LucideIcons.gripVertical,
                            size: 18,
                            color: p.ink3,
                          ),
                        ),
                      ),
                    ),
                    ExerciseIcon(k, color: p.on(C.purple), size: 24),
                    const SizedBox(width: S.x3),
                    Expanded(
                      child: Text(
                        exerciseLabel(c, k),
                        style: F.body.copyWith(color: p.ink),
                      ),
                    ),
                    Pressable(
                      semanticLabel:
                          l?.wellnessRemoveHabitSemantic(exerciseLabel(c, k)) ??
                          'Remove ${exerciseLabel(c, k)}',
                      onTap: () => setState(() => _keys.remove(k)),
                      child: SizedBox(
                        height: 44,
                        width: 44,
                        child: Align(
                          alignment: Alignment.centerRight,
                          child: Icon(LucideIcons.x, size: 18, color: p.ink3),
                        ),
                      ),
                    ),
                  ],
                ),
            ],
          ),
        ),
      ),
    );
  }
}
