// Profile.
//
// Reached from the avatar in every tab's header, never a tab of its own — the
// shell has four destinations and the type system says so.
//
// The reference design had a Premium badge and a Following/Followers pair.
// Both are gone, and not for lack of screen space: there is no account and no
// social graph, so a follower count would have to be invented and a premium
// tier would have to be sold. What replaces them is what this app actually
// knows — how much it has measured, and from what.

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../l10n/app_localizations.dart';
import '../../state/app_state.dart';
import '../../state/locale_controller.dart';
import '../ui2.dart';
import '../guides/guide_catalogue.dart' show bandGenerationOf;
import '../guides/help_screen.dart' show HelpScreen;
import '../screens/home_screen.dart' show deviceBatteryOf;
import 'devices.dart';
import 'settings.dart';

// ══════════════════ shared list furniture ══════════════════

/// One row in a settings list. Shared by all three profile screens.
class SetRow extends StatelessWidget {
  final IconData? icon;
  final Color color;
  final String title, sub, value;
  final bool danger, chevron;

  /// Opens outside the app (a browser, another app): the chevron becomes an
  /// up-right arrow, and a screen reader is told.
  final bool external;
  final VoidCallback? onTap;

  /// Replaces the value and chevron (e.g. a [Switch]).
  final Widget? trailing;

  /// An in-place on/off switch in the trailing slot. When set, the row shows
  /// the switch instead of an "On"/"Off" value and a chevron — a setting you
  /// flip, not a door you open. [onTap] flips it. Ignored when [trailing] is
  /// set.
  final bool? toggle;

  /// A brand mark in place of [icon] — Lucide has no GitHub/Discord/Reddit
  /// logo, and a generic glyph standing in for one of those is worse than
  /// the extra param. Sized and tinted the same as the [Icon] it replaces.
  final Widget Function(Color tint)? glyph;

  const SetRow(IconData this.icon, this.color, this.title,
      {super.key,
      this.sub = '',
      this.value = '',
      this.danger = false,
      this.chevron = true,
      this.external = false,
      this.trailing,
      this.toggle,
      this.onTap})
      : glyph = null;

  const SetRow.brand(this.glyph, this.color, this.title,
      {super.key,
      this.sub = '',
      this.value = '',
      this.danger = false,
      this.chevron = true,
      this.external = false,
      this.onTap})
      : icon = null,
        trailing = null,
        toggle = null;

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final accent = danger ? C.red : color;
    final label = sub.isEmpty ? title : '$title. $sub';
    return Pressable(
      onTap: onTap,
      semanticLabel: external
          ? '$label. ${AppLocalizations.of(c)?.rowOpensOutsideApp ?? 'Opens outside the app'}'
          : label,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: S.x3),
        child: Row(children: [
          Container(
            width: 32,
            height: 32,
            alignment: Alignment.center,
            decoration:
                BoxDecoration(color: p.wash(accent), borderRadius: R.rSm),
            child: glyph != null
                ? glyph!(p.on(accent))
                : Icon(icon, size: 16, color: p.on(accent)),
          ),
          const SizedBox(width: S.x3),
          Expanded(
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(title,
                  style: F.body.copyWith(color: danger ? p.on(C.red) : p.ink)),
              if (value.isNotEmpty && toggle == null && bigText(c))
                Text(value,
                    style: F.cap.copyWith(
                        color: p.ink3, fontWeight: FontWeight.w600)),
              if (sub.isNotEmpty)
                Text(sub, style: F.over.copyWith(color: p.ink3)),
            ]),
          ),
          // THE ROW RULE (see MetricRow): the title is the only flexible part,
          // so every value in a settings list ends on one right edge. Two flex
          // children would split the width by ratio and break that column.
          // The value moves UNDER the title at accessibility sizes instead —
          // "2026-08-16 04:12" is arbitrary-length, and at 3.1× it pushed
          // itself and the chevron off the right of every settings screen.
          // A switch fills the trailing slot like any other `trailing`, and
          // takes the place of the "On"/"Off" value + chevron for an in-place
          // boolean setting.
          if (trailing == null && toggle != null) ...[
            const SizedBox(width: S.x2),
            OnOffSwitch(on: toggle!),
          ],
          if (trailing != null) ...[
            const SizedBox(width: S.x2),
            trailing!,
          ],
          if (trailing == null &&
              toggle == null &&
              value.isNotEmpty &&
              !bigText(c)) ...[
            const SizedBox(width: S.x2),
            Text(value, style: F.cap.copyWith(color: p.ink3)),
          ],
          if (trailing == null && toggle == null && chevron && !danger) ...[
            const SizedBox(width: S.x2),
            Icon(
                external
                    ? LucideIcons.arrowUpRight
                    : LucideIcons.chevronRight,
                size: 17,
                color: p.ink3),
          ],
        ]),
      ),
    );
  }
}

