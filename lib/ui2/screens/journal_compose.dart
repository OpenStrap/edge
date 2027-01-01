// Journal — the one place a day's self-report is written.
//
// Mood, water, caffeine and alcohol are NOT new concepts here: they are
// existing `journal_metric` fields (`lib/data/journal_fields.dart`), and this
// screen is their editor. A parallel "wellness log" model would have split the
// correlation engine's inputs in half for no gain.
//
// Ratings are 1–5 and doses are stepped, both straight off the field spec —
// the ceiling exists so one mis-tap cannot enter forty coffees and dominate
// every correlation that field appears in for months.

import '../../l10n/date_text.dart';
import '../../l10n/display_text.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:provider/provider.dart';

import '../../ai/briefing.dart' show BriefingStore;
import '../../ai/journal_ai.dart';
import '../../coach/coach_config.dart';
import '../../compute/profile.dart' show plausibleWeightKg;
import '../../compute/inputs/measurement_inputs.dart' show weighingChain, weighings;
import '../../data/day_label.dart';
import '../../data/db.dart';
import '../../data/journal_fields.dart';
import '../../data/local_repository.dart';
import '../../l10n/app_localizations.dart';
import '../../state/app_state.dart';
import '../../state/prefs.dart';
import '../../state/units_controller.dart';
import '../ui2.dart';
import 'coach.dart' show coachReady;
import 'detail_load.dart';
import 'home_screen.dart' show unitsOf;
import 'custom_journal_field_sheet.dart';
import 'metric_detail.dart' show detailScaffold;

class JournalCompose extends StatelessWidget {
  const JournalCompose({super.key, this.date});

  /// The day being written. Defaults to today's LOCAL label — never a UTC one.
  final String? date;

  @override
  Widget build(BuildContext context) => _JournalEditor(key: ValueKey(date), date: date);
}

class _JournalEditor extends StatefulWidget {
  const _JournalEditor({super.key, required this.date});
  final String? date;

  @override
  State<_JournalEditor> createState() => _JournalComposeState();
}

typedef _Entry = ({
  List<JournalFieldSpec> specs,
  Map<String, JournalMetricValue> values,
  Set<String> tags,
  String note,
});

class _JournalComposeState extends State<_JournalEditor> {
  // One clock read, so the two labels cannot straddle midnight.
  final DateTime _now = DateTime.now();
  late final String _date = widget.date ?? logDayLabel(_now, Prefs.logDayRollover);
  // water, caffeine and alcohol stay on the calendar day (see settings copy)
  late final String _intakeDay = widget.date ?? dayLabelOf(_now);
  static const _intakeKeys = {'water_ml', 'caffeine_mg', 'alcohol_units'};
  final _note = TextEditingController();

