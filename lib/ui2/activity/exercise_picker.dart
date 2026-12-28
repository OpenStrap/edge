// Exercise picker for choosing, adding and changing a lift.

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../l10n/app_localizations.dart';
import '../grammar.dart';
import '../theme.dart';
import 'catalogue.dart';
import 'exercise_drawing.dart';

enum ExercisePickMode { choose, add, change }

Future<String?> showExercisePicker(
  BuildContext context, {
  required ExercisePickMode mode,
  Set<String> selectedKeys = const {},
  List<String> recentKeys = const [],
}) => showModalBottomSheet<String>(
  context: context,
  isScrollControlled: true,
  sheetAnimationStyle: sheetMotion(context),
  backgroundColor: P.of(context).card,
  shape: const RoundedRectangleBorder(borderRadius: R.rXl),
  builder: (_) => FractionallySizedBox(
    heightFactor: .92,
    child: _ExercisePicker(
      mode: mode,
      selectedKeys: selectedKeys,
      recentKeys: recentKeys,
    ),
  ),
);

class _ExercisePicker extends StatefulWidget {
  const _ExercisePicker({
    required this.mode,
    required this.selectedKeys,
    required this.recentKeys,
  });

  final ExercisePickMode mode;
  final Set<String> selectedKeys;
  final List<String> recentKeys;

  @override
  State<_ExercisePicker> createState() => _ExercisePickerState();
}

class _ExercisePickerState extends State<_ExercisePicker> {
  static const _common = '__common__';
  static const _all = '__all__';
  static const _bodyweight = '__bodyweight__';

  String query = '';
  String filter = _common;
  final search = TextEditingController();

  @override
  void dispose() {
    search.dispose();
    super.dispose();
  }

  List<String> get categories {
    final out = {
      for (final exercise in exerciseLibrary)
        if (exercise.category.isNotEmpty) exercise.category,
    }.toList()..sort();
    return out;
  }

  late final List<String> _categories = categories;
  List<ExerciseDef>? _cache;
  String? _cacheKey;

  List<ExerciseDef> _visible(String languageCode, AppLocalizations? l) {
    // build() reruns on every keyboard-inset frame; the result only moves
    // with these three inputs.
    final key = '$languageCode|$filter|$query';
    if (_cacheKey == key && _cache != null) return _cache!;
    final out = _search(languageCode, l);
    _cacheKey = key;
    return _cache = out;
  }

  List<ExerciseDef> _search(String languageCode, AppLocalizations? l) {
    final needle = query.trim();
    final q = searchFold(needle);
    // the category and equipment on screen are translated; search those too
    bool hit(ExerciseDef e) =>
        e.matches(needle, languageCode) ||
        (l != null &&
            [
              l.activityExerciseCategory(e.category),
              for (final name in e.equipment) _equipment(l, name),
            ].any((v) => searchFold(v).contains(q)));
    bool inFilter(ExerciseDef e) => switch (filter) {
      _common || _all => true,
      _bodyweight => e.bodyweight,
      _ => e.category == filter,
    };
    // a highlighted bodyweight or category chip keeps narrowing the search
    if (needle.isNotEmpty || (filter != _common && filter != _all)) {
      return [
        for (final exercise in exerciseLibrary)
          if (inFilter(exercise) && hit(exercise))
            exercise,
      ];
    }
    if (filter == _all) return exerciseLibrary;

    // recent lifts first, then the built-in short list
    final out = <ExerciseDef>[];
    final seen = <String>{};
    for (final key in widget.recentKeys) {
      final exercise = exerciseByKey(key);
      if (exercise != null && seen.add(key)) out.add(exercise);
    }
    for (final exercise in exerciseLibrary.take(coreExerciseCount)) {
      if (seen.add(exercise.key)) out.add(exercise);
    }
    return out;
  }

