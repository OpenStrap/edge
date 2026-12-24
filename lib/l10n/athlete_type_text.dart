// The one-line description of each athlete type, for the screen and for the
// notification. English without localizations: notification copy is built in
// English and translated on the way out (see `localizedNotificationText`).
import '../compute/athlete_type.dart';
import 'app_localizations.dart';

String athleteTypeLine(AppLocalizations? l, AthleteType t) => switch (t) {
      AthleteType.gladiator =>
        l?.atypeGladiator ?? 'Big engine, quick recovery, low heart rate drift.',
      AthleteType.raider => l?.atypeRaider ??
          'Big engine and quick recovery; heart rate climbs during steady '
              'workouts.',
      AthleteType.knight => l?.atypeKnight ??
          'Big engine, low heart rate drift; slower to recover.',
      AthleteType.berserker => l?.atypeBerserker ??
          'Big engine; slower to recover, and heart rate climbs during steady '
              'workouts.',
      AthleteType.ranger => l?.atypeRanger ??
          'Low heart rate drift and quick recovery; engine has room to grow.',
      AthleteType.ninja => l?.atypeNinja ??
          'Quick recovery; heart rate climbs during steady workouts, and '
              'engine has room to grow.',
      AthleteType.guardian => l?.atypeGuardian ??
          'Low heart rate drift; engine and recovery have room to grow.',
      AthleteType.adventurer => l?.atypeAdventurer ??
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
