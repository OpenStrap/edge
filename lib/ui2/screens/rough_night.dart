// A rough night, and the one question the app cannot answer for itself.
//
// READ THE REFUSAL THIS WORKS INSIDE before changing anything here. It is
// written at the top of `analytics human/event_detection.dart` and it has three
// parts: the nocturnal signature is not specific (alcohol, a late meal, early
// illness, the luteal phase and a hot bedroom all look alike); there are no
// labels to train on; and a wrong "looks like a drinking night" is an
// accusation on a phone somebody else can see.
//
// The first two are answered by asking instead of guessing. On the third the
// owner has ruled (2026-12-24): the card may ask "Had a drink last night?" and,
// after a yes, show what moved. What still holds: the app ASKS and never
// asserts, and nothing about alcohol goes into a notification or onto Home.
//
//   · THE STATE is a measurement and ships like any other. It says the night
//     was harder than this person's own nights and names WHICH measurements
//     moved. No cause, no score, no probability.
//   · THE DRINK QUESTION is asked only on a settled night whose skin
//     temperature was read and did NOT rise. A rise looks like illness, and a
//     missing reading is not "no rise". See [roughNightDrink].
//   · THE OPEN QUESTION behind "Tell it what happened" is opt-in, by a tap that
//     names nothing. It is what every other night gets, and what is left after
//     a "No".
//
// `alcoholNightFlag` IS NOT CALLED and must not be. What is called is
// [ana.roughNight], the one function that file says may ship — for its
// descriptor and nothing else. The four signs it counts are counted here from
// the four published nightly series, MDC-gated exactly the way the classifier
// gates them, because `roughNight` is a function of the sign COUNT and nothing
// else in `EventState` reaches this file.
//
// `NightSignature` is not used either. It may only exist as a REPLACEMENT for
// `multivariateAnomaly`, and that detector is live in the crossday rollup.
//
// One card per night, always: when this fires it REPLACES the "Sleeping heart
// rate ran high" card in `sleep_detail._unusual` rather than stacking on it.
// Two cards about one night are two observations as far as the reader can tell.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:openstrap_analytics/onehz.dart' as ana;
import 'package:provider/provider.dart';

import '../../ai/briefing.dart' show BriefingStore;
import '../../ai/journal_ai.dart' show kJournalPresetTags;
import '../../l10n/app_localizations.dart';
import '../../l10n/decimal_text.dart' show displayFixed;
import '../../l10n/display_text.dart';
import '../../data/day_label.dart' show todayLabel;
import '../../data/db.dart';
import '../../data/journal_fields.dart' show formatMinuteOfDay;
import '../../data/local_repository.dart';
import '../../state/app_state.dart';
import '../../state/prefs.dart';
import '../ui2.dart';
import 'journal_compose.dart';

/// Nights of the user's own record before any sign may fire. Matches
/// `alcoholNightFlag`'s own floor — below it the MAD of four nights is noise
/// with a scale attached.
const int kRoughNightMinNights = 7;

/// How far back the personal window reaches. Same 28 as the rest of Sleep.
const int kRoughNightWindow = 28;

/// A session ending at or after this local hour counts as late. Not a claim
/// about training — it is the hour past which the app can SAY something rather
/// than ask it.
///
/// ponytail: a flat 19:00 rather than "within N hours of sleep onset". Onset is
/// only trustworthy on a user-set window; swap it in if that changes.
const int kLateTrainingHour = 19;

/// Whether the attribution half has ever been asked for.
/// 'unset' (never asked) · 'on' (revealed, stays revealed) · 'never' (declined
/// for good — the reveal action stops being offered).
const String kRoughNightAsk = 'rough_night.ask';

/// The night the card was last dismissed on, so it does not come back.
const String kRoughNightDismissed = 'rough_night.dismissed';

/// The last night the drink question was answered "No" for. A yes needs no key:
/// it is the `alcohol` tag in the journal.
const String kRoughNightNoDrink = 'rough_night.no_drink';

/// What the card does about a drink on this night.
/// [none] is a night the question does not fit. [unread] is one it fits whose
/// journal could not be read: the same plain card, but worth reading again.
/// [ask] asks, [yes] shows what moved.
enum RoughNightDrink { none, unread, ask, yes }