  List<JournalFieldSpec> _specs = const [];
  Map<String, JournalMetricValue> _values = {};
  Set<String> _tags = {};
  // Keep the saved entry separate from the draft for the merge on Save.
  final _model = DetailLoad<_Entry?>('journal-entry');
  Map<String, JournalMetricValue> get _loadedValues => _model.last?.values ?? const {};
  Set<String> get _loadedTags => _model.last?.tags ?? const {};
  String get _loadedNote => _model.last?.note ?? '';
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _note.addListener(_noteChanged);
    _load(LoadCause.initial);
  }

  // rebuilds the PopScope so typing only in the note still arms the discard guard
  void _noteChanged() {
    // Against what the last build saw, so typing only rebuilds on a flip.
    if ((_note.text != _loadedNote) != _builtNoteDirty) setState(() {});
  }

  bool _builtNoteDirty = false;

  @override
  void dispose() {
    _model.dispose();
    _note.removeListener(_noteChanged);
    _note.dispose();
    super.dispose();
  }

  void _load(LoadCause cause) {
    final about = About.day(_model.key, _date, [_intakeDay]);
    _model.refresh(about, cause, _read, (entry) {
      if (entry != null) {
        _specs = entry.specs;
        _values = {...entry.values};
        _tags = {...entry.tags};
        _note.text = entry.note;
      }
      return about;
    });
  }

  Future<_Entry?> _read() async {
    final repo = context.read<AppState>().repo;
    // A draft can still use the coach without a store. A refused read,
    // however, must lead to retry before the user can edit the saved day.
    if (repo == null) return null;
    final specs = await repo.getJournalFields();
    var values = await repo.getJournalMetrics(_date);
    if (_intakeDay != _date) {
      final intake = await repo.getJournalMetrics(_intakeDay);
      values = {
        for (final e in values.entries)
          if (!_intakeKeys.contains(e.key)) e.key: e.value,
        for (final e in intake.entries)
          if (_intakeKeys.contains(e.key)) e.key: e.value,
      };
    }
    Map<String, dynamic>? today;
    for (final e in await repo.getJournal(range: '30d')) {
      if (e['date'] == _date) today = e;
    }
    return (
      specs: specs,
      values: {...values},
      tags: {...?(today?['tags'] as List?)?.map((t) => t.toString())},
      note: (today?['note'] as String?) ?? '',
    );
  }

  void _set(String key, double? v) {
    setState(() {
      if (v == null) {
        _values.remove(key);
      } else {
        _values[key] = JournalMetricValue(
          v,
          // No dose, no time: the row hides the time at zero.
          atMinuteOfDay: v > 0 ? _values[key]?.atMinuteOfDay : null,
        );
      }
    });
  }

  bool _addingField = false;

  /// #273 — define + persist a user-invented field, then pick it up.
  Future<void> _addField() async {
    if (_addingField) return;
    final spec = await showCustomJournalFieldSheet(
      context,
      existingKeys: _specs.map((f) => f.key).toSet(),
    );
    if (spec == null || !mounted) return;
    final repo = context.read<AppState>().repo;
    // No repo means the sheet should never have been reachable; say so rather
    // than eating the tap.
    if (repo == null) {
      final l = AppLocalizations.of(context);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
            content: Text(l?.journalComposeSaveFailed ??
                'Could not save it — check storage and retry.')),
      );
      return;
    }
    setState(() => _addingField = true);
    try {
      try {
        await repo.postCustomJournalField(spec);
      } catch (_) {
        if (!mounted) return;
        // A failed persist must not read as success — the field would vanish
        // from the list while the user believes it saved.
        final l = AppLocalizations.of(context);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
              content: Text(l?.journalComposeSaveFailed ??
                  'Could not save it — check storage and retry.')),
        );
        return;
      }
      if (!mounted) return;
      // Refresh the field list only. A full _load() replaced the unsaved
      // ratings, tags and note with what was on disk.
      List<JournalFieldSpec> specs;
      try {
        specs = await repo.getJournalFields();
      } catch (_) {
        specs = [..._specs, spec];
      }
      if (mounted) setState(() => _specs = specs);
    } finally {
      // Every exit, or one failed save disables the button for the session.
      if (mounted) setState(() => _addingField = false);
    }
  }

  /// MT-06 — when the LAST one landed.
  ///
  /// `at_min` has been in the schema, the CSV and the round trip for ages with
  /// nothing anywhere in the UI that could set it, so it was null for every
  /// user and the analysis that wants it had nothing to read. The control only
  /// appears once a dose is logged: a time with no dose is not a fact about
  /// anything.
  Future<void> _setTime(String key) async {
    final cur = _values[key];
    if (cur == null) return;
    final l = AppLocalizations.of(context);
    final at = await showTimePicker(
      context: context,
      initialTime: cur.atMinuteOfDay == null
          ? TimeOfDay.now()
          : TimeOfDay(
              hour: cur.atMinuteOfDay! ~/ 60,
              minute: cur.atMinuteOfDay! % 60,
            ),
      helpText: l?.journalComposeWhenWasLastOne ?? 'When was the last one?',
    );
    if (at == null || !mounted) return;
    setState(() {
      _values[key] = JournalMetricValue(
        cur.value,
        atMinuteOfDay: at.hour * 60 + at.minute,
      );
    });
  }

  /// Opens the AI chat and, on accept, merges its proposal into whatever the
  /// day already holds — the merge is [mergeJournalEntry], never a plain
  /// overwrite of `_tags`/`_note`.
  Future<void> _openAiChat() async {
    final cfg = context.read<CoachConfig>();
    final result = await showModalBottomSheet<({List<String> tags, String note})>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => _JournalAiSheet(config: cfg),
    );
    if (result == null || !mounted) return;
    final merged = mergeJournalEntry(
      existingTags: _tags.toList(),
      existingNote: _note.text,
      newTags: result.tags,
      newNote: result.note,
    );
    setState(() {
      _tags = merged.tags.toSet();
      _note.text = merged.note;
    });
  }

  Future<void> _save() async {
    final app = context.read<AppState>();
    final repo = app.repo;
    if (repo == null) return;
    setState(() => _saving = true);
    try {
      await _write(repo);
    } catch (_) {
      // Any throw here used to escape unhandled and leave Save spinning with
      // no message. The form keeps the user's edits so a retry writes them;
      // the retry re-reads the day, so metrics a failed run already wrote are
      // not doubled.
      if (!mounted) return;
      setState(() => _saving = false);
      final l = AppLocalizations.of(context);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
            content: Text(l?.journalComposeEntrySaveFailed ??
                'Not saved — your entry is still here. Try again.')),
      );
      return;
    }
    // Today's "How was today?" is already armed; a rated day moves it to
    // tomorrow, and only a re-arm does that. Before the mounted check: leaving
    // the screen mid-save must not leave the stale nudge armed.
    unawaited(app.refreshAiReminders());
    if (!mounted) return;
    // Back is allowed mid-save, and this State outlives its route by the exit
    // transition: a plain pop then takes the screen underneath.
    final route = ModalRoute.of(context);
    if (route == null || !route.isActive) return;
    if (route.isCurrent) {
      Navigator.of(context).pop(true);
    } else {
      Navigator.of(context).removeRoute(route, true);
    }
  }

  Future<void> _write(LocalRepository repo) async {
    // Both writes REPLACE the day, and the strap's double-tap (a glass of
    // water, a moment tag) writes the same day while this screen is open.
    // Re-read and lay only this screen's own edits over it, or Save puts the
    // snapshot from when the screen opened back and the tap is lost.
    for (final intake in [false, true]) {
      if (intake && _intakeDay == _date) break;
      await repo.editJournalMetrics(intake ? _intakeDay : _date, (metrics) {
        for (final k in {..._loadedValues.keys, ..._values.keys}) {
          if (_intakeKeys.contains(k) != intake && _intakeDay != _date) continue;
          final v = _values[k];
          if (v == _loadedValues[k]) continue;
          if (v == null) {
            metrics.remove(k);
          } else {
            metrics[k] = v;
          }
        }
      });
    }
    final tags = <String>{};
    for (final e in await repo.getJournal(range: '30d')) {
      if (e['date'] == _date) {
        tags.addAll(((e['tags'] as List?) ?? const []).map((t) => t.toString()));
      }
    }
    tags
      ..removeAll(_loadedTags.difference(_tags))
      ..addAll(_tags);
    await repo.postJournal(_date, tags.toList(), _note.text.trim());
    BriefingStore.markJournalDone(_date);
  }

  bool get _dirty =>
      _values.length != _loadedValues.length ||
      _values.entries.any((e) => _loadedValues[e.key] != e.value) ||
      _tags.length != _loadedTags.length ||
      !_tags.containsAll(_loadedTags) ||
      _note.text != _loadedNote;

  @override
  Widget build(BuildContext c) => ShownScope(source: _model, builder: _build);

  Widget _build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    _builtNoteDirty = _note.text != _loadedNote;
    return PopScope(
      canPop: !_dirty || _saving,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        final discard = await showDialog<bool>(
          context: c,
          animationStyle: sheetMotion(c),
          builder: (dc) => AlertDialog(
            title: Text(l?.journalComposeDiscardTitle ?? 'Discard this entry?'),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dc, false),
                child: Text(l?.actionCancel ?? 'Cancel'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(dc, true),
                child: Text(l?.activityDiscard ?? 'Discard'),
              ),
            ],
          ),
        );
        if (discard == true && c.mounted) Navigator.of(c).pop();
      },
      child: Scaffold(
      backgroundColor: p.bg,
      body: SafeArea(
        child: Column(
          children: [
            NavBar(l?.journalComposeTitle ?? 'Journal',
                sub: displayDay(_date, l), onBack: () => Navigator.of(c).maybePop()),
            Expanded(
              child: Shown.failed(c, _model.key)
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(S.x6),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              l?.journalComposeLoadFailed ??
                                  "Could not open this day's journal.",
                              textAlign: TextAlign.center,
                            ),
                            const SizedBox(height: S.x4),
                            BigButton(
                              l?.journalComposeTryAgain ?? 'Try again',
                              icon: LucideIcons.refreshCw,
                              color: C.domMind,
                              onTap: () => _load(LoadCause.retry),
                            ),
                          ],
                        ),
                      ),
                    )
                  // The form is this editor's own state, filled only by this
                  // day's read, so while that read is held the placeholder
                  // is the same form, still empty and with nothing to save.
                  : detailRegion<bool>(
                      c,
                      _model.key,
                      value: Shown.has(c, _model.key) ? true : null,
                      shape: () => false,
                      body: (read) => ListView(
                      padding: const EdgeInsets.fromLTRB(S.x4, 0, S.x4, S.x8),
                      children: [
                        MoodPicker(
                          value: _values['mood']?.value.round(),
                          onChanged: (v) => _set('mood', v?.toDouble()),
                        ),
                        Section(
                          _date == dayLabelOf(_now)
                              ? (l?.journalComposeTodaySection ?? 'Today')
                              : displayDay(_date, l),
                          Surface(
                            pad: const EdgeInsets.symmetric(horizontal: S.x4),
                            child: Column(
                              children: [
                                for (final s in _specs.where(
                                  (s) =>
                                      s.key != 'mood' &&
                                      (_intakeDay == _date ||
                                          !_intakeKeys.contains(s.key)),
                                ))
                                  // MT-03 — weight is TYPED, not stepped. On a
                                  // 0.1 kg step a stepper is 700 taps from
                                  // blank, and the field it writes is the one
                                  // surface in this app that must never nag: a
                                  // control nobody can reach is a field nobody
                                  // fills, which is its own kind of dishonest.
                                  if (s.key == 'weight_kg')
                                    _WeightRow(
                                      today: _date == dayLabelOf(_now),
                                      kg: _values[s.key]?.value,
                                      onChanged: (v) => _set(s.key, v),
                                    )
                                  else
                                    FieldStepper(
                                      spec: s,
                                      value: _values[s.key]?.value,
                                      atMin: _values[s.key]?.atMinuteOfDay,
                                      onChanged: (v) => _set(s.key, v),
                                      onTime: s.hasTime
                                          ? () => _setTime(s.key)
                                          : null,
                                    ),
                                  // #273 — custom fields come back. The old
                                  // UI's "Track something else": define a
                                  // personal numeric field and it behaves
                                  // like a built-in everywhere after.
                                  Pressable(
                                    // Disabled (null onTap) while a write is
                                    // in flight: two submits would race the
                                    // create-only insert below.
                                    onTap: _addingField
                                        ? null
                                        : () => unawaited(_addField()),
                                    child: Row(
                                      children: [
                                        Icon(LucideIcons.plusCircle,
                                            size: 18, color: p.ink3),
                                        const SizedBox(width: S.x2),
                                        Text(
                                            l?.journalComposeTrackSomethingElse ??
                                                'Track something else',
                                            style:
                                                F.body.copyWith(color: p.ink3)),
                                      ],
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                        if (_intakeDay != _date)
                          // Intake lives on the calendar day, not the log day.
                          Section(
                            displayDay(_intakeDay, l),
                            Surface(
                              pad: const EdgeInsets.symmetric(horizontal: S.x4),
                              child: Column(
                                children: [
                                  for (final s in _specs
                                      .where((s) => _intakeKeys.contains(s.key)))
                                    FieldStepper(
                                      spec: s,
                                      value: _values[s.key]?.value,
                                      atMin: _values[s.key]?.atMinuteOfDay,
                                      onChanged: (v) => _set(s.key, v),
                                      onTime: s.hasTime
                                          ? () => _setTime(s.key)
                                          : null,
                                    ),
                                ],
                              ),
                            ),
                          ),
                        Section(
                          // Same English text as day_timeline's section — key
                          // shared across the two files, not duplicated.
                          l?.dayTimelineWhatHappenedSection ?? 'What happened',
                          Wrap(
                            spacing: S.x2,
                            runSpacing: S.x2,
                            children: [
                              // Tags from the assistant or a band tap too, or
                              // they are saved unseen and cannot be removed.
                              for (final t in {
                                ...kJournalPresetTags,
                                ..._loadedTags,
                                ..._tags,
                              })
                                Semantics(
                                  selected: _tags.contains(t),
                                  child: Pressable(
                                    onTap: () => setState(
                                      () => _tags.contains(t)
                                          ? _tags.remove(t)
                                          : _tags.add(t),
                                    ),
                                    child: Pill(
                                      journalTagText(c, t),
                                      _tags.contains(t) ? C.domMind : C.n400,
                                      icon: _tags.contains(t)
                                          ? LucideIcons.check
                                          : null,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                        const SizedBox(height: S.x5),
                        if (coachReady(c))
                          Padding(
                            padding: const EdgeInsets.only(bottom: S.x2),
                            child: Pressable(
                              onTap: () => unawaited(_openAiChat()),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(LucideIcons.sparkles,
                                      size: 16, color: p.on(C.domMind)),
                                  const SizedBox(width: S.x1),
                                  Text(
                                    l?.journalComposeTalkItThroughWithAi ??
                                        'Talk it through with AI',
                                    style: F.over
                                        .copyWith(color: p.on(C.domMind)),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        OsTextField(
                          controller: _note,
                          label: l?.journalComposeAnythingElseLabel ?? 'Anything else',
                          hint: l?.journalComposeAnythingElseHint ??
                              'A line about the day.',
                          lines: 4,
                        ),
                        const SizedBox(height: S.x6),
                        // Held, the button keeps its shape but offers nothing:
                        // a save before the day's entry arrives would
                        // overwrite it with this blank form.
                        if (!read)
                          BigButton('',
                              icon: LucideIcons.check, color: C.domMind)
                        else
                          BigButton(
                            _saving
                                ? (l?.journalComposeSavingLabel ?? 'Saving')
                                : (l?.actionSave ?? 'Save'),
                            icon: LucideIcons.check,
                            color: C.domMind,
                            onTap: _saving ? null : _save,
                          ),
                      ],
                    ),
                  ),
            ),
          ],
        ),
      ),
    ));
  }
}

/// The 1–5 self-report. Five faces, not ten: a ten-point self-report is not
/// ten distinguishable states, and the extra resolution is noise a rank
/// correlation then has to see through.
class MoodPicker extends StatelessWidget {
  const MoodPicker({super.key, this.value, required this.onChanged});

  final int? value;

  /// Null means "clear it". A mis-tap used to be permanent: every face wrote a
  /// mood and none of them could write absence back, so the only way out of a
  /// mood you never meant to log was to pick a different wrong one. Tapping
  /// the selected face again takes it back to not-answered — the same rule the
  /// [FieldStepper] uses when it steps down off zero.
  final ValueChanged<int?> onChanged;

  static const _faces = [
    LucideIcons.frown,
    LucideIcons.annoyed,
    LucideIcons.meh,
    LucideIcons.smile,
    LucideIcons.laugh,
  ];
  static const _tints = [C.red, C.orange, C.yellow, C.green, C.green];

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    return Surface(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            l?.journalComposeHowAreYouFeeling ?? 'How are you feeling?',
            style: F.body.copyWith(color: p.ink, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: S.x1),
          Text(
            value == null
                ? (l?.journalComposeNotAnsweredYet ?? 'Not answered yet')
                : (l?.journalComposeMoodOfFive(value!) ??
                    'Mood $value of 5 · tap it again to clear'),
            style: F.cap.copyWith(color: p.ink3),
          ),
          const SizedBox(height: S.x4),
          Row(
            children: [
              for (var i = 0; i < 5; i++) ...[
                Expanded(
                  child: Pressable(
                    semanticLabel: value == i + 1
                        ? (l?.journalComposeMoodOfFiveSelected(i + 1) ??
                            'Mood ${i + 1} of 5, selected. Activate to clear.')
                        : (l?.journalComposeMoodOfFiveLabel(i + 1) ??
                            'Mood ${i + 1} of 5'),
                    onTap: () => onChanged(value == i + 1 ? null : i + 1),
                    child: AnimatedContainer(
                      duration: motion(c, Motion.base),
                      height: S.tap,
                      // A Container with a child and no alignment sizes itself
                      // to that child, and the constraints coming down here are
                      // LOOSE — so these rendered as narrow pills with even
                      // gaps, the icon's width instead of the fifth of the row
                      // the Expanded above had already paid for. A non-null
                      // alignment makes a Container take the largest size its
                      // constraints allow, which is the fix and also what
                      // centres the face.
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        borderRadius: R.rMd,
                        color: value == i + 1
                            ? p.fill(_tints[i])
                            : p.wash(_tints[i]),
                      ),
                      child: Icon(
                        _faces[i],
                        size: 22,
                        color: value == i + 1 ? p.inkOnFill : p.on(_tints[i]),
                      ),
                    ),
                  ),
                ),
                if (i < 4) const SizedBox(width: S.x2),
              ],
            ],
          ),
        ],
      ),
    );
  }
}

/// One journal field as a stepper. Handles ratings and doses from the same
/// spec — the difference is only the step size and the ceiling.
class FieldStepper extends StatelessWidget {
  const FieldStepper({
    super.key,
    required this.spec,
    required this.value,
    required this.onChanged,
    this.atMin,
    this.onTime,
  });

  final JournalFieldSpec spec;

  /// Null means the field was left blank, which is NOT zero: "no caffeine
  /// today" is a logged zero, "did not say" is an absence.
  final double? value;
  final ValueChanged<double?> onChanged;

  /// The LAST occurrence, in local minutes past midnight. Null = not said.
  final int? atMin;

  /// Non-null on a field whose spec says timing matters. The row only offers
  /// it once a dose exists — an hour on its own is not a measurement.
  final VoidCallback? onTime;

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final v = value;
    final fieldName = spec.custom ? spec.label : uiText(c, spec.label);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: S.x2),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  spec.custom ? spec.label : uiText(c, spec.label),
                  style: F.body.copyWith(color: p.ink),
                ),
                Text(
                  v == null
                      ? (l?.journalComposeNotLogged ?? 'Not logged')
                      // A custom field keeps the unit the user typed.
                      : spec.custom || spec.unit.isEmpty
                          ? spec.formatWithUnit(v)
                          : '${spec.format(v)} ${uiText(c, spec.unit)}',
                  style: F.over.copyWith(color: p.ink3),
                ),
                if (v != null && v > 0 && onTime != null)
                  Pressable(
                    semanticLabel:
                        l?.journalComposeWhenWasLastField(
                          spec.custom ? spec.label : uiText(c, spec.label),
                        ) ??
                        'When was the last ${spec.label}',
                    onTap: onTime,
                    child: Text(
                      atMin == null
                          ? (l?.journalComposeAddTimeOfLastOne ??
                              'Add the time of the last one')
                          : (l?.journalComposeLastAt(formatMinuteOfDay(atMin!)) ??
                              'Last at ${formatMinuteOfDay(atMin!)}'),
                      style: F.over.copyWith(color: p.on(C.blue)),
                    ),
                  ),
              ],
            ),
          ),
          _Step(
            field: fieldName,
            icon: LucideIcons.minus,
            // Enabled AT zero on purpose: zero is a logged "none today" and
            // the step down from it is back to absence. Disabling it there
            // made that path unreachable and locked a zero the user never
            // asserted into the correlation inputs.
            enabled: v != null,
            onTap: () {
              final next = (v ?? 0) - spec.step;
              // A 1-5 rating has no zero, so stepping under 1 clears it. A
              // yes/no habit is a rating with max 1, where 0 is an answer.
              if (spec.isRating && spec.max > 1 && next < 1) {
                onChanged(null);
                return;
              }
              onChanged(next <= 0 ? (v == 0 ? null : 0) : next);
            },
          ),
          const SizedBox(width: S.x2),
          _Step(
            field: fieldName,
            icon: LucideIcons.plus,
            enabled: v == null || v < spec.max,
            onTap: () =>
                onChanged(((v ?? 0) + spec.step).clamp(0, spec.max).toDouble()),
          ),
        ],
      ),
    );
  }
}

