// Blood pressure from the user's own cuff, as the phone's health app handed
// it over (health_measurement_import.dart). The band does not measure blood
// pressure and this app never estimates it (issue #369): every number here is
// a cuff's, shown with the name of the app it came from. Each source is
// summarised on its own, never blended with another, and the app's own sleep
// and recovery for the same day sit beside a reading as context, not mixed
// in (from the band, or another wearable's data the app has for that day).

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../data/day_label.dart';
import '../../data/served_readiness.dart';
import '../../health/cuff_readings.dart';
import '../../l10n/app_localizations.dart';
import '../../l10n/date_text.dart';
import '../../l10n/decimal_text.dart';
import '../../state/clock_format.dart' show formatClockOf;
import '../../state/vitals_only.dart';
import '../ui2.dart';
import '../../theme/theme_switcher.dart' show themedRoute;
import 'home_screen.dart' show pad;

/// How far back the screen reads, the same window as the doctor report.
const int kCuffWindowDays = 90;

/// The app's own sleep and recovery for one day, shown beside that day's
/// readings.
typedef CuffSameDay = ({double? sleepH, double? recovery});

/// What the screen shows: the cuff readings of the window, newest first, and
/// the app's own numbers for the days they fall on.
class CuffBpData {
  const CuffBpData(this.readings, {this.sameDay = const {}});
  final List<CuffReading> readings;

  /// By day label (`yyyy-MM-dd`).
  final Map<String, CuffSameDay> sameDay;

  static Future<CuffBpData> load({DateTime? now}) async {
    final at = now ?? DateTime.now();
    final to = dayLabelOf(at);
    final from = dayLabelBefore(to, kCuffWindowDays - 1)!;
    final fromSec = localDayStartSec(from);
    final readings = await loadCuffReadings(
      from: fromSec == null
          ? DateTime(at.year, at.month, at.day - kCuffWindowDays)
          : DateTime.fromMillisecondsSinceEpoch(fromSec * 1000),
    );
    if (readings.isEmpty) return const CuffBpData([]);
    final days = {for (final r in readings) dayLabelOf(r.at)};
    final sleep = <String, double>{};
    final recovery = <String, double>{};
    try {
      for (final r in await servedOvernightRows('tst_min', from)) {
        final d = r['date'], v = r['value'];
        if (d is String && v is num && days.contains(d)) sleep[d] = v / 60;
      }
      // Settings › Vitals only: no scores, here as everywhere else.
      if (!await VitalsOnlyMode.stored()) {
        for (final r in await servedReadinessRows(from)) {
          final d = r['date'], v = r['value'];
          if (d is String && v is num && days.contains(d)) {
            recovery[d] = v.toDouble();
          }
        }
      }
    } catch (_) {
      // The same-day context is optional; the cuff readings still show.
    }
    return CuffBpData(
      readings,
      sameDay: {
        for (final d in days)
          if (sleep[d] != null || recovery[d] != null)
            d: (sleepH: sleep[d], recovery: recovery[d]),
      },
    );
  }
}

String _when(DateTime d, AppLocalizations? l) =>
    '${localizedDate(d, l?.localeName ?? 'en')}, ${formatClockOf(d)}';

String _mm(double? v) => v == null ? '–' : v.round().toString();

// ═══════════════════ entry card (Health overview) ═══════════════════

/// The Health-overview door to [BloodPressureScreen]. Builds nothing until a
/// cuff reading exists in the window: there is no blood pressure to show
/// without one, and the band cannot supply it.
class CuffBpEntryCard extends StatefulWidget {
  const CuffBpEntryCard({super.key, this.loader = CuffBpData.load});

  /// Swappable for tests.
  final Future<CuffBpData> Function() loader;

  @override
  State<CuffBpEntryCard> createState() => _CuffBpEntryCardState();
}

class _CuffBpEntryCardState extends State<CuffBpEntryCard> with RevisionReload {
  CuffReading? _latest;