  String _title(AppLocalizations? l) => switch (widget.mode) {
    ExercisePickMode.choose =>
      l?.activityExercisePickerChooseTitle ?? 'Choose exercise',
    ExercisePickMode.add => l?.activityLiveAddExerciseTitle ?? 'Add exercise',
    ExercisePickMode.change =>
      l?.activityExercisePickerChangeTitle ?? 'Change exercise',
  };

  @override
  Widget build(BuildContext context) {
    final p = P.of(context);
    final l = AppLocalizations.of(context);
    final languageCode = Localizations.localeOf(context).languageCode;
    final visible = _visible(languageCode, l);
    return SafeArea(
      top: false,
      child: Padding(
        padding: EdgeInsets.only(
          left: S.x4,
          right: S.x4,
          top: S.x4,
          bottom: MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: Column(
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(_title(l), style: F.t2.copyWith(color: p.ink)),
                ),
                Pressable(
                  semanticLabel: l?.actionCancel ?? 'Cancel',
                  onTap: () => Navigator.pop(context),
                  child: Icon(LucideIcons.x, size: 20, color: p.ink3),
                ),
              ],
            ),
            const SizedBox(height: S.x3),
            Container(
              constraints: const BoxConstraints(minHeight: S.tap),
              padding: const EdgeInsets.symmetric(horizontal: S.x4),
              decoration: BoxDecoration(color: p.card2, borderRadius: R.rMd),
              child: Row(
                children: [
                  Icon(LucideIcons.search, size: 17, color: p.ink3),
                  const SizedBox(width: S.x2),
                  Expanded(
                    child: Semantics(
                      label:
                          l?.activityExercisePickerSearchLabel ??
                          'Search exercises',
                      textField: true,
                      child: TextField(
                        controller: search,
                        autofocus: false,
                        onChanged: (value) => setState(() => query = value),
                        style: F.body.copyWith(color: p.ink),
                        cursorColor: p.on(C.purple),
                        decoration: InputDecoration.collapsed(
                          hintText:
                              l?.activityExercisePickerSearchHint(
                                exerciseLibrary.length,
                              ) ??
                              'Search ${exerciseLibrary.length} exercises',
                          hintStyle: F.body.copyWith(color: p.ink3),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: S.x3),
            SizedBox(
              height: S.tap,
              child: ListView(
                scrollDirection: Axis.horizontal,
                children: [
                  _filter(
                    p,
                    _common,
                    l?.activityExercisePickerCommonFilter ?? 'Common',
                  ),
                  _filter(p, _all, l?.activityExercisePickerAllFilter ?? 'All'),
                  _filter(
                    p,
                    _bodyweight,
                    _equipment(l, 'none (bodyweight exercise)'),
                  ),
                  for (final category in _categories)
                    _filter(
                      p,
                      category,
                      l?.activityExerciseCategory(category) ?? category,
                    ),
                ],
              ),
            ),
            const SizedBox(height: S.x2),
            Expanded(
              child: visible.isEmpty
                  ? Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(LucideIcons.searchX, size: 28, color: p.ink3),
                          const SizedBox(height: S.x3),
                          Text(
                            l?.activityExercisePickerNoMatch ??
                                'No exercises match that',
                            style: F.body.copyWith(color: p.ink3),
                          ),
                        ],
                      ),
                    )
                  : ListView.separated(
                      keyboardDismissBehavior:
                          ScrollViewKeyboardDismissBehavior.onDrag,
                      itemCount: visible.length,
                      separatorBuilder: (_, _) =>
                          Divider(color: p.line, height: 1),
                      itemBuilder: (_, index) =>
                          _row(p, visible[index], languageCode),
                    ),
            ),
            // One link for both credits: the drawings' section follows wger's on
            // that page. Away while typing, when a small phone needs the room.
            if (MediaQuery.viewInsetsOf(context).bottom == 0) ...[
              Divider(color: p.line, height: 1),
              Pressable(
                onTap: () => launchUrl(
                  Uri.parse(
                    'https://openstrap.github.io/edge/notice.html'
                    '#wger-exercise-data',
                  ),
                  mode: LaunchMode.externalApplication,
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: S.x2),
                  child: Column(
                    children: [
                      for (final credit in [
                        l?.activityExercisePickerWgerCredit ??
                            'Exercise catalogue from wger',
                        l?.activityExercisePickerDrawingsCredit ??
                            'Exercise drawings from Workout Guide',
                      ])
                        Text(
                          credit,
                          textAlign: TextAlign.center,
                          style: F.over.copyWith(color: p.ink3),
                        ),
                    ],
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _filter(P p, String value, String label) {
    // A search looks past the short list, so it is All that is showing.
    final shown =
        filter == _common && query.trim().isNotEmpty ? _all : filter;
    final selected = shown == value;
    return Padding(
      padding: const EdgeInsets.only(right: S.x2),
      child: Semantics(
        selected: selected,
        child: Pressable(
          onTap: () => setState(() {
            filter = value;
            // The short list is not searched: picking it ends the search.
            if (value == _common) {
              search.clear();
              query = '';
            }
          }),
          child: Container(
            padding:
                const EdgeInsets.symmetric(horizontal: S.x3, vertical: S.x2),
            decoration: BoxDecoration(
              color: selected ? p.fill(C.purple) : p.card2,
              borderRadius: R.rPill,
            ),
            child: Text(
              label,
              style: F.cap.copyWith(
                color: selected ? p.inkOnFill : p.ink2,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _row(P p, ExerciseDef exercise, String languageCode) {
    final l = AppLocalizations.of(context);
    final label = exercise.labelFor(languageCode);
    final selected = widget.selectedKeys.contains(exercise.key);
    final sourceUrl = exercise.sourceUrl;
    final details = <String>[
      if (exercise.category.isNotEmpty)
        l?.activityExerciseCategory(exercise.category) ?? exercise.category,
      if (exercise.equipment.isNotEmpty)
        exercise.equipment.take(2).map((e) => _equipment(l, e)).join(', '),
    ].join(' · ');
    final sourceLabel =
        l?.activityExercisePickerSourceLabel(label) ??
        'View source and credits for $label';
    return Row(
      children: [
        Expanded(
          child: Semantics(
            selected: selected,
            child: Pressable(
            onTap: () => Navigator.pop(context, exercise.key),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: S.x3),
              child: Row(
                children: [
                  Container(
                    width: 56,
                    height: 56,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: p.wash(C.purple),
                      borderRadius: R.rSm,
                    ),
                    child: ExerciseDrawing(
                      exercise.key,
                      color: p.on(C.purple),
                      size: 50,
                    ),
                  ),
                  const SizedBox(width: S.x3),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(label, style: F.body.copyWith(color: p.ink)),
                        if (details.isNotEmpty) ...[
                          const SizedBox(height: 2),
                          Text(
                            details,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: F.over.copyWith(color: p.ink3),
                          ),
                        ],
                      ],
                    ),
                  ),
                  if (selected)
                    Icon(
                      LucideIcons.circleCheck,
                      size: 18,
                      color: p.on(C.purple),
                    ),
                ],
              ),
            ),
          ),
          ),
        ),
        if (sourceUrl != null)
          Tooltip(
            message: sourceLabel,
            child: Pressable(
              semanticLabel: sourceLabel,
              onTap: () => launchUrl(
                Uri.parse(sourceUrl),
                mode: LaunchMode.externalApplication,
              ),
              child: SizedBox(
                width: S.tap,
                height: S.tap,
                child: Icon(LucideIcons.info, size: 17, color: p.ink3),
              ),
            ),
          ),
      ],
    );
  }
}

String _equipment(AppLocalizations? l, String name) =>
    l?.activityExerciseEquipment(
      name.replaceAll(RegExp('[^A-Za-z]'), ''),
      name,
    ) ??
    name;