/// The app's on/off switch: a pill with a sliding knob, green when on. Purely
/// visual — the row's own [Pressable] carries the tap, so this takes no
/// `onTap`. Same look as the inline toggles on the workout-setup screen.
class OnOffSwitch extends StatelessWidget {
  const OnOffSwitch({super.key, required this.on});
  final bool on;

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    return Semantics(
      toggled: on,
      child: AnimatedContainer(
        duration: motion(c, Motion.base),
        width: 44,
        height: 26,
        padding: const EdgeInsets.all(3),
        decoration: BoxDecoration(
          color: on ? p.fill(C.green) : p.track,
          borderRadius: R.rPill,
          // Off, the track (a light grey) and the white knob can wash out in
          // the light theme; an outline keeps the switch legible when off.
          border: on ? null : Border.all(color: p.ink3),
        ),
        child: AnimatedAlign(
          duration: motion(c, Motion.base),
          alignment: on ? Alignment.centerRight : Alignment.centerLeft,
          child: Container(
            width: 20,
            height: 20,
            decoration: BoxDecoration(
              color: p.inkOnFill,
              shape: BoxShape.circle,
              // And outline the knob too, so a white knob on a near-white track
              // still reads as a knob when off.
              border: on ? null : Border.all(color: p.ink3),
            ),
          ),
        ),
      ),
    );
  }
}

/// A titled card of [SetRow]s, hairline-separated.
Widget settingsGroup(BuildContext c, String title, List<Widget> rows) {
  final p = P.of(c);
  return Section(
    title,
    Surface(
      pad: const EdgeInsets.symmetric(horizontal: S.x4),
      child: Column(children: [
        for (var i = 0; i < rows.length; i++) ...[
          rows[i],
          if (i < rows.length - 1) Divider(color: p.line, height: 1),
        ],
      ]),
    ),
  );
}

/// Push a screen, keeping the enclosing domain accent. Returns when it pops,
/// so a caller whose own numbers the pushed screen can change is able to
/// re-read them.
Future<void> goto(BuildContext c, Widget w) =>
    Navigator.of(c).push(MaterialPageRoute<void>(builder: (_) => w));

/// The one way into the profile stack. [ProfileAvatar] calls this — profile
/// is a pushed route, never a tab.
void openProfile(BuildContext c) => goto(c, const ProfileHome());

/// The way into Profile, in the top-right of every tab. It used to be a gear
/// on Home only, so four tabs out of five had no road to devices, battery,
/// export or settings.
class ProfileAvatar extends StatelessWidget {
  /// The tab's own accent, so the avatar reads as part of the header it sits
  /// in.
  final Color accent;
  const ProfileAvatar({super.key, this.accent = C.domHome});

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    String? name;
    try {
      name = c.select<AppState, String?>((a) => a.user?['name'] as String?);
    } catch (_) {
      // No AppState above us (goldens): the plain glyph.
    }
    final initial = (name ?? '').trim();
    return Pressable(
      semanticLabel:
          AppLocalizations.of(c)?.homeProfileSettings ?? 'Profile and settings',
      onTap: () => openProfile(c),
      child: Container(
        width: 40,
        height: 40,
        alignment: Alignment.center,
        decoration: BoxDecoration(shape: BoxShape.circle, color: p.fill(accent)),
        child: initial.isEmpty
            ? Icon(LucideIcons.user, size: 18, color: p.inkOnFill)
            : ExcludeSemantics(
                child: Text(initial.characters.first.toUpperCase(),
                    style: F.body.copyWith(
                        color: p.inkOnFill, fontWeight: FontWeight.w600)),
              ),
      ),
    );
  }
}