/// Which of the four a night gets. [tempRose] is null when the skin
/// temperature could not be judged, [logged] is null when the journal could not
/// be read.
RoughNightDrink roughNightDrink({
  required bool settled,
  required bool? tempRose,
  required bool? logged,
}) {
  if (!settled || tempRose != false) return RoughNightDrink.none;
  if (logged == null) return RoughNightDrink.unread;
  return logged ? RoughNightDrink.yes : RoughNightDrink.ask;
}

/// One measurement that moved: its `metric_series` key, the night's value and
/// the centre of this person's own nights it was judged against.
typedef RoughNightShift = ({String key, double value, double usual});

/// The four nightly series the signature is built from, and the ONLY four.
/// Keys are `metric_series` keys, read as published — nothing is recomputed
/// here.
const _kRhr = 'rhr', _kRmssd = 'rmssd';
const _kDip = 'dip_pct', _kTempZ = 'skin_temp_z';

/// One night against the user's own window.
@immutable
class RoughNight {
  const RoughNight({
    required this.day,
    required this.signs,
    required this.descriptor,
    required this.moved,
    required this.knows,
    this.illnessFlagged = false,
    this.shifts = const [],
    this.drink = RoughNightDrink.none,
    this.revision,
  });

  final String day;

  /// How many of {RHR up, RMSSD down, HR dip blunted, skin temp up} cleared
  /// their minimal detectable change. Never rendered as a number — a count of
  /// signs printed on a card is a severity score with the word filed off.
  final int signs;

  /// [ana.roughNight]'s own words. Never retyped in this file.
  final String descriptor;

  /// Which measurements moved, in plain names, for the sentence under the
  /// headline. Order is the order they are counted in.
  final List<String> moved;

  /// What the app already knows about this night and therefore STATES rather
  /// than asks. Each is one finished sentence.
  final List<String> knows;

  /// Whether the illness watch already flagged this night — set alongside the
  /// matching sentence in [knows], and read here rather than by matching
  /// English words inside a sentence that is localized. See [ask].
  final bool illnessFlagged;

  /// The numbers behind [moved], in the same order.
  final List<RoughNightShift> shifts;

  final RoughNightDrink drink;

  /// [_Answers.revision] when this read began. A card holding an older one reads
  /// the drink again. Null on a fixture, which stands as it is.
  final int? revision;

  bool get rough => signs >= 2;

  /// Tags worth offering, once attribution is opted into: the shared preset
  /// vocabulary minus anything already answered. `poor sleep` never appears —
  /// this card IS the sleep measurement, and asking the user to confirm it is
  /// asking them to grade the sensor.
  List<String> get ask => [
    for (final t in kJournalPresetTags)
      if (t != 'poor sleep' && !(t == 'sick' && illnessFlagged)) t,
  ];
}

