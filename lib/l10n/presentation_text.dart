import 'app_localizations.dart';
import 'display_text.dart';

/// Known formatted presentation values and absence reasons, never storage keys.
String presentationText(AppLocalizations? l, String text) {
  if (l == null || l.localeName == 'en') return text;
  final literal = localizedText(l, text);
  if (literal != text) return literal;
  final gap = RegExp(
    r'^(.*?)(?: )?Your band was off your wrist (.+?) – (.+?)\.$',
  ).firstMatch(text);
  if (gap != null) {
    final prefix = gap[1]!.trimRight();
    return '${prefix.isEmpty ? '' : '${presentationText(l, prefix)} '}${l.supplementBandOffSpan(gap[2]!, gap[3]!)}';
  }
  final average = RegExp(r'^([\d.,]+) bpm avg$').firstMatch(text);
  if (average != null) return l.presentationAveragePulse(average[1]!);
  final countSuffix = RegExp(
    r'^(.*?) There were (\d+), and it needs (\d+)\.$',
  ).firstMatch(text);
  if (countSuffix != null) {
    return l.supplementReasonCount(
      presentationText(l, countSuffix[1]!),
      countSuffix[2]!,
      countSuffix[3]!,
    );
  }
  final needNights = RegExp(r'^Need (\d+) more nights?$').firstMatch(text);
  if (needNights != null) {
    return l.supplementNeedNights(int.parse(needNights[1]!));
  }
  final scoreNights = RegExp(
    r'^Needs (\d+) more nights? before (?:recovery|readiness) can score\.$',
  ).firstMatch(text);
  if (scoreNights != null) {
    return l.supplementRecoveryNeedsNights(int.parse(scoreNights[1]!));
  }
  if (RegExp(
    r'^Needs more consistently measured nights before '
    r'(?:recovery|readiness) can score\.$',
  ).hasMatch(text)) {
    return l.supplementRecoveryNeedsSteadyNights;
  }
  if (RegExp(
    r'^Today.s (?:recovery|readiness) looked too extreme',
  ).hasMatch(text)) {
    return l.supplementRecoveryTooExtreme;
  }
  final needDays = RegExp(
    r'^Wear (\d+) more days? to unlock$',
  ).firstMatch(text);
  if (needDays != null) return l.supplementNeedDays(int.parse(needDays[1]!));
  final measurements = RegExp(r'^(\d+) of (\d+) measures$').firstMatch(text);
  if (measurements != null) {
    return l.presentationMeasurementsOf(
      int.parse(measurements[1]!),
      int.parse(measurements[2]!),
    );
  }
  final of = RegExp(r'^(.*?) of (.*?) (nights|days|doses)$').firstMatch(text);
  if (of != null) {
    return l.supplementCountOf(of[1]!, of[2]!, localizedText(l, of[3]!));
  }
  final outOf = RegExp(r'^of (.*?)$').firstMatch(text);
  if (outOf != null) return l.supplementOutOf(presentationText(l, outOf[1]!));
  final duration = RegExp(r'^(?:(\d+)h )?(\d+)m$').firstMatch(text);
  if (duration != null) {
    return duration[1] == null
        ? l.supplementMinutesValue(duration[2]!)
        : l.supplementHoursMinutesValue(duration[1]!, duration[2]!);
  }
  final valueUnit = RegExp(
    r'^([+−\-\d., ]+) (bpm|ms|kg|cm|km|m|kcal|br/min|min|s|µV)$',
  ).firstMatch(text);
  if (valueUnit != null) {
    return '${valueUnit[1]} ${localizedText(l, valueUnit[2]!)}';
  }
  return text;
}

String consistencyOf(AppLocalizations? l, int total, String unit) {
  if (l == null) return 'of $total $unit';
  if (unit == 'measures' || unit == l.healthMeasuresUnit) {
    // drop the {have} slot wherever the locale puts it (hindi puts total first)
    const slot = 987654321;
    return l
        .presentationMeasurementsOf(slot, total)
        .replaceFirst(RegExp(r'\s*' '$slot' r'\s*'), ' ')
        .trim();
  }
  return l.supplementOfCountUnit(total, localizedText(l, unit));
}