/// Display name for a language code, sourced from a small hardcoded table.
/// Add a row here when a contributor's `app_<code>.arb` lands — nothing else
/// to touch; the picker below only ever offers what [AppLocalizations]
/// actually has translations for.
const Map<String, String> _kLanguageNames = {
  'en': 'English',
  'es': 'Español',
  'fr': 'Français',
  'de': 'Deutsch',
  'zh': '中文',
  'hi': 'हिन्दी',
  'ru': 'Русский',
  'th': 'ไทย',
};

String languageLabel(BuildContext c, String? code) => code == null
    ? (AppLocalizations.of(c)?.languageSystemDefault ?? 'System default')
    : (_kLanguageNames[code] ?? code);

Future<void> pickLanguage(BuildContext c) async {
  final p = P.of(c);
  final ctrl = c.read<LocaleController>();
  final options = <String?>[null, ...AppLocalizations.supportedLocales.map((l) => l.languageCode)];
  await showModalBottomSheet<void>(
    context: c,
    backgroundColor: p.card,
    showDragHandle: true,
    // The default sheet is capped at 9/16 of the screen; with seven languages
    // the list overflowed it. Lift the cap and scroll if it still doesn't fit.
    isScrollControlled: true,
    useSafeArea: true, // a full-height sheet must not reach under the status bar
    builder: (sheet) => SafeArea(
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final code in options)
              ListTile(
                title: Text(languageLabel(sheet, code), style: F.body.copyWith(color: p.ink)),
                trailing: ctrl.code == code
                    ? Icon(LucideIcons.check, size: 18, color: p.on(C.blue))
                    : null,
                onTap: () async {
                  await ctrl.setCode(code);
                  if (sheet.mounted) Navigator.of(sheet).pop();
                },
              ),
          ],
        ),
      ),
    ),
  );
}

/// Human-readable byte size. No dependency for four lines of arithmetic.
String formatBytes(int b) {
  if (b < 1024) return '$b B';
  const units = ['KB', 'MB', 'GB', 'TB'];
  var v = b / 1024;
  var i = 0;
  while (v >= 1024 && i < units.length - 1) {
    v /= 1024;
    i++;
  }
  return '${v < 10 ? v.toStringAsFixed(1) : v.round()} ${units[i]}';
}

// ══════════════════ 1 · PROFILE HOME ══════════════════

/// What the profile screen still shows: who you are, how many sources are
/// live, and how much room the data takes.
///
/// The workouts / records / days / sessions counters are gone with the tile
/// that displayed them. They cost a `getRecords()` and a whole year-of-workouts
/// query on every open, so leaving the fields behind would have kept paying for
/// numbers nobody reads.
class ProfileStats {
  final String? name;
  final int sources;
  final int? storageBytes;

  const ProfileStats({this.name, this.sources = 0, this.storageBytes});
}

class ProfileHome extends StatefulWidget {
  const ProfileHome({super.key});

  @override
  State<ProfileHome> createState() => _ProfileHomeState();
}

class _ProfileHomeState extends State<ProfileHome> {
  /// Re-read after every screen this one pushes. It used to be a single
  /// `late final` Future, so pairing a band from My sources (which auto-pops
  /// straight back here) left the row reading "0 sources", and an import or a
  /// reset left Storage on the old size until the screen was left and
  /// re-entered.
  late Future<ProfileStats> _stats = _load();
  String _version = '';
  final _unlock = DevUnlock();

  /// The developer unlock, with the About group. The Developer group shows
  /// on the Advanced page.
  void _tapVersion(BuildContext c) {
    if (!_unlock.tap()) return;
    ScaffoldMessenger.of(c).showSnackBar(SnackBar(
        content: Text(AppLocalizations.of(c)?.profileDevModeOn(
            AppLocalizations.of(c)!.profileSettingsRow,
            AppLocalizations.of(c)!.settingsGroupAdvanced) ??
        'Developer mode on. It is under Settings › Advanced')));
  }

  @override
  void initState() {
    super.initState();
    _readVersion();
  }