  /// The read failed and there was no card to keep: shown as a retryable
  /// error rather than as no card, which would look like no readings.
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  /// An import or a delete ticks the revision: read again, so the card
  /// appears, changes or goes without leaving the tab.
  @override
  void reload() => _load();

  Future<void> _load() async {
    final t = beginRead(#cuff);
    try {
      final d = await widget.loader();
      if (stillNewest(#cuff, t)) {
        setState(() {
          _latest = d.readings.isEmpty ? null : d.readings.first;
          _failed = false;
        });
      }
    } catch (_) {
      // A failed read keeps what the card showed: hiding it would say the
      // readings are gone, and the screen behind it reports the failure.
      // With nothing to keep, the card says the read failed and retries.
      if (stillNewest(#cuff, t) && _latest == null) {
        setState(() => _failed = true);
      }
    }
  }

  @override
  Widget build(BuildContext c) {
    final r = _latest;
    final l = AppLocalizations.of(c);
    if (r == null && _failed) {
      return Padding(
        padding: const EdgeInsets.only(bottom: S.x3),
        child: ActionCard(
          l?.bpTitle ?? 'Blood pressure',
          l?.bpLoadFailed ?? 'Could not read the blood pressure readings.',
          l?.healthTryAgain ?? 'Try again',
          LucideIcons.gauge,
          C.domHealth,
          onTap: _load,
        ),
      );
    }
    if (r == null) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: S.x3),
      child: ActionCard(
        l?.bpTitle ?? 'Blood pressure',
        l?.bpEntryMeta(r.label, r.source) ?? '${r.label} mmHg · ${r.source}',
        l?.bpOpen ?? 'Open',
        LucideIcons.gauge,
        C.domHealth,
        onTap: () async {
          await Navigator.of(c).push(
            themedRoute(
              (_) => BloodPressureScreen(loader: widget.loader),
              name: 'BloodPressureScreen',
            ),
          );
          if (mounted) await _load();
        },
      ),
    );
  }
}

// ═══════════════════ screen ═══════════════════

class BloodPressureScreen extends StatefulWidget {
  const BloodPressureScreen({super.key, this.loader = CuffBpData.load});

  /// Swappable for tests.
  final Future<CuffBpData> Function() loader;

  @override
  State<BloodPressureScreen> createState() => _BloodPressureScreenState();
}

class _BloodPressureScreenState extends State<BloodPressureScreen>
    with RevisionReload {
  CuffBpData? _data;

  /// The last read threw: said as such, never shown as "no readings".
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    // Vitals only hides recovery: read again when it is switched.
    VitalsOnlyMode.instance.addListener(_load);
    _load();
  }

  @override
  void dispose() {
    VitalsOnlyMode.instance.removeListener(_load);
    super.dispose();
  }

  @override
  void reload() => _load();