class _Step extends StatelessWidget {
  const _Step({
    required this.icon,
    required this.enabled,
    required this.onTap,
    required this.field,
  });
  final String field;
  final IconData icon;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    return Pressable(
      semanticLabel: '${icon == LucideIcons.plus
          ? (l?.journalComposeIncrease ?? 'Increase')
          : (l?.journalComposeDecrease ?? 'Decrease')}, $field',
      onTap: enabled ? onTap : null,
      child: Container(
        width: 32,
        height: 32,
        decoration: BoxDecoration(color: p.card2, borderRadius: R.rSm),
        child: Icon(icon, size: 16, color: enabled ? p.ink2 : p.ink3),
      ),
    );
  }
}

/// The app's one text input. Lives here rather than in `grammar.dart` because
/// exactly two screens type into anything — a journal note and a medication
/// name.
class OsTextField extends StatelessWidget {
  const OsTextField({
    super.key,
    required this.controller,
    required this.label,
    this.hint = '',
    this.lines = 1,
    this.keyboard,
    this.fieldKey,
    this.maxLength,
  });

  /// Keys the drawn field box, which is then one guide unit (a Help guide can
  /// point at the field itself, not its label).
  final Key? fieldKey;
  final TextEditingController controller;
  final String label;
  final String hint;
  final int lines;
  final TextInputType? keyboard;

