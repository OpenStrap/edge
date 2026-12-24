// The one-line description of each athlete type, for the screen and for the
// notification. English without localizations: notification copy is built in
// English and translated on the way out (see `localizedNotificationText`).
import '../compute/athlete_type.dart';
import 'app_localizations.dart';

String athleteTypeLine(AppLocalizations? l, AthleteType t) => switch (t) {
      AthleteType.diesel =>
        l?.atypeDiesel ?? 'Big engine, quick recovery, low heart rate drift.',
      AthleteType.racer => l?.atypeRacer ??
          'Big engine and quick recovery; heart rate climbs during steady '
              'workouts.',
      AthleteType.grinder => l?.atypeGrinder ??
          'Big engine, low heart rate drift; slower to recover.',
      AthleteType.powerhouse => l?.atypePowerhouse ??
          'Big engine; slower to recover, and heart rate climbs during steady '
              'workouts.',
      AthleteType.metronome => l?.atypeMetronome ??
          'Low heart rate drift and quick recovery; engine has room to grow.',
      AthleteType.sparkplug => l?.atypeSparkplug ??
          'Quick recovery; heart rate climbs during steady workouts, and '
              'engine has room to grow.',
      AthleteType.steady => l?.atypeSteady ??
          'Low heart rate drift; engine and recovery have room to grow.',
      AthleteType.starter => l?.atypeStarter ??
          'Early days on all three, the most room to move.',
    };

/// The English body of the change notification.
String athleteTypeChangeBody(AthleteType from, AthleteType to) =>
    '${from.label} to ${to.label}. ${athleteTypeLine(null, to)}';

/// [athleteTypeChangeBody] read back and translated, or null when [text] is
/// something else.
String? localizedAthleteTypeChange(AppLocalizations l, String text) {
  final m = RegExp(r'^(\w+) to (\w+)\. ').firstMatch(text);
  if (m == null) return null;
  for (final from in AthleteType.values.where((t) => t.label == m[1])) {
    for (final to in AthleteType.values.where((t) => t.label == m[2])) {
      if (text != athleteTypeChangeBody(from, to)) continue;
      return l.atypeChangedBody(from.label, to.label, athleteTypeLine(l, to));
    }
  }
  return null;
}