  Future<void> _load() async {
    final t = beginRead(#cuff);
    try {
      final d = await widget.loader();
      if (stillNewest(#cuff, t)) {
        setState(() {
          _data = d;
          _failed = false;
        });
      }
    } catch (_) {
      if (stillNewest(#cuff, t)) setState(() => _failed = true);
    }
  }

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final d = _data;
    return Scaffold(
      backgroundColor: p.bg,
      appBar: AppBar(
        backgroundColor: p.bg,
        title: Text(l?.bpTitle ?? 'Blood pressure'),
      ),
      body: ListView(
        padding: pad,
        children: [
          Text(
            l?.bpAbout ??
                'From your blood-pressure monitor, through the phone\'s '
                    'health app. The band does not measure blood pressure. '
                    'Each app\'s readings are shown on their own, never '
                    'combined.',
            style: F.cap.copyWith(color: p.ink3),
          ),
          if (_failed) ...[
            const SizedBox(height: S.x4),
            StatusCard(
              l?.bpLoadFailed ?? 'Could not read the blood pressure readings.',
              l?.bpLoadFailedWhy ??
                  'They are still stored. Try reading them again.',
              icon: LucideIcons.triangleAlert,
              fix: l?.healthTryAgain ?? 'Try again',
              onFix: _load,
            ),
          ] else if (d != null && d.readings.isEmpty) ...[
            const SizedBox(height: S.x4),
            StatusCard(
              l?.bpEmpty ?? 'No readings in the last 90 days.',
              l?.bpEmptyWhy ??
                  'Readings from your monitor show up here once you bring '
                      'them in under From your phone.',
              icon: LucideIcons.gauge,
            ),
          ],
          if (!_failed && d != null && d.readings.isNotEmpty) ...[
            Section(
              l?.bpBySource ?? 'By source',
              Surface(
                pad: const EdgeInsets.symmetric(vertical: S.x1),
                child: Column(
                  children: [
                    for (final (i, s) in summarizeCuffReadings(
                      d.readings,
                    ).indexed) ...[
                      if (i > 0) Divider(color: p.line, height: 1),
                      _SourceRow(s),
                    ],
                  ],
                ),
              ),
            ),
            Section(
              l?.bpReadings ?? 'Last 90 days',
              Surface(
                pad: const EdgeInsets.symmetric(vertical: S.x1),
                child: Column(
                  children: [
                    for (final (i, r) in d.readings.indexed) ...[
                      if (i > 0) Divider(color: p.line, height: 1),
                      CuffReadingRow(
                        reading: r,
                        sameDay: d.sameDay[dayLabelOf(r.at)],
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _SourceRow extends StatelessWidget {
  const _SourceRow(this.s);
  final CuffSummary s;

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final mean = '${_mm(s.meanSystolic)}/${_mm(s.meanDiastolic)}';
    final sys = '${_mm(s.minSystolic)}–${_mm(s.maxSystolic)}';
    final dia = '${_mm(s.minDiastolic)}–${_mm(s.maxDiastolic)}';
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: S.x4, vertical: S.x3),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(s.source, style: F.body.copyWith(color: p.ink)),
          const SizedBox(height: S.x1),
          Text(
            l?.bpSourceLine(s.count, mean) ??
                'Readings: ${s.count} · average $mean mmHg',
            style: F.cap.copyWith(color: p.ink2),
          ),
          Text(
            l?.bpRange(sys, dia) ?? 'Range: systolic $sys, diastolic $dia',
            style: F.cap.copyWith(color: p.ink3),
          ),
        ],
      ),
    );
  }
}

/// One cuff reading: the value, when, which app, and the app's own sleep and
/// recovery for that day when it has them.
class CuffReadingRow extends StatelessWidget {
  const CuffReadingRow({super.key, required this.reading, this.sameDay});
  final CuffReading reading;
  final CuffSameDay? sameDay;

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final r = reading;
    final b = sameDay;
    final context = [
      if (b?.sleepH case final h?)
        l?.bpBandSleep(displayFixed(h, 1)) ??
            'Sleep ${displayFixed(h, 1)} h',
      if (b?.recovery case final v?)
        l?.bpBandRecovery(v.round().toString()) ?? 'Recovery ${v.round()}',
    ];
    // The value on its own line, the details under it: at the largest text
    // sizes a value beside two lines of details does not fit a phone's width.
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: S.x4, vertical: S.x3),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: S.x1,
            crossAxisAlignment: WrapCrossAlignment.end,
            children: [
              Text(r.label, style: F.n24.copyWith(color: p.ink)),
              Padding(
                padding: const EdgeInsets.only(bottom: 3),
                child: Text(
                  l?.bpUnit ?? 'mmHg',
                  style: F.cap.copyWith(color: p.ink3),
                ),
              ),
            ],
          ),
          const SizedBox(height: S.x1),
          Text(
            '${_when(r.at, l)} · ${r.source}',
            style: F.cap.copyWith(color: p.ink3),
          ),
          if (context.isNotEmpty) ...[
            const SizedBox(height: S.x1),
            Text(
              l?.bpSameDay(context.join(' · ')) ??
                  'Same day: ${context.join(' · ')}',
              style: F.cap.copyWith(color: p.ink2),
            ),
          ],
        ],
      ),
    );
  }
}