  /// Stops input at this many characters and shows the count under the field.
  final int? maxLength;

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: F.cap.copyWith(color: p.ink3)),
        const SizedBox(height: S.x2),
        _guided(Container(
          padding: const EdgeInsets.symmetric(horizontal: S.x3, vertical: S.x2),
          decoration: BoxDecoration(
            color: p.card,
            borderRadius: R.rMd,
            border: Border.all(color: p.line),
          ),
          // The label is drawn as a sibling `Text`, which a screen reader reads
          // on the way past and then forgets. Focused, the field itself
          // announced only its HINT — and the hint disappears the moment the
          // user types, leaving "text field" with no way to ask what it is for.
          child: Semantics(
            label: label,
            textField: true,
            child: TextField(
              controller: controller,
              maxLines: lines,
              minLines: 1,
              maxLength: maxLength,
              keyboardType: keyboard,
              // iOS number pads have no return key: tapping anywhere else is
              // the only way to put the keyboard away.
              onTapOutside: (_) => FocusScope.of(c).unfocus(),
              style: F.body.copyWith(color: p.ink),
              cursorColor: p.on(C.domMind),
              decoration: InputDecoration(
                isDense: true,
                border: InputBorder.none,
                hintText: hint,
                hintStyle: F.body.copyWith(color: p.ink3),
                counterStyle: F.cap.copyWith(color: p.ink3),
              ),
            ),
          ),
        )),
      ],
    );
  }

  Widget _guided(Widget field) => fieldKey == null ? field : GuideBox(key: fieldKey, child: field);
}