  Future<void> _readVersion() async {
    try {
      final i = await PackageInfo.fromPlatform();
      if (mounted) setState(() => _version = '${i.version} (${i.buildNumber})');
    } catch (_) {/* no version, no row */}
  }

  Future<ProfileStats> _load() async {
    final app = context.read<AppState>();
    final repo = app.repo;
    final sources = liveSources(app).length;
    if (repo == null) {
      return ProfileStats(
          name: app.user?['name'] as String?, sources: sources);
    }
    final bytes = await app.dataFileBytes();
    return ProfileStats(
      name: app.user?['name'] as String?,
      sources: sources,
      storageBytes: bytes,
    );
  }

  Future<void> _open(BuildContext c, Widget w) async {
    await goto(c, w);
    // A block body, not `=>`: the arrow form returns the assigned Future, which
    // setState asserts against (debug builds throw and skip the rebuild).
    if (!mounted) return;
    setState(() {
      _stats = _load();
    });
  }

  @override
  Widget build(BuildContext c) => FutureBuilder<ProfileStats>(
        future: _stats,
        builder: (c, snap) => ProfileHomeView(
          stats: snap.data,
          version: _version,
          hasBand: c.select<AppState, bool>((a) => a.isPaired),
          onDevices: () => _open(c, const MyDevices()),
          onSection: (sec) => _open(c, MoreSettings(section: sec)),
          onEdit: () => _open(c, const EditProfile()),
          onVersionTap: () => _tapVersion(c),
          onHelp: () => _open(c, HelpScreen(band: bandGenerationOf(c.read<AppState>().paired))),
        ),
      );
}

class ProfileHomeView extends StatelessWidget {
  /// Null while the counts are still being read — the numbers are absent, not
  /// zero, and a zero rendered during a load is a wrong number on screen.
  final ProfileStats? stats;
  /// Empty until read (or when it can't be): no version, no row.
  final String version;

  /// A band is paired. Without one, Device settings holds only Android's
  /// background-sync rows, so on iOS the row is not drawn at all.
  final bool hasBand;
  final VoidCallback? onDevices, onEdit, onHelp, onVersionTap;
  final ValueChanged<SettingsSection>? onSection;