/// Count the MDC-gated signs for [day] against the nights before it.
///
/// Pure, and the whole of the detection. [series] is keyed by `metric_series`
/// key then by date — exactly the shape [loadRoughNight] reads. Returns null
/// when the personal window is too short for the core pair to be gated at all,
/// which is an absence and never a zero.
///
/// The gates are `robustBaseline` (median + MAD) and `mdc` (1.96·√2·scale) from
/// the published foundations, the same two `alcoholNightFlag` uses. A sign that
/// cannot clear its own minimal detectable change does not count, and a
/// degenerate scale yields no MDC and therefore no sign — never a claim.
///
/// `tempRose` is null when the night has no skin temperature, or too few nights
/// behind it to say whether it rose.
({
  int signs,
  List<String> moved,
  List<RoughNightShift> shifts,
  bool? tempRose,
})? roughNightSignCount(
  String day,
  Map<String, Map<String, double>> series, {
  int minNights = kRoughNightMinNights,
  int window = kRoughNightWindow,
  AppLocalizations? l,
}) {
  /// The [window] most recent values for [key] strictly BEFORE [day]. Strictly:
  /// a night compared against a window containing itself pulls its own baseline
  /// toward it and can never look unusual.
  List<double> history(String key) {
    final m = series[key];
    if (m == null) return const [];
    final days = m.keys.where((d) => d.compareTo(day) < 0).toList()..sort();
    final from = days.length > window ? days.length - window : 0;
    return [for (final d in days.sublist(from)) m[d]!];
  }

  double? tonight(String key) => series[key]?[day];

  final moved = <String>[];
  final shifts = <RoughNightShift>[];

  /// Did tonight's [key] sit [dir]·MDC away from the centre of its history?
  /// +1 = higher than usual is the sign, −1 = lower than usual is. Null when
  /// that cannot be judged. One that fired is noted in [shifts].
  bool? fired(String key, int dir) {
    final v = tonight(key), hist = history(key);
    if (v == null || hist.length < minNights) return null;
    final b = ana.robustBaseline(hist, minValid: minNights);
    final m = ana.mdc(b);
    if (m == null || b.center == null) return null;
    if ((v - b.center!) * dir <= m) return false;
    shifts.add((key: key, value: v, usual: b.center!));
    return true;
  }

  final rhr = tonight(_kRhr), rmssd = tonight(_kRmssd);
  final rhrHist = history(_kRhr), rmssdHist = history(_kRmssd);
  // The core pair decides whether the night is decidable at all. Without both
  // series past the floor there is no state to report, only a shorter record.
  if (rhr == null ||
      rmssd == null ||
      rhrHist.length < minNights ||
      rmssdHist.length < minNights) {
    return null;
  }

  var signs = 0;
  if (fired(_kRhr, 1) == true) {
    signs++;
    moved.add(l?.roughNightSignRhr ?? 'your resting heart rate ran higher');
  }
  if (fired(_kRmssd, -1) == true) {
    signs++;
    moved.add(l?.roughNightSignHrv ?? 'your HRV ran lower');
  }
  if (fired(_kDip, -1) == true) {
    signs++;
    moved.add(
      l?.roughNightSignDip ??
          'your heart rate dropped less overnight than it usually does',
    );
  }
  final tempRose = fired(_kTempZ, 1);
  if (tempRose == true) {
    signs++;
    moved.add(l?.roughNightSignTemp ?? 'your skin ran warmer');
  }
  return (signs: signs, moved: moved, shifts: shifts, tempRose: tempRose);
}

/// The journal day each [picked] tag is stored on when given as the cause of
/// the night ending the morning of [day], grouped by that day.
///
/// The correlation engine reads a tag dated D against the night that follows
/// it for behaviour tags (alcohol, a late meal, caffeine...) and against the
/// night already over for retrospective ones (sick, stress). Writing every
/// pick on [day] would credit the behaviour to the next night instead of this
/// one, so each tag goes where the engine will look for it.
Map<String, List<String>> roughNightTagDays(
  String day,
  Iterable<String> picked,
) {
  final out = <String, List<String>>{};
  for (final t in picked) {
    (out[ana.journalTagDayForNight(day, t) ?? day] ??= []).add(t);
  }
  return out;
}

/// When the last session that ran late into the evening BEFORE [day]'s night
/// ended, or null. [day]'s night is the one that ended that morning, so it
/// started the previous evening: only a session that began that previous
/// calendar day and finished from [kLateTrainingHour] on (past midnight
/// included) came before it. One from [day] itself came after the night it
/// would be blamed for.
DateTime? lateTrainingEnd(String day, List<Map<String, Object?>> sessions) {
  final d = DateTime.parse(day);
  final dayBefore = DateTime(d.year, d.month, d.day - 1);
  final lateFrom = DateTime(d.year, d.month, d.day - 1, kLateTrainingHour);
  DateTime? latest;
  for (final s in sessions) {
    final start = s['start_ts'], end = s['end_ts'];
    if (start is! num || end is! num) continue;
    final began = DateTime.fromMillisecondsSinceEpoch(start.toInt() * 1000);
    if (began.isBefore(dayBefore) || !began.isBefore(d)) continue;
    final t = DateTime.fromMillisecondsSinceEpoch(end.toInt() * 1000);
    if (!t.isBefore(lateFrom) && (latest == null || t.isAfter(latest))) {
      latest = t;
    }
  }
  return latest;
}