// ══════════════════════════ MT-03 · WEIGHT ══════════════════════════
//
// The most eating-disorder-adjacent surface in the app, and it is built to
// EMIT NOTHING. Read the ceiling before adding anything here:
//
//   · ENTERED, never measured, and labelled that way everywhere it appears.
//   · The seven-day EWMA trend is what gets drawn — never the raw readings.
//     Day-to-day scale noise is water and glycogen at ±1-2 kg, and a raw line
//     makes that read as change that happened to a body.
//   · Gaps stay gaps. Nothing is interpolated across a fortnight nobody
//     weighed.
//   · NO goal weight. NO daily prompt. NO red/green. NO arrow, no delta, no
//     "you gained" anything, no notification, ever. No body fat, no lean mass,
//     no metabolic age.
//   · It lives here, where it is entered, and nowhere else. It is on no
//     dashboard and in no summary, because a number that greets you is a
//     number that asks you for something.
//
// BMR still reads the onboarding scalar. Changing the BMR input recomputes
// every historical calorie number in the app, so it lands on its own commit
// where a regression is attributable.

/// How much history the trend screen reads. Long enough for a real four-week
/// change to be visible with a season either side of it.
const int kWeightTrendDays = 180;

/// One journal row, typed rather than stepped, plus the way into the trend.
class _WeightRow extends StatelessWidget {
  const _WeightRow({
    required this.today,
    required this.kg,
    required this.onChanged,
  });

  /// False when the journal is open for another day.
  final bool today;