  const ProfileHomeView(
      {super.key,
      this.stats,
      this.version = '',
      this.hasBand = true,
      this.onDevices,
      this.onSection,
      this.onEdit,
      this.onHelp,
      this.onVersionTap,
      });

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final s = stats;
    return Scaffold(
      backgroundColor: p.bg,
      body: SafeArea(
        child: Column(children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: S.x4),
            child: NavBar(l?.profileTitle ?? 'Profile'),
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(S.x4, 0, S.x4, S.x10),
              children: [
                const SizedBox(height: S.x4),
                settingsGroup(c, l?.profileTitle ?? 'Profile', [
                  // The band's battery rides the devices row: Profile is
                  // where "is my band all right?" is asked from every tab.
                  Builder(builder: (c) {
                    final battery = deviceBatteryOf(c);
                    return SetRow(LucideIcons.watch, C.blue,
                        l?.profileMyDevices ?? 'My devices',
                        sub: [
                          if (s != null)
                            l?.profileSourcesCount(s.sources) ??
                                '${s.sources} source${s.sources == 1 ? '' : 's'}',
                          if (battery != null)
                            l?.profileBandBattery(battery.$1.round()) ??
                                'Band ${battery.$1.round()}%',
                        ].join(' · '),
                        onTap: onDevices);
                  }),
                  SetRow(LucideIcons.userPen, C.purple,
                      l?.profileEditProfile ?? 'Edit profile',
                      sub: l?.profileEditProfileSub ??
                          'Sex, age, height, weight',
                      onTap: onEdit),
                ]),
                // One page each; the old single Settings page, split. Language
                // and Connected apps live in App settings now.
                settingsGroup(c, l?.profileSettingsRow ?? 'Settings', [
                  // Always shown: Heart rate alert (any HR sensor) lives in
                  // this section even without a paired band.
                  SetRow(LucideIcons.watch, C.blue,
                        settingsSectionTitle(c, SettingsSection.band),
                        sub: hasBand
                            ? (l?.profileSettingsDeviceSub ??
                                'Alarm, alerts, double-tap, background sync')
                            : (defaultTargetPlatform == TargetPlatform.android
                                ? (l?.settingsKeepAliveRowTitle ??
                                    'Keep syncing in the background')
                                : (l?.settingsHrAlertRowTitle ??
                                    'Heart rate alert')),
                        onTap: () => onSection?.call(SettingsSection.band)),
                  SetRow(LucideIcons.smartphone, C.indigo,
                      settingsSectionTitle(c, SettingsSection.app),
                      sub: l?.profileSettingsAppSub ??
                          'Language, notifications, units, appearance',
                      onTap: () => onSection?.call(SettingsSection.app)),
                  SetRow(LucideIcons.database, C.green,
                      settingsSectionTitle(c, SettingsSection.data),
                      sub: l?.profileSettingsDataSub ??
                          'Export, backup, import, health apps, steps',
                      value: s?.storageBytes == null
                          ? ''
                          : formatBytes(s!.storageBytes!),
                      onTap: () => onSection?.call(SettingsSection.data)),
                  SetRow(LucideIcons.shield, C.orange,
                      settingsSectionTitle(c, SettingsSection.privacy),
                      sub: l?.profileSettingsPrivacySub ??
                          'Crash reports, barcode lookups, updates',
                      onTap: () => onSection?.call(SettingsSection.privacy)),
                  SetRow(LucideIcons.workflow, C.n500,
                      settingsSectionTitle(c, SettingsSection.advanced),
                      sub: l?.settingsTaskerShortcutsRowTitle ??
                          'Tasker and Shortcuts',
                      onTap: () => onSection?.call(SettingsSection.advanced)),
                ]),
                settingsGroup(c, l?.profileCommunityGroup ?? 'Community', [
                  SetRow.brand(brandGlyph('assets/icons/github.svg'), C.n500,
                      l?.profileGithubTitle ?? 'GitHub',
                      sub: l?.profileGithubSub ??
                          'Please star and show your support — it helps '
                              'the project grow',
                      external: true,
                      onTap: () => open3rdPartyLink(kGithubUrl)),
                  SetRow.brand(brandGlyph('assets/icons/reddit.svg'), C.orange,
                      l?.profileRedditTitle ?? 'Reddit',
                      sub: l?.profileRedditSub ??
                          'Join r/OpenStrap — post your achievements, '
                              'questions, anything',
                      external: true,
                      onTap: () => open3rdPartyLink(kRedditUrl)),
                  SetRow.brand(brandGlyph('assets/icons/discord.svg'),
                      C.indigo, l?.profileDiscordTitle ?? 'Discord',
                      sub: l?.profileDiscordSub ??
                          'Hang out with other users and the people '
                              'building this',
                      external: true,
                      onTap: () => open3rdPartyLink(kDiscordUrl)),
                  SetRow(LucideIcons.heartHandshake, C.pink,
                      l?.profileSponsorTitle ?? 'Sponsor',
                      sub: l?.profileSponsorSub ??
                          'This is a free, open-source project — '
                              'sponsoring keeps it going',
                      external: true,
                      onTap: () => open3rdPartyLink(kSponsorUrl)),
                ]),
                // Copied from Settings' About group, with Help. Seven taps on
                // the version still unlock the Developer group (in Advanced).
                settingsGroup(c, l?.settingsGroupAbout ?? 'About', [
                  if (version.isNotEmpty)
                    SetRow(LucideIcons.info, C.n500,
                        l?.settingsVersionRowTitle ?? 'Version',
                        value: version, chevron: false, onTap: onVersionTap),
                  SetRow(LucideIcons.circleHelp, C.blue,
                      l?.profileHelpRow ?? 'Help',
                      onTap: onHelp),
                  SetRow(LucideIcons.scale, C.n500,
                      l?.settingsNoticesLicencesRowTitle ??
                          'Notices and licences',
                      sub: l?.settingsNoticesLicencesRowSub ??
                          'Who this app is not, and whose data it uses',
                      external: true,
                      onTap: () => launchUrl(
                          Uri.parse(
                              'https://openstrap.github.io/edge/notice.html'),
                          mode: LaunchMode.externalApplication)),
                ]),
              ],
            ),
          ),
        ]),
      ),
    );
  }

}