/// Read [day]'s state, plus everything the app can state about it instead of
/// asking. Null whenever there is no card to show — a short record, a night
/// that was ordinary, or a night this screen has no business commenting on.
///
/// FOUR indexed series reads, one session-range read and a few read-seam calls,
/// no compute. `getToday` is asked only whether today's night has settled:
/// [day] is passed in because the caller already knows which night it is
/// looking at.
Future<RoughNight?> loadRoughNight(
  LocalRepository repo,
  String day, {
  BuildContext? c,
  DateTime? now,
  bool cycle = true,
}) async {
  final l = c == null ? null : AppLocalizations.of(c);
  final revision = _answers.revision;
  // MEASURED ONLY. This is a detection, not a chart: the night is called
  // rough by comparing it against the spread of the days behind it, and a
  // day another vendor's algorithm derived is not the same measurement.
  // A picture may splice two algorithms; a statistic may not.
  //
  // Read ONCE for all four series rather than passing `measuredOnly: true`
  // four times: that flag inlines the mask as a subquery whose expensive half
  // is a LIKE over whole `day_result` bundles, so four series meant four full
  // scans of the user's history for one answer (see LocalDb.importedDates).
  final imported = await LocalDb.importedDates();
  final series = <String, Map<String, double>>{};
  for (final key in const [_kRhr, _kRmssd, _kDip, _kTempZ]) {
    series[key] = {
      for (final r in await LocalDb.metricSeries(key))
        if (r['date'] is String &&
            r['value'] is num &&
            !imported.contains(r['date']))
          r['date'] as String: (r['value'] as num).toDouble(),
    };
  }
  final counted = roughNightSignCount(day, series, l: l);
  if (counted == null || counted.signs < 2) return null;

  final knows = <String>[];

  // LATE TRAINING — the app has the end time, so it says it.
  try {
    final d = DateTime.parse(day);
    final latest = lateTrainingEnd(
      day,
      await LocalDb.sessionsInRange(
        DateTime(d.year, d.month, d.day - 1).millisecondsSinceEpoch ~/ 1000,
        d.millisecondsSinceEpoch ~/ 1000,
      ),
    );
    if (latest != null) {
      final at = formatMinuteOfDay(latest.hour * 60 + latest.minute);
      knows.add(
        l?.roughNightLateTraining(at) ??
            'You trained until $at, which often does this on its own.',
      );
    }
  } catch (_) {/* a knowable that could not be read is simply not stated */}

  // ILLNESS — the same night's CUSUM state, from the rollup that already ran.
  var illnessFlagged = false;
  try {
    final recent = (await repo.getInsights())['recent'];
    if (recent is List) {
      for (final r in recent) {
        if (r is Map && r['date'] == day && r['illness'] == true) {
          illnessFlagged = true;
          knows.add(
            l?.roughNightIllness ??
                'Your resting heart rate flagged this night too: recent nights add up to a rise above your usual. Not a diagnosis.',
          );
          break;
        }
      }
    }
  } catch (_) {/* the rollup fails closed; so does this */}

  // LUTEAL PHASE of TODAY, which is one of the reasons the host offers this
  // card for last night alone.
  if (cycle) {
    try {
      final today = ana.cycleDayOf(todayLabel());
      final v = (await repo.getCycle()).view(today);
      // Null unless her cycles are natural, and null once her period is late.
      final ovulation = v.ovulation;
      if (v.log.periods.length > 1 &&
          ovulation != null &&
          today > ovulation.day + 1 &&
          v.kindOf(today) != ana.CycleDayKind.period) {
        knows.add(
          l?.roughNightLuteal ??
              'You are in the luteal phase, which lifts resting heart rate and '
                  'skin temperature by itself.',
        );
      }
    } catch (_) {/* nothing logged */}
  }

  // WARM ROOM — only when the temp sign is one of the ones that fired. The
  // channel is relative ADC, so this is "warmer than your usual", never a
  // temperature.
  if (counted.tempRose == true) {
    knows.add(
      l?.roughNightWarmRoom ??
          'Your skin ran warmer than your usual — a warm room does this too.',
    );
  }

  // A DRINK. Settled by the same rule Home holds this night back on. Anything
  // that could not be read leaves the question unasked.
  var settled = false;
  try {
    settled = day != todayLabel(now) ||
        ((await repo.getToday())['status'] as Map?)?['overnight_state'] ==
            'ready';
  } catch (_) {/* not known to be settled is not settled */}
  final logged = await _drinkLogged(repo, day);

  return RoughNight(
    day: day,
    signs: counted.signs,
    shifts: counted.shifts,
    drink: roughNightDrink(
      settled: settled,
      tempRose: counted.tempRose,
      logged: logged,
    ),
    revision: revision,
    // The descriptor is [ana.roughNight]'s, reached through the struct it
    // takes. Every other field is inert: `roughNight` reads `signsPresent` and
    // nothing else, and the hypothesis band is fixed to 'none' because no
    // hypothesis was formed — the classifier never ran.
    descriptor:
        ana
            .roughNight(
              ana.EventState(
                state: '',
                alcoholHypothesisBand: 'none',
                rhrDelta: 0,
                rmssdDelta: 0,
                rhrZ: null,
                rmssdZ: null,
                signsPresent: counted.signs,
                ambiguous: false,
              ),
            )
            .value!
            .descriptor,
    moved: counted.moved,
    knows: knows,
    illnessFlagged: illnessFlagged,
  );
}

