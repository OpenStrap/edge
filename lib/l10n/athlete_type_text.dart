// The one-line description of each athlete type, for the screen and for the
// notification. English without localizations: notification copy is built in
// English and translated on the way out (see `localizedNotificationText`).
import '../compute/athlete_type.dart';
import 'app_localizations.dart';

String athleteTypeLine(AppLocalizations? l, AthleteType t) => switch (t) {
      AthleteType.gladiator =>
        l?.atypeGladiator ??
          'High power, fast regen, strong endurance.',
      AthleteType.raider => l?.atypeRaider ??
          'High power and fast regen; endurance has room to grow.',
      AthleteType.knight => l?.atypeKnight ??
          'High power and strong endurance; regen has room to grow.',
      AthleteType.berserker => l?.atypeBerserker ??
          'High power; regen and endurance have room to grow.',
      AthleteType.ranger => l?.atypeRanger ??
          'Fast regen and strong endurance; power has room to grow.',
      AthleteType.ninja => l?.atypeNinja ??
          'Fast regen; power and endurance have room to grow.',
      AthleteType.guardian => l?.atypeGuardian ??
          'Strong endurance; power and regen have room to grow.',
      AthleteType.adventurer => l?.atypeAdventurer ??
          'Power, regen and endurance all have room to grow.',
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