  /// Today's entry in kilograms, or null when nothing was entered. Null is not
  /// zero and it is not a missed target — it is a day she did not weigh.
  final double? kg;
  final ValueChanged<double?> onChanged;

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final u = unitsOf(c);
    final v = kg;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: S.x2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(l?.journalComposeWeightLabel ?? 'Weight',
                        style: F.body.copyWith(color: p.ink)),
                    Text(
                      v == null
                          ? (l?.journalComposeNotEntered ?? 'Not entered')
                          : (l?.journalComposeEnteredNotMeasured(
                                  u == null ? '${v.toStringAsFixed(1)} kg' : u.weight(v)) ??
                              '${u == null ? '${v.toStringAsFixed(1)} kg' : u.weight(v)} · entered, not measured'),
                      style: F.over.copyWith(color: p.ink3),
                    ),
                  ],
                ),
              ),
              Pressable(
                semanticLabel: l?.journalComposeEnterWeight ?? 'Enter weight',
                onTap: () async {
                  final next = await _askWeight(c, u, v, today);
                  if (next != null) onChanged(next.value);
                },
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: S.x3,
                    vertical: S.x2,
                  ),
                  decoration: BoxDecoration(color: p.card2, borderRadius: R.rSm),
                  child: Text(
                    v == null
                        ? (l?.journalComposeEnter ?? 'Enter')
                        : (l?.journalComposeChange ?? 'Change'),
                    style: F.cap.copyWith(color: p.ink2),
                  ),
                ),
              ),
            ],
          ),
          Pressable(
            semanticLabel: l?.journalComposeSeeWeightTrend ?? 'See the weight trend',
            onTap: () => Navigator.of(c).push(
              MaterialPageRoute<void>(builder: (_) => const _WeightTrend()),
            ),
            child: Text(
              l?.journalComposeSeeTheTrend ?? 'See the trend',
              style: F.over.copyWith(color: p.on(C.blue)),
            ),
          ),
        ],
      ),
    );
  }

  /// The typed entry. Returns a box holding the new value (null inside it means
  /// "clear today's entry"), or null when she backed out — the two are
  /// different answers and collapsing them would make clearing impossible.
  static Future<({double? value})?> _askWeight(
    BuildContext c,
    UnitsController? u,
    double? kg,
    bool today,
  ) {
    final imperial = u?.isImperial ?? false;
    final ctrl = TextEditingController(text: u?.weightField(kg) ?? '');
    final l = AppLocalizations.of(c);
    return showDialog<({double? value})>(
      context: c,
      builder: (dc) => AlertDialog(
        backgroundColor: P.of(dc).card,
        title: Text(
          today
              ? (l?.journalComposeWeightToday ?? 'Weight today')
              : (l?.journalComposeWeightLabel ?? 'Weight'),
          style: F.head.copyWith(color: P.of(dc).ink),
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            OsTextField(
              controller: ctrl,
              label: u == null
                  ? (l?.journalComposeWeightKgLabel ?? 'Weight (kg)')
                  : uiText(dc, u.weightLabel),
              hint: imperial ? '154' : '70.0',
              keyboard: const TextInputType.numberWithOptions(decimal: true),
            ),
          ],
        ),
        actions: [
          if (kg != null)
            TextButton(
              onPressed: () => Navigator.of(dc).pop((value: null)),
              child: Text(
                l?.journalComposeClear ?? 'Clear',
                style: F.body.copyWith(color: P.of(dc).ink2),
              ),
            ),
          TextButton(
            onPressed: () => Navigator.of(dc).pop(),
            child: Text(
              l?.actionCancel ?? 'Cancel',
              style: F.body.copyWith(color: P.of(dc).ink2),
            ),
          ),
          TextButton(
            onPressed: () {
              // A typo is not a blank. Nothing is saved from an unreadable
              // field, and the form says which one rather than storing a hole.
              if (Typed.of(ctrl.text).bad) {
                sayUnreadable(dc, [
                  u == null
                      ? (l?.journalComposeWeightLabel ?? 'Weight')
                      : uiText(dc, u.weightLabel),
                ]);
                return;
              }
              final kgIn = u == null
                  ? Typed.of(ctrl.text).value
                  : u.weightToKgKeeping(ctrl.text, kg);
              // 0 or 1000 is a typo, not a reading; blank still clears.
              if (kgIn != null && !plausibleWeightKg(kgIn)) {
                sayImplausible(dc, [
                  u == null
                      ? (l?.journalComposeWeightLabel ?? 'Weight')
                      : uiText(dc, u.weightLabel),
                ]);
                return;
              }
              Navigator.of(dc).pop((value: kgIn));
            },
            child: Text(
              l?.actionSave ?? 'Save',
              style: F.body.copyWith(color: P.of(dc).on(C.blue)),
            ),
          ),
        ],
      ),
    ).whenComplete(ctrl.dispose);
  }
}

/// Per-day weight for the trend: the journal's [manual] value and the scale
/// [scaled] weighings (see `weighings`: flag-on, in band), bucketed by LOCAL
/// day, the day's latest weighing standing for it. When a day has both, the
/// later one wins: the journal's time of day against the weighing's, and a
/// journal value with no time loses to the scale. Days with neither are absent.
/// Scale weighings dated after [nowMs] (a band clock set ahead) are dropped.
/// The chain runs over every weighing in [scaled]; only those at or after
/// [fromMs] are plotted, so the window's start does not decide which readings
/// anchor the chain (and the same data charts the same on every day).
@visibleForTesting
Map<String, double> weightByDay(
  Map<String, Map<String, JournalMetricValue>> manual,
  List<({double kg, int atMs})> scaled, {
  int? nowMs,
  int fromMs = 0,
}) {
  final until = nowMs ?? DateTime.now().millisecondsSinceEpoch;
  bool ok(double v) => v.isFinite && v > 0;
  final out = <String, double>{};
  for (final e in manual.entries) {
    final v = e.value['weight_kg'];
    if (v != null && ok(v.value)) out[e.key] = v.value;
  }
  // A scale weighs whoever steps on it, and banding against TODAY's profile
  // weight would drop a long loss's old readings. So chain instead (see
  // weighingChain): off-band weighings are someone else's unless they persist.
  final chain = weighingChain(
    scaled.where((w) => ok(w.kg) && w.atMs <= until),
  );
  final at = <String, int>{};
  for (final w in chain) {
    if (w.atMs < fromMs) continue;
    final t = DateTime.fromMillisecondsSinceEpoch(w.atMs);
    final day = dayLabelOf(t);
    if (at[day] != null && at[day]! >= w.atMs) continue;
    final m = t.hour * 60 + t.minute;
    final jm = manual[day]?['weight_kg']?.atMinuteOfDay;
    if (out.containsKey(day) && !at.containsKey(day) && jm != null && jm > m) {
      continue;
    }
    at[day] = w.atMs;
    out[day] = w.kg;
  }
  return out;
}

/// The trend, and only the trend.
///
/// One line, no headline number, no delta, no arrow, no target and no colour
/// that means good or bad. If a future change wants to add any of those, the
/// answer is in the ceiling at the top of this section.
class _WeightTrend extends StatefulWidget {
  const _WeightTrend();

  @override
  State<_WeightTrend> createState() => _WeightTrendState();
}

