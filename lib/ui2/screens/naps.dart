// NAPS — the day's naps, and the last word on them.
//
// `nap_min` has been populated on every judged day (232 minutes on one of
// them), the `naps` block has carried the windows behind it, and neither had a
// reader. Underneath, `sleep_nap` has had `putNapEdit` and `deleteNapEdit`
// since the detector became a PROPOSAL rather than a verdict — and no caller,
// anywhere, so `applyNapEdits` replayed a table that could never have a row in
// it. sleep_detail.dart says so in as many words: "a control that appeared to
// edit naps while the edits went nowhere would be worse than the absence. It
// needs a writer first."
//
// This is that writer, and it ships with the display for one reason: showing a
// nap and letting someone correct it are the same feature. A list you cannot
// argue with is the detector asserting it was there; the person who was
// actually there gets the last word.
//
// AN EDIT IS A RECOMPUTE, NOT A REDRAW. Nap minutes are subtracted from sleep
// need and sleep debt, so every write here forces the day to derive again —
// the same machinery a sleep-window correction uses, and the engine
// force-includes nap-edit days even when they are finalized.
//
// WHAT IS DELIBERATELY NOT HERE: no stages. A 30-minute nap holds no complete
// cycle, the stager says nothing about one, and a logged nap is a REPORT, not
// an estimate — it gets no confidence, because dressing it in the detector's
// scale would imply it was inferred.

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:provider/provider.dart';

import '../../compute/nap_edits.dart';
import '../../data/day_label.dart';
import '../../data/db.dart';
import '../../data/local_repository.dart';
import '../../health/health_nap_export.dart';
import '../../l10n/app_localizations.dart';
import '../../models/activity_suggestion.dart' show ActivityKind;
import '../../models/metric.dart' show whyFromNote;
import '../../state/app_state.dart';
import '../../state/vitals_only.dart';
import '../ui2.dart';
import 'detected_activities.dart'
    show DetectedActivitiesScreen, NapAutoLogRow;
import 'detail_load.dart';
import 'home_screen.dart' show clockOfTs, hm;
import 'metric_detail.dart' show dayNavRow, detailScaffold, pickDay;

class NapsData {
  const NapsData({
    this.day,
    this.days = const [],
    this.naps = const [],
    this.napMin,
    this.note,
    this.judged = false,
    this.rejected = const [],
    this.pending = false,
  });

  final String? day;
  final List<String> days;

  /// The MERGED list — detected naps with the user's edits replayed over them,
  /// which is the same list `nap_min` is summed from.
  final List<Map<String, dynamic>> naps;

  final int? napMin;

  /// The detector's own reason, when it had one. Never a sentence written here.
  final String? note;

  /// Whether the day produced a nap answer at all. An empty [naps] on a judged
  /// day is the measured "no naps"; on an unjudged day it is "we could not
  /// tell", and the two must not read the same.
  final bool judged;

  /// The windows the user has rejected — kept visible so a removal is
  /// reversible. A suppression nobody can see is one nobody can undo.
  final List<Map<String, dynamic>> rejected;

  /// A nap on [day] still waits for an answer, or was just confirmed or logged
  /// and its review has not reached [naps] yet, so an empty list is not "no
  /// naps".
  final bool pending;

  static Future<NapsData> load(LocalRepository repo, {String? want}) async {
    final days = await repo.availableDays();
    final day = pickDay(days, want, todayLabel()) ?? todayLabel();
    // Before the list: a review that lands in between is then in the list.
    final reviewQueued = await LocalDb.activityReviewQueued(day);
    final d = await repo.getDayNaps(day);
    final edits = await LocalDb.napEdits(day);
    var pending =
        reviewQueued && edits.any((r) => r['source'] != 'rejected');
    try {
      pending = pending || (await repo.pendingActivities()).any((s) =>
          s.kind == ActivityKind.nap &&
          dayLabelOf(DateTime.fromMillisecondsSinceEpoch(s.startTs * 1000)) ==
              day);
    } catch (_) {/* the list above says it could not load */}
    return NapsData(
      day: day,
      days: days,
      naps: [
        for (final n in (d['naps'] as List?) ?? const [])
          (n as Map).cast<String, dynamic>(),
      ],
      napMin: (d['nap_min'] as num?)?.round(),
      note: d['note'] as String?,
      judged: d['naps'] is List,
      rejected: [
        for (final r in edits)
          if (r['source'] == 'rejected') r,
      ],
      pending: pending,
    );
  }
}