/// Whether the journal holds a drink on the evening before the night of [day],
/// as the tag or as units. Null when it could not be read.
Future<bool?> _drinkLogged(LocalRepository repo, String day) async {
  try {
    final evening = ana.journalTagDayForNight(day, 'alcohol') ?? day;
    final tagged = (await repo.getJournal(range: '30d')).any(
      (e) =>
          e['date'] == evening &&
          ((e['tags'] as List?)?.contains('alcohol') ?? false),
    );
    return tagged ||
        ((await repo.getJournalMetrics(evening))['alcohol_units']?.value ?? 0) >
            0;
  } catch (_) {
    return null;
  }
}

/// The one save a rough-night card can be running, for the whole app: the Sleep
/// tab and a pushed Sleep detail can both hold a card for the same night.
///
/// It keeps no answers. A yes is the journal's and a no is the prefs', and every
/// card reads them there again when [revision] moves.
class _Answers extends ChangeNotifier {
  bool _busy = false;
  bool get busy => _busy;

  /// Moves whenever something was written.
  int revision = 0;

  /// The night whose last save failed, and whether part of it was written.
  ({String day, bool partial})? _failed;
  ({String day, bool partial})? failedFor(String day) =>
      _failed?.day == day ? _failed : null;

  /// The night a "No" is being stored for. The prefs cache shows a value before
  /// the phone has taken it, so until then it is not an answer.
  String? _storingNo;

  bool saidNo(String day) =>
      _storingNo != day && Prefs.getString(kRoughNightNoDrink, '') == day;

  Future<bool> sayNo(String day) => _save(day, (_) async {
        _storingNo = day;
        try {
          if (await Prefs.setStringAcked(kRoughNightNoDrink, day)) return;
          // The cache keeps a refused value. What the phone holds decides.
          await Prefs.reload();
          if (Prefs.getString(kRoughNightNoDrink, '') != day) {
            throw StateError('the answer was not stored');
          }
        } finally {
          _storingNo = null;
        }
      });

  Future<bool> tag(String day, LocalRepository? repo, Set<String> picked) =>
      _save(day, (wrote) => _writeTags(repo, day, {...picked}, wrote));

  /// The journal may have been edited somewhere else.
  void changed() {
    revision++;
    notifyListeners();
  }

