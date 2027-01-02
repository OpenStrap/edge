// The one barrel for the one design system.
//
// The system this replaces shipped two — `lib/ui/design/` and `lib/ui/kit/` —
// re-exported from a single file, so a screen could pick either and no import
// told you which. There is exactly one here, and nothing outside lib/ui2
// should import its parts individually.

export 'app_shell.dart';
export 'baseline_gauge.dart';
export 'charts.dart';
export 'community_links.dart';
export 'daily_log_prompt.dart';
export 'discard_dialog.dart';
export 'grammar.dart';
export 'live_hr.dart';
export 'ecg_widgets.dart';
export 'nudges.dart';
export 'paint_activity.dart';
export 'revision.dart';
export 'scroll_hint.dart';
export 'sleep_ring_model.dart';
export 'ring_bar.dart';
export 'ring_dial.dart';
export 'theme.dart';
export 'trend.dart';
export 'whats_new.dart';