class NapsScreen extends StatefulWidget {
  const NapsScreen({super.key, this.day});

  final String? day;

  @override
  State<NapsScreen> createState() => _NapsScreenState();
}

class _NapsScreenState extends DetailState<NapsScreen, NapsData>
    with RevisionReload {
  _NapsScreenState() : super('naps');

  /// A nap confirmed above lands in the day's list once its review has run.
  @override
  void reload() {
    if (handed == null && !_busy) load(LoadCause.background);
  }

  bool _busy = false;
  String? _failed;

  @override
  String? get initialDay => widget.day ?? todayLabel();
  @override
  String? resolvedDay(NapsData data) => data.day;
  @override
  Future<NapsData> read(LocalRepository repo) =>
      NapsData.load(repo, want: requestedDay);

  @override
  void showDay(String next) {
    _failed = null;
    super.showDay(next);
  }

  /// Write, force the day to derive again, then reload from what the engine
  /// produced — never from what this screen assumed. The re-derive catches its
  /// own throw and returns early when another one is already running, so an
  /// edit that changed nothing on disk is indistinguishable from one that
  /// worked unless the screen checks, which is what the comparison below is.
  Future<void> _edit(String day, Future<void> Function() write) async {
    if (_busy) return;
    // Read BEFORE the first await: the re-derive is the second half of every
    // edit, and reaching back through `context` for it after the write has
    // already suspended is exactly the disposed-widget case.
    final app = context.read<AppState>();
    setState(() {
      _busy = true;
      _failed = null;
    });
    // The day the write targets, not the day the screen shows by the time the
    // write runs: `_log` awaits a read first, and the user can step days in it.
    final editedDay = day;
    final before =
        model.last?.day == day ? model.last?.naps.map((n) => n['start']).toList() : null;
    String? failed;
    try {
      await write();
      await app.reanalyzeForNapEdit();
    } catch (e) {
      failed = '$e';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    if (!mounted || editedDay != requestedDay) return;
    // Only a completed read of the edited day can confirm the change. A
    // settings change can replace that read with one of its own; read again
    // until one of ours lands, while the screen stays on the edited day.
    var outcome = await load(LoadCause.filter);
    for (var tries = 0;
        outcome is RefreshSuperseded &&
            tries < 3 &&
            mounted &&
            editedDay == requestedDay;
        tries++) {
      outcome = await load(LoadCause.filter);
    }
    if (!mounted || editedDay != requestedDay) return;
    final reloaded = outcome is RefreshLoaded;
    final after = model.last?.naps.map((n) => n['start']).toList();
    if (failed != null || (reloaded && '$before' == '$after')) {
      final l = AppLocalizations.of(context);
      setState(() => _failed = failed ??
          l?.napsNotReanalysed ??
              'The day was not re-analysed — another analysis was already '
                  'running. Your edit is saved and will apply next time.');
    }
  }

  Future<void> _remove(String day, Map<String, dynamic> nap) => _edit(day, () async {
        // DB edit + Health delete in one critical section, so a concurrently
        // running per-day export cannot write this nap back after the delete.
        await HealthNapExporter.shared.synchronized(() async {
        final start = nap['start'] as int, end = nap['end'] as int;
        // Their own entry is DELETED; the detector's is SUPPRESSED. Storing a
        // rejection for something the user typed would leave two rows fighting
        // over the same afternoon, and re-logging it later would land on a
        // window that is still being suppressed.
        if (nap['source'] == 'manual') {
          await LocalDb.deleteNapEdit(day, start);
        } else {
          await LocalDb.putNapEdit(
              dayId: day, startTs: start, endTs: end, source: 'rejected');
        }
        // The window is no longer a confirmed nap, so its Apple Health
        // samples go too. A failed native delete is queued by the exporter
        // (health_nap_pending_deletes) and retried by the next per-day
        // export pass, so the false result needs no handling here.
        await HealthNapExporter.deleteExportedNap(
            startTs: start, endTs: end, dayId: day);
        });
      });

  Future<void> _restore(String day, int start, int end) async {
    // The hours may have been logged again since the removal. The nap itself
    // is still listed when the removal has not been re-analysed yet.
    if (_refuseOverlap(start, end, except: start)) return;
    await _edit(day, () async {
      await HealthNapExporter.shared.synchronized(() async {
        await LocalDb.deleteNapEdit(day, start);
        // "Put it back" restores the row as 'confirmed' — re-export it.
        await HealthNapExporter.exportNapRow(dayId: day, startTs: start);
      });
    });
  }

  /// Says why and returns true when the window overlaps a nap on this day.
  bool _refuseOverlap(int start, int end, {int? except}) {
    final others = [
      for (final n in model.last?.naps ?? const <Map<String, dynamic>>[])
        if (except == null || n['start'] != except) n,
    ];
    if (!napOverlapsExisting(start, end, others)) return false;
    setState(() => _failed = AppLocalizations.of(context)?.napsOverlap ??
        'That overlaps a nap already on this day. '
            'Remove that one first, rather than counting the same hour twice.');
    return true;
  }

  /// Two pickers on the day being shown. Deliberately not a duration: people
  /// remember when they lay down and when they got up, not how long it was.
  Future<void> _log(String day) async {
    final base = DateTime.tryParse(day);
    if (base == null) return;
    final l = AppLocalizations.of(context);
    final from = await showTimePicker(
      context: context,
      initialTime: const TimeOfDay(hour: 14, minute: 0),
      helpText: l?.napsFellAsleepHelp ?? 'WHEN YOU FELL ASLEEP',
    );
    if (from == null || !mounted) return;
    final to = await showTimePicker(
      context: context,
      initialTime: TimeOfDay(hour: (from.hour + 1) % 24, minute: from.minute),
      helpText: l?.napsWokeUpHelp ?? 'WHEN YOU WOKE UP',
    );
    if (to == null || !mounted) return;

    final start =
        DateTime(base.year, base.month, base.day, from.hour, from.minute);
    // An end at or before the start crossed midnight. `day + 1`, not a
    // Duration: this is calendar arithmetic over a possible DST boundary.
    var end = DateTime(base.year, base.month, base.day, to.hour, to.minute);
    if (!end.isAfter(start)) {
      end = DateTime(base.year, base.month, base.day + 1, to.hour, to.minute);
    }
    final s = start.millisecondsSinceEpoch ~/ 1000;
    final e = end.millisecondsSinceEpoch ~/ 1000;

    // Both refusals are the shared rules, not a second copy written here.
    if (!manualNapWindowIsValid(s, e)) {
      setState(() => _failed = l?.napsInvalidWindow ??
          'A nap is between 5 minutes and 3 hours. '
              'Anything longer is a sleep, and it belongs in the night where the '
              'stages can be read.');
      return;
    }
    if (!manualNapWindowHasEnded(
        e, DateTime.now().millisecondsSinceEpoch ~/ 1000)) {
      setState(() => _failed = l?.napsInFuture ??
          "That nap hasn't finished yet. Log it once you're awake.");
      return;
    }
    if (_refuseOverlap(s, e)) return;
    if (await LocalDb.napOverlapsMainSleep(s, e)) {
      if (!mounted) return;
      setState(() => _failed = l?.napsOverlapsSleep ??
          'That overlaps your main sleep, which already counts that time. '
              'Log only the part after you got up, or correct the night instead.');
      return;
    }
    if (!mounted) return;
    await _edit(day, () async {
      await HealthNapExporter.shared.synchronized(() async {
        await LocalDb.putNapEdit(
            dayId: day, startTs: s, endTs: e, source: 'manual');
        await HealthNapExporter.exportConfirmedNap(
            dayId: day, startTs: s, endTs: e);
      });
    });
  }

  // A judged day with one placeholder nap per nap the last day had, so the
  // naps card mounts with its rows (or the no-naps card on a first visit). No
  // time or length is carried over.
  @override
  NapsData shape(NapsData? last) => NapsData(
    day: todayLabel(),
    judged: true,
    naps: [
      for (var i = 0; i < (last?.naps.length ?? 0).clamp(0, 12); i++)
        {'start': 0, 'end': 0, 'duration_min': 0, 'source': 'auto'},
    ],
  );

  @override
  Widget detail(BuildContext c, NapsData? d) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    if (Shown.failed(c, model.key)) {
      return detailScaffold(c, l?.napsTitle ?? 'Naps', [
        const SizedBox(height: S.x4),
        StatusCard(
          l?.wellnessLoadFailedTitle ?? 'This could not be read',
          l?.wellnessLoadFailedBody ??
              'Nothing was deleted.',
          fix: l?.homeTryAgain ?? 'Try again',
          icon: LucideIcons.databaseZap,
          onFix: () => load(LoadCause.retry),
        ),
        // An edit can land on disk and then fail its re-read; what the edit
        // itself said still has to reach the screen.
        if (_failed != null) ...[
          const SizedBox(height: S.x3),
          StatusCard(l?.napsNotAppliedTitle ?? 'That has not been applied',
              _failed!,
              icon: LucideIcons.triangleAlert),
        ],
      ]);
    }
    return detailScaffold(c, l?.napsTitle ?? 'Naps', [
      const DetectedActivitiesScreen.inline(ActivityKind.nap),
      ...dayNavRow(requestedDay, model.last?.days ?? const [], showDay),
      detailBody(c, (d) {
        final day = d.day;
        return [
        if (!d.judged)
          // THE DETECTOR'S OWN REASON when it left one — 'too little 1 Hz data
          // to assess naps', 'nap detection failed for this day'. The sentence
          // below is only for a day that recorded no reason at all.
          StatusCard(
            l?.napsNoReadingTitle ?? 'No nap reading for this day',
            whyFromNote(d.note, unit: 'days') ??
                l?.napsNoReadingBody ??
                    'This day has not been checked for naps.',
            icon: LucideIcons.circleHelp,
          )
        else if (d.naps.isEmpty) ...[
          // The card above is asking about a nap on this day.
          if (!d.pending)
            StatusCard(
              l?.napsEmptyTitle ?? 'No naps on this day',
              l?.napsEmptyBody ??
                  'Nothing on this day was still enough, for long enough, with the '
                      'heart-rate dip that goes with sleeping through it.',
              icon: LucideIcons.sun,
            ),
        ] else ...[
          Surface(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (var i = 0; i < d.naps.length; i++) ...[
                  if (i > 0) ...[
                    const SizedBox(height: S.x3),
                    Divider(color: p.line, height: 1),
                    const SizedBox(height: S.x3),
                  ],
                  _nap(c, p, day!, d.naps[i]),
                ],
              ],
            ),
          ),
          if (d.napMin != null &&
              !VitalsOnlyMode.instance.hides('sleep_need')) ...[
            const SizedBox(height: S.x3),
            Text(
              // The number that MOVES, said plainly, because that is why the
              // edit is a recompute: these minutes come off tonight's sleep
              // need and your sleep debt one for one.
              day == todayLabel()
                  ? (l?.napsCountsToward(hm(d.napMin)) ??
                      '${hm(d.napMin)} of nap counts toward tonight’s sleep need.')
                  : (l?.napsCountedThatDay(hm(d.napMin)) ??
                      '${hm(d.napMin)} of nap counted toward that day’s sleep need.'),
              style: F.cap.copyWith(color: p.ink3, height: 1.5),
            ),
          ],
        ],
        if (_failed != null) ...[
          const SizedBox(height: S.x3),
          StatusCard(l?.napsNotAppliedTitle ?? 'That has not been applied',
              _failed!,
              icon: LucideIcons.triangleAlert),
        ],
        const SizedBox(height: S.x4),
        BigButton(
          _busy
              ? (l?.napsWorking ?? 'Working…')
              : (l?.napsLogANap ?? 'Log a nap'),
          icon: LucideIcons.plus,
          color: C.domHealth,
          onTap: _busy || day == null ? null : () => _log(day),
        ),
        const SizedBox(height: S.x3),
        const NapAutoLogRow(),
        if (d.rejected.isNotEmpty) ...[
          Section(
            l?.napsRemovedSection ?? 'Removed',
            Surface(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (final r in d.rejected) ...[
                    _besideOrBelow(
                      c,
                      Text(
                        '${clockOfTs(r['start_ts'] as num)} – '
                        '${clockOfTs(r['end_ts'] as num)}',
                        style: F.body.copyWith(color: p.ink2),
                      ),
                      Pressable(
                        onTap: _busy
                            ? null
                            : () => _restore(
                                day!,
                                (r['start_ts'] as num).toInt(),
                                (r['end_ts'] as num).toInt()),
                        semanticLabel:
                            l?.napsPutBackSemantic ?? 'Put this nap back',
                        child: Text(l?.napsPutBackLabel ?? 'Put it back',
                            style: F.cap.copyWith(
                                color: p.on(C.blue),
                                fontWeight: FontWeight.w600)),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          const SizedBox(height: S.x2),
          Text(
            l?.napsRemovalKept ??
                'A removal is kept as a window rather than an id, so it still '
                    'applies after the detector’s edges move.',
            style: F.cap.copyWith(color: p.ink3, height: 1.5),
          ),
        ],
      ];
      }),
    ]);
  }

  /// The action sits beside the text, and under it at big text, where a long
  /// label would otherwise take the width first.
  Widget _besideOrBelow(BuildContext c, Widget text, Widget action) =>
      bigText(c)
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [text, action])
          : Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Expanded(child: text),
              const SizedBox(width: S.x2),
              action,
            ]);

  Widget _nap(BuildContext c, P p, String day, Map<String, dynamic> nap) {
    final l = AppLocalizations.of(c);
    final mine = nap['source'] == 'manual';
    final mins = nap['duration_min'] as int?;
    final about = Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(
              '${clockOfTs(nap['start'] as num)} – '
              '${clockOfTs(nap['end'] as num)}',
              style: F.body.copyWith(color: p.ink, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: S.x1),
            Text(
              // A logged nap has no measured asleep/in-bed split, so it says
              // what it is instead of borrowing the detector's language.
              // `hm(null)` is the empty string, and a row whose only caption
              // is ' · detected' is the silent nothing this app does not do.
              mins == null
                  ? (mine
                      ? (l?.napsYouLoggedThis ?? 'You logged this')
                      : (l?.napsDetected ?? 'Detected'))
                  : (mine
                      ? (l?.napsLoggedWithMins(hm(mins)) ??
                          '${hm(mins)} · you logged this')
                      : (l?.napsDetectedWithMins(hm(mins)) ??
                          '${hm(mins)} asleep · detected')),
              style: F.cap.copyWith(color: p.ink3),
            ),
          ]);
    final action = Pressable(
          onTap: _busy
              ? null
              : () async {
                  if (mine &&
                      !await confirmRemove(c,
                          title: l?.napsDeleteConfirmTitle ?? 'Delete this nap?',
                          body: l?.napsDeleteConfirmBody ??
                              'It is removed from your naps, and from Health if sync is on. You can log it again.',
                          remove: l?.napsDeleteLabel ?? 'Delete')) {
                    return;
                  }
                  _remove(day, nap);
                },
          semanticLabel: mine
              ? (l?.napsDeleteSemantic ?? 'Delete this nap')
              : (l?.napsNotANapSemantic ?? 'This was not a nap'),
          child: Text(
              mine
                  ? (l?.napsDeleteLabel ?? 'Delete')
                  : (l?.napsNotANapLabel ?? 'Not a nap'),
              style: F.cap
                  .copyWith(color: p.on(C.blue), fontWeight: FontWeight.w600)),
        );
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: S.x1),
          child: Icon(mine ? LucideIcons.userCheck : LucideIcons.moon,
              size: 16, color: p.on(mine ? C.green : C.indigo)),
        ),
        const SizedBox(width: S.x3),
        Expanded(child: _besideOrBelow(c, about, action)),
      ],
    );
  }
}