class _WeightTrendState extends State<_WeightTrend> {
  final _model = DetailLoad<Map<String, double>>('journal-weight');

  @override
  void initState() {
    super.initState();
    _load(LoadCause.initial);
  }

  @override
  void dispose() {
    _model.dispose();
    super.dispose();
  }

  void _load(LoadCause cause) {
    final now = DateTime.now();
    final about = About.day(_model.key, dayLabelOf(now));
    _model.refresh(about, cause, () async {
      // Day arithmetic, not a subtracted duration: a DST day is 23 or 25 hours
      // long and `now - 180 days` lands on the wrong calendar date across one.
      final start = DateTime(
        now.year,
        now.month,
        now.day - (kWeightTrendDays - 1),
      );
      final since = dayLabelOf(start);
      final rows = await LocalDb.journalMetricsByDay(sinceDaysEpoch: since);
      // Its own guard: a failing scale read must not blank the manual trend.
      var scale = const <({double kg, int atMs})>[];
      try {
        // All history, not just the window: the chain's anchor must not
        // depend on where the window starts (see weightByDay).
        scale = await weighings();
      } catch (e) {
        debugPrint('weight trend: scale read failed: $e');
      }
      return weightByDay(rows, scale, fromMs: start.millisecondsSinceEpoch);
    }, (_) => about);
  }

  @override
  Widget build(BuildContext c) => ShownScope(source: _model, builder: _build);

  Widget _build(BuildContext c) {
    final l = AppLocalizations.of(c);
    final title = l?.journalComposeWeightLabel ?? 'Weight';
    if (Shown.failed(c, _model.key)) {
      return detailScaffold(c, title, [
        const SizedBox(height: S.x2),
        StatusCard(
          l?.wellnessLoadFailedTitle ?? 'This could not be read',
          l?.homeLoadFailedBody ??
              'Nothing was deleted.',
          fix: l?.homeTryAgain ?? 'Try again',
          icon: LucideIcons.databaseZap,
          onFix: () => _load(LoadCause.retry),
        ),
      ]);
    }
    final days = Shown.data<Map<String, double>>(c, _model.key);
    return detailScaffold(c, title, [
      detailRegion<Map<String, double>>(c, _model.key,
          value: days,
          shape: () => const {},
          body: (days) => _chart(c, days)),
    ]);
  }

  Widget _chart(BuildContext c, Map<String, double> byDay) {
    final p = P.of(c);
    final u = unitsOf(c);
    final l = AppLocalizations.of(c);
    final trend = weightTrendEwma(byDay);
    if (trend.length < 2) {
      // Held, the card stands in with no claim on it: the history has not
      // said there are too few entries.
      final held = Shown.placeholder(c, _model.key);
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        const SizedBox(height: S.x2),
        StatusCard(
          held
              ? ''
              : l?.journalComposeNotEnoughEntriesTitle ??
                  'Not enough entries for a trend',
          held
              ? ''
              : l?.journalComposeNotEnoughEntriesBody ??
                  'The line is a seven-day average through what you entered, so it '
                      'needs at least two days. Nothing is filled in between them.',
          icon: LucideIcons.scale,
        ),
      ]);
    }

    // Indexed by CALENDAR DAY, never compacted: a fortnight nobody weighed is a
    // hole in the line, and compacting would draw a straight, confident segment
    // across it.
    final days = trend.keys.toList()..sort();
    final first = DateTime.parse(days.first);
    final span = calendarDaysBetween(first, DateTime.parse(days.last));
    // The controller owns every conversion; this only asks it for the number
    // rather than the sentence, because an axis cannot print "72.4 kg".
    double show(double kg) =>
        u == null ? kg : (double.tryParse(u.weightField(kg)) ?? kg);
    // NOT null-aware: a null here is a day she did not weigh, and dropping it
    // would compact the series and draw a confident straight segment across
    // the gap. The holes are the point.
    final vals = <double?>[
      for (var i = 0; i <= span; i++) _at(trend, first, i, show),
    ];
    final present = <double>[for (final v in vals) ?v];
    final axis = AxisSpec.of(present, format: axisFixed);

    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      const SizedBox(height: S.x2),
      Surface(
        child: ChartFrame(
          title: l?.journalComposeSevenDayTrend ?? 'Seven-day trend',
          unit: u?.isImperial == true ? 'lb' : 'kg',
          height: 140,
          yAxis: axis,
          xLabels: [displayDay(days.first, l), displayDay(days.last, l)],
          footnote: l?.journalComposeTrendFootnote ??
              'Entered by you or your scale. Days with no entry are left empty.',
          series: vals,
          empty: axis == null ? const NoData() : null,
          child: axis == null
              ? const SizedBox.shrink()
              // No fill: a filled area under an axis that starts at 68 kg is a
              // truncated axis with the truncation hidden.
              : CustomPaint(
                  size: Size.infinite,
                  painter: LineChart(
                    vals,
                    p.on(C.blue),
                    fill: false,
                    t: animate(c, 1),
                    axis: axis,
                  ),
                ),
        ),
      ),
    ]);
  }

  /// The trend value on one calendar day, or null. Nulls are what draw the gaps
  /// — there is no nearest-neighbour lookup here on purpose.
  double? _at(
    Map<String, double> trend,
    DateTime first,
    int offset,
    double Function(double) show,
  ) {
    // Calendar arithmetic, not a 24 h duration: a DST day is 23 or 25 hours
    // long and adding days as hours slides the whole series by one across one.
    final day = DateTime(first.year, first.month, first.day + offset);
    final v = trend[dayLabelOf(day)];
    return v == null ? null : show(v);
  }
}

// ══════════════════════════ AI JOURNAL CHAT ══════════════════════════
//
// The pre-sleep "tell me about your day" chat over [JournalAiEngine]. The
// model never writes anything: it proposes tags + a note, this sheet shows
// exactly that proposal, and only a tap on "Add to journal" hands it back to
// [_JournalComposeState._openAiChat], which merges it with whatever the day
// already holds via [mergeJournalEntry] — never a plain overwrite.
class _JournalAiSheet extends StatefulWidget {
  const _JournalAiSheet({required this.config});

  final CoachConfig config;

