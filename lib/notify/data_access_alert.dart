// data_access_alert.dart — warns before a WHOOP 5.0 / MG stops handing over
// its recordings.
//
// From firmware 50.42 the band checks a WHOOP-signed certificate and holds its
// history back once that runs out (edge#673). A revision-3 HELLO says how long
// is left. Two warnings per certificate: under a week, and under a day.

import 'notification_event.dart';
import 'tap_router.dart';

const String kDataAccessTitle = 'Band data may stop soon';
const String kDataAccessWeekBody =
    'The WHOOP certificate on your band has less than a week left. Without '
    'it, the band can stop sending its recordings.';
const String kDataAccessDayBody =
    'The WHOOP certificate on your band has less than a day left. Without '
    'it, the band can stop sending its recordings.';

/// The warning due at [nowSec] for a certificate that runs out at [untilSec],
/// or null. The key holds the end date, so each warning fires once per
/// certificate and a renewed one starts over.
NotificationEvent? dataAccessWarning({
  required int? untilSec,
  required int nowSec,
}) {
  if (untilSec == null) return null;
  final left = untilSec - nowSec;
  if (left <= 0 || left >= 7 * 86400) return null;
  final day = left < 86400;
  final end = DateTime.fromMillisecondsSinceEpoch(untilSec * 1000, isUtc: true)
      .toIso8601String()
      .substring(0, 10);
  return NotificationEvent(
    dedupeKey: '$end:band_data_access:${day ? 1 : 7}',
    category: NotifCategory.device,
    priority: NotifPriority.normal,
    title: kDataAccessTitle,
    body: day ? kDataAccessDayBody : kDataAccessWeekBody,
    date: end,
    route: kRouteProfile,
  );
}