  /// Whether [write] ran and finished. False without running it while another
  /// save is on its way.
  Future<bool> _save(
    String day,
    Future<void> Function(VoidCallback wrote) write,
  ) async {
    if (_busy) return false;
    _busy = true;
    _failed = null;
    notifyListeners();
    var partial = false;
    try {
      await write(() => partial = true);
      revision++;
      return true;
    } catch (_) {
      _failed = (day: day, partial: partial);
      if (partial) revision++;
      return false;
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  /// Writes the [picked] tags onto the night of [night], MERGED into whatever
  /// was already logged.
  ///
  /// Each tag lands on the day [roughNightTagDays] picks for it — behaviour
  /// tags on the evening before, so they pair with this night and not the next.
  /// `postJournal` replaces the row's whole tag set, so each stored day is read
  /// first — the same read-merge the compose screen does. Nothing numeric is
  /// written: the card asked whether, not how much, and a quantity nobody gave
  /// is a fabricated one. "Add how much" leads to the editor that does ask.
  Future<void> _writeTags(
    LocalRepository? repo,
    String night,
    Set<String> picked,
    VoidCallback wrote,
  ) async {
    if (repo == null) throw StateError('no repository');
    final byDay = roughNightTagDays(night, picked);
    final rows = <String, Map<String, dynamic>>{};
    for (final e in await repo.getJournal(range: '30d')) {
      final d = e['date'];
      if (d is String && byDay.containsKey(d)) rows[d] = e;
    }
    for (final MapEntry(key: day, value: tagged) in byDay.entries) {
      final row = rows[day];
      final tags = <String>{
        ...?(row?['tags'] as List?)?.map((t) => t.toString()),
        ...tagged,
      };
      await repo.postJournal(
        day,
        tags.toList(),
        (row?['note'] as String?) ?? '',
      );
      wrote();
      BriefingStore.markJournalDone(day);
    }
  }
}

final _answers = _Answers();

/// The card, and the tap that reveals the question.
///
/// Dismissible, and dismissal is remembered per night so it never comes back.
/// Nothing about the dismissal is written to the journal: a user who said
/// nothing has told us nothing, and a "declined" row is a label they did not
/// give.
class RoughNightCard extends StatefulWidget {
  const RoughNightCard({
    super.key,
    required this.night,
    this.onDismiss,
    this.ask,
  });

  final RoughNight night;

  /// Called after a dismissal or a save, so the host can drop the card.
  final VoidCallback? onDismiss;

  /// Force the opt-in state instead of reading the stored one — the gallery
  /// and the sweeps need every state on screen at once, the same way every
  /// other component here takes its state as a fixture.
  final String? ask;

  @override
  State<RoughNightCard> createState() => _RoughNightCardState();
}

class _RoughNightCardState extends State<RoughNightCard> {
  final _picked = <String>{};
  late String _ask = widget.ask ?? Prefs.getString(kRoughNightAsk, 'unset');

  /// The drink as this card last read it from the journal, once it has had to.
  RoughNightDrink? _reread;
  bool _reading = false;
  int _token = 0;
  int _seen = _answers.revision;

  /// A night that does not fit the question has no drink to read.
  RoughNightDrink get _drink => widget.night.drink == RoughNightDrink.none
      ? RoughNightDrink.none
      : _reread ?? widget.night.drink;

  bool get _locked => _answers.busy || _reading;

  @override
  void initState() {
    super.initState();
    _answers.addListener(_onAnswers);
    if (_stale) _read();
  }

  @override
  void dispose() {
    _answers.removeListener(_onAnswers);
    super.dispose();
  }

  @override
  void didUpdateWidget(RoughNightCard old) {
    super.didUpdateWidget(old);
    if (identical(widget.night, old.night)) return;
    // The new night brings its own reading, so one still running is dropped.
    _token++;
    _reading = false;
    if (widget.night.day != old.night.day || !_stale) _reread = null;
    if (_stale) _read();
  }

  /// Something was written after this night's own read began.
  bool get _stale =>
      widget.night.revision != null &&
      widget.night.revision != _answers.revision;

  void _onAnswers() {
    if (_seen != _answers.revision) _read();
    setState(() {});
  }

  Future<void> _read() async {
    _seen = _answers.revision;
    final repo = context.read<AppState?>()?.repo;
    if (repo == null || widget.night.drink == RoughNightDrink.none) return;
    final token = ++_token;
    _reading = true;
    final logged = await _drinkLogged(repo, widget.night.day);
    if (!mounted || token != _token) return;
    setState(() {
      _reading = false;
      _reread = roughNightDrink(settled: true, tempRose: false, logged: logged);
    });
  }

  /// "Do not ask again" tapped on this card, so it can still be taken back.
  bool _justDeclined = false;

  void _setAsk(String v) {
    Prefs.setString(kRoughNightAsk, v);
    setState(() => _ask = v);
  }

  /// The host drops whatever night it is showing, so it is only told while that
  /// is still [day].
  void _dismiss(String day) {
    Prefs.setString(kRoughNightDismissed, day);
    if (mounted && widget.night.day == day) widget.onDismiss?.call();
  }

  /// Both journal saves end here: the reminders read what was logged.
  /// [done] is given the night that was saved, which may have left the screen.
  Future<void> _log(Set<String> picked, [void Function(String day)? done]) async {
    final app = context.read<AppState>();
    final day = widget.night.day;
    if (!await _answers.tag(day, app.repo, picked)) return;
    if (mounted) unawaited(app.refreshAiReminders());
    done?.call(day);
  }

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final n = widget.night;
    final drank = _drink == RoughNightDrink.yes;
    final asking = _drink == RoughNightDrink.ask &&
        _ask != 'never' &&
        !_answers.saidNo(n.day);

    return Surface(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(LucideIcons.moonStar, size: 18, color: p.on(C.indigo)),
              const SizedBox(width: S.x3),
              Expanded(
                child: Text(
                  l?.roughNightDefaultHeadline ?? 'A rougher night than usual',
                  style: F.head.copyWith(
                    color: p.ink,
                    fontWeight: FontWeight.w600,
                    height: 1.3,
                  ),
                ),
              ),
              const SizedBox(width: S.x2),
              Pressable(
                semanticLabel: l?.roughNightDismiss ?? 'Dismiss',
                onTap: () => _dismiss(n.day),
                child: Icon(LucideIcons.x, size: 16, color: p.ink3),
              ),
            ],
          ),
          const SizedBox(height: S.x3),
          if (drank)
            ..._impact(c, p, n)
          else
            Text(
              l?.roughNightSummary(_sentence(l, n.moved)) ??
                  '${_sentence(l, n.moved)}, compared with your own nights.',
              style: F.cap.copyWith(color: p.ink2, height: 1.5),
            ),
          // WHAT THE APP ALREADY KNOWS. Stated, never asked — a screen that
          // asks about the session it recorded itself is a form, not an
          // observation.
          for (final k in n.knows) ...[
            const SizedBox(height: S.x3),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(LucideIcons.dot, size: 16, color: p.on(C.indigo)),
                const SizedBox(width: S.x2),
                Expanded(
                  child: Text(
                    k,
                    style: F.cap.copyWith(color: p.ink2, height: 1.5),
                  ),
                ),
              ],
            ),
          ],
          if (!drank) ...[
            const SizedBox(height: S.x4),
            if (asking)
              ..._drinkQuestion(c, p)
            else if (_ask == 'on')
              ..._question(c, p, n)
            else
              ..._invite(c, p),
          ],
        ],
      ),
    );
  }

  /// What moved, in numbers. Only measurements past their own detectable
  /// change, and no reading of them.
  List<Widget> _impact(BuildContext c, P p, RoughNight n) {
    final l = AppLocalizations.of(c);
    return [
      Text(
        l?.roughNightDrinkHeading ?? 'How it affected your night',
        style: F.body.copyWith(color: p.ink, fontWeight: FontWeight.w600),
      ),
      for (final s in n.shifts) ...[
        const SizedBox(height: S.x2),
        Text(_row(c, l, s), style: F.body.copyWith(color: p.ink2)),
      ],
    ];
  }

  static String _row(BuildContext c, AppLocalizations? l, RoughNightShift s) {
    final (name, mark, unit) = switch (s.key) {
      _kRhr => (l?.healthRowRestingHr ?? 'Resting heart rate', '', 'bpm'),
      _kRmssd => (l?.healthRowHrv ?? 'HRV', '', 'ms'),
      _ => (uiText(c, 'Overnight HR dip'), '%', ''),
    };
    // The difference is taken between the printed numbers, so the row adds up.
    // A shift too small for whole numbers gets one decimal.
    final places = s.value.round() == s.usual.round() ? 1 : 0;
    double at(double v) => double.parse(v.toStringAsFixed(places));
    final d = at(s.value) - at(s.usual);
    final value = '${displayFixed(s.value, places)}$mark';
    final usual = '${displayFixed(s.usual, places)}$mark';
    final delta = [
      signed(d, displayFixed(d.abs(), places)),
      if (unit.isNotEmpty) uiText(c, unit),
    ].join(' ');
    return l?.roughNightDrinkRow(name, value, usual, delta) ??
        '$name $value, usually $usual ($delta)';
  }

  List<Widget> _drinkQuestion(BuildContext c, P p) {
    final l = AppLocalizations.of(c);
    return [
      Text(
        l?.roughNightDrinkAsk ?? 'Had a drink last night?',
        style: F.body.copyWith(color: p.ink, fontWeight: FontWeight.w600),
      ),
      const SizedBox(height: S.x3),
      ..._failure(l, p),
      Row(
        children: [
          Expanded(
            child: BigButton(
              l?.roughNightDrinkYes ?? 'Yes',
              color: C.indigo,
              soft: true,
              onTap: _locked ? null : () => _log(const {'alcohol'}),
            ),
          ),
          const SizedBox(width: S.x3),
          Expanded(
            child: BigButton(
              l?.roughNightDrinkNo ?? 'No',
              color: C.indigo,
              soft: true,
              onTap: _locked ? null : () => _answers.sayNo(widget.night.day),
            ),
          ),
        ],
      ),
    ];
  }

  List<Widget> _failure(AppLocalizations? l, P p) {
    final failed = _answers.failedFor(widget.night.day);
    return [
      if (failed != null) ...[
        Text(
          failed.partial
              ? (l?.roughNightPartialSave ??
                  'Part of that may have been saved. Try again.')
              : (l?.napsNotAppliedTitle ?? 'That has not been applied'),
          style: F.cap.copyWith(color: p.on(C.red)),
        ),
        const SizedBox(height: S.x2),
      ],
    ];
  }

  /// The half nobody sees until they ask for it. The action names nothing that
  /// is in the vocabulary behind it.
  List<Widget> _invite(BuildContext c, P p) {
    final l = AppLocalizations.of(c);
    return [
      if (_ask != 'never')
        BigButton(
          l?.roughNightTellWhatHappened ?? 'Tell it what happened',
          icon: LucideIcons.messageSquarePlus,
          color: C.indigo,
          soft: true,
          onTap: () => _setAsk('on'),
        )
      else if (_justDeclined)
        Pressable(
          onTap: () => _setAsk('on'),
          child: Text(
            l?.roughNightDeclinedUndo ?? 'Will not ask again. Undo',
            style: F.cap.copyWith(color: p.on(C.domMind)),
          ),
        ),
    ];
  }

  List<Widget> _question(BuildContext c, P p, RoughNight n) {
    final l = AppLocalizations.of(c);
    return [
    Text(
      n.knows.isEmpty
          ? (l?.roughNightWhatElse ?? 'What else was going on?')
          : (l?.roughNightAnythingElse ?? 'Anything else?'),
      style: F.body.copyWith(color: p.ink, fontWeight: FontWeight.w600),
    ),
    const SizedBox(height: S.x3),
    Wrap(
      spacing: S.x2,
      runSpacing: S.x2,
      children: [
        for (final t in n.ask)
          Semantics(
            selected: _picked.contains(t),
            child: Pressable(
              onTap: () => setState(
                () => _picked.contains(t) ? _picked.remove(t) : _picked.add(t),
              ),
              child: Pill(
                journalTagText(c, t),
                _picked.contains(t) ? C.domMind : C.n400,
                icon: _picked.contains(t) ? LucideIcons.check : null,
              ),
            ),
          ),
        ],
      ),
      const SizedBox(height: S.x4),
    ..._failure(l, p),
    BigButton(
      _answers.busy
          ? (l?.roughNightSaving ?? 'Saving')
          : (l?.roughNightLogIt ?? 'Log it for that night'),
      icon: LucideIcons.check,
      color: C.domMind,
      onTap: _answers.busy || _picked.isEmpty
          ? null
          : () => _log(_picked, _dismiss),
    ),
    const SizedBox(height: S.x3),
    // The amounts live in the editor that already asks for them, and the
    // amount is what the correlation engine actually reads. Every dose the
    // card's tags stand for (alcohol units, caffeine, screens) is read against
    // the night after the day it is logged on, so the editor opens on the
    // evening before this night.
    Pressable(
      onTap: () => Navigator.of(c).push(
        MaterialPageRoute<void>(
          builder: (_) =>
              JournalCompose(date: ana.shiftDayLabel(n.day, -1) ?? n.day),
        ),
      ).then((_) => _answers.changed()),
      child: Text(
        l?.roughNightAddHowMuch ?? 'Add how much',
        style: F.cap.copyWith(color: p.on(C.domMind)),
      ),
    ),
    const SizedBox(height: S.x2),
    Pressable(
      onTap: () {
        _justDeclined = true;
        _setAsk('never');
      },
      child: Text(
        l?.roughNightDoNotAskAgain ?? 'Do not ask again',
        style: F.over.copyWith(color: p.ink3),
      ),
    ),
  ];
  }

  /// "a, b and c" — the moved measurements as one clause.
  static String _sentence(AppLocalizations? l, List<String> parts) {
    if (parts.isEmpty) {
      return l?.roughNightSeveralMoved ??
          'Several overnight measurements moved together';
    }
    final rest = parts.sublist(0, parts.length - 1).join(', ');
    final s = parts.length == 1
        ? parts.first
        : l?.roughNightJoinLast(rest, parts.last) ?? '$rest and ${parts.last}';
    return s[0].toUpperCase() + s.substring(1);
  }
}