  @override
  State<_JournalAiSheet> createState() => _JournalAiSheetState();
}

class _JournalAiSheetState extends State<_JournalAiSheet> {
  late final JournalAiEngine _engine = JournalAiEngine(config: widget.config);
  final _input = TextEditingController();
  final _scroll = ScrollController();
  final _turns = <({bool fromUser, String text})>[];
  JournalAiTurn? _last;
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    final text = _input.text.trim();
    if (text.isEmpty || _busy) return;
    final failed = AppLocalizations.of(context)?.journalAiFailed ??
        'The assistant did not answer. Try again.';
    setState(() {
      _turns.add((fromUser: true, text: text));
      _input.clear();
      _busy = true;
      _error = null;
    });
    try {
      final turn = await _engine.send(text);
      if (!mounted) return;
      setState(() {
        if (turn.reply.isEmpty) {
          _error = failed;
          _input.text = text;
        } else {
          _turns.add((fromUser: false, text: turn.reply));
        }
        _last = turn;
        _busy = false;
      });
    } catch (e) {
      if (!mounted) return;
      // No canned reply pretending the model answered; the raw error stays in
      // the log and the user gets their text back to resend.
      debugPrint('journal ai: $e');
      setState(() {
        _error = failed;
        _input.text = text;
        _busy = false;
      });
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients && mounted) {
        unawaited(_scroll.animateTo(
          _scroll.position.maxScrollExtent,
          duration: motion(context, Motion.base),
          curve: Curves.easeOut,
        ));
      }
    });
  }

  /// What "Add to journal" will write, so none of it is unseen. Scrolls with
  /// the turns: a long note must not push the input and the button off.
  Widget _proposal(BuildContext c, JournalAiTurn last) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (last.tags.isNotEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: S.x2),
              child: Wrap(
                spacing: S.x2,
                runSpacing: S.x2,
                children: [
                  for (final t in last.tags)
                    Pill(journalTagText(c, t), C.domMind),
                ],
              ),
            ),
          if (last.note.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: S.x2),
              child: Text(last.note,
                  style: F.cap.copyWith(color: P.of(c).ink2)),
            ),
        ],
      );

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final last = _last;
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.of(c).viewInsets.bottom),
      child: SafeArea(
        top: false,
        child: Container(
          height: MediaQuery.of(c).size.height * 0.75,
          decoration: BoxDecoration(
            color: p.bg,
            borderRadius: BorderRadius.vertical(top: Radius.circular(R.lg)),
          ),
          child: Column(
            children: [
              const SizedBox(height: S.x2),
              Container(
                width: 36,
                height: 4,
                decoration: BoxDecoration(color: p.line, borderRadius: R.rSm),
              ),
              const SizedBox(height: S.x3),
              Text(
                uiText(c, 'Talk it through'),
                style: F.head.copyWith(color: p.ink),
              ),
              const SizedBox(height: S.x2),
              Expanded(
                child: _turns.isEmpty
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(S.x4),
                          child: Text(
                            uiText(
                              c,
                              'Tell it about your day — it proposes tags and a note, you decide what to keep.',
                            ),
                            textAlign: TextAlign.center,
                            style: F.body.copyWith(color: p.ink3),
                          ),
                        ),
                      )
                    : ListView.builder(
                        controller: _scroll,
                        padding: const EdgeInsets.symmetric(
                            horizontal: S.x4, vertical: S.x2),
                        itemCount: _turns.length + (last == null ? 0 : 1),
                        itemBuilder: (_, i) {
                          if (i == _turns.length) return _proposal(c, last!);
                          final t = _turns[i];
                          return Align(
                            alignment: t.fromUser
                                ? Alignment.centerRight
                                : Alignment.centerLeft,
                            child: Container(
                              margin: const EdgeInsets.symmetric(vertical: S.x1),
                              padding: const EdgeInsets.symmetric(
                                  horizontal: S.x3, vertical: S.x2),
                              constraints: BoxConstraints(
                                  maxWidth: MediaQuery.of(c).size.width * 0.75),
                              decoration: BoxDecoration(
                                color: t.fromUser ? p.fill(C.domMind) : p.card2,
                                borderRadius: R.rMd,
                              ),
                              child: Text(
                                t.text,
                                style: F.body.copyWith(
                                  color: t.fromUser ? p.inkOnFill : p.ink,
                                ),
                              ),
                            ),
                          );
                        },
                      ),
              ),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(S.x4, 0, S.x4, S.x2),
                  child: Semantics(
                    liveRegion: true,
                    child: Text(_error!,
                        style: F.cap.copyWith(color: p.on(C.red))),
                  ),
                ),
              Padding(
                padding: const EdgeInsets.fromLTRB(S.x4, 0, S.x4, S.x2),
                child: Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _input,
                        enabled: !_busy,
                        onSubmitted: (_) => unawaited(_send()),
                        decoration: InputDecoration(
                          isDense: true,
                          hintText: uiText(c, 'Tell it about your day…'),
                          border: OutlineInputBorder(borderRadius: R.rMd),
                        ),
                      ),
                    ),
                    const SizedBox(width: S.x2),
                    Pressable(
                      onTap: _busy ? null : () => unawaited(_send()),
                      semanticLabel:
                          AppLocalizations.of(c)?.coachSendLabel ?? 'Send',
                      child: Container(
                        width: 44,
                        height: 44,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: p.fill(C.domMind),
                          borderRadius: R.rMd,
                        ),
                        child: _busy
                            ? SizedBox(
                                width: 18,
                                height: 18,
                                child: CircularProgressIndicator(
                                    strokeWidth: 2, color: p.inkOnFill),
                              )
                            : Icon(LucideIcons.arrowUp, color: p.inkOnFill),
                      ),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(S.x4, 0, S.x4, S.x4),
                child: BigButton(
                  AppLocalizations.of(c)?.journalComposeAddToJournal ??
                      'Add to journal',
                  icon: LucideIcons.check,
                  color: C.domMind,
                  onTap: last == null || (last.tags.isEmpty && last.note.isEmpty)
                      ? null
                      : () => Navigator.of(c)
                          .pop((tags: last.tags, note: last.note)),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
