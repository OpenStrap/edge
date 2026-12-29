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

import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart' show CustomSemanticsAction;
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../l10n/app_localizations.dart';
import '../../l10n/decimal_text.dart';
import '../../state/app_state.dart';
import '../../state/locale_controller.dart';
import '../screens/coach.dart' show CoachButton, CoachSetup, coachSubtitle;
import '../screens/detail_load.dart';
import '../skeleton/guide_plot.dart' show GuideDecoration;
import '../ui2.dart';
import '../guides/help_entry.dart' show helpScreenFor;
import '../screens/home_screen.dart' show deviceBatteryOf;
import '../yearwrap/wrap_screen.dart';
import '../yearwrap/wrap_year.dart';
import 'connected_apps.dart';
import 'devices.dart';
import 'report_issue.dart';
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

  /// Only the value waits for this section. The label and tap stay available.
  final Object? valueSection;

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
      this.valueSection,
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
        valueSection = null,
        toggle = null;

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final accent = danger ? C.red : color;
    final large = bigText(c);
    final style = F.cap.copyWith(
        color: p.ink3, fontWeight: large ? FontWeight.w600 : null);
    final rendered = valueSection == null
        ? Text(value, style: style)
        : Slow(section: valueSection, child: Figure(value, style: style));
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
              if (value.isNotEmpty && toggle == null && large) rendered,
              if (sub.isNotEmpty)
                Text(sub, style: F.cap.copyWith(color: p.ink3)),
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
            OnOffSwitch(on: toggle!, enabled: onTap != null),
          ],
          if (trailing != null) ...[
            const SizedBox(width: S.x2),
            trailing!,
          ],
          if (trailing == null &&
              toggle == null &&
              value.isNotEmpty &&
              !large) ...[
            const SizedBox(width: S.x2),
            rendered,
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
  const OnOffSwitch({super.key, required this.on, this.enabled = true});
  final bool on;

  /// Whether the row can be tapped. For a screen reader only: iOS calls a
  /// switch that leaves this out "dimmed".
  final bool enabled;

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    return Semantics(
      toggled: on,
      enabled: enabled,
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

/// The one way into the profile stack. [ProfileButton] calls this — profile
/// is a pushed route, never a tab.
Future<void> openProfile(BuildContext c) => goto(c, const ProfileHome());

/// The way into Profile, in the top-right of every tab. It used to be a gear
/// on Home only, so four tabs out of five had no road to devices, battery,
/// export or settings.
class ProfileButton extends StatelessWidget {
  /// The tab's own accent, so the avatar reads as part of the header it sits
  /// in.
  final Color accent;
  const ProfileButton({super.key, this.accent = C.domHome});

  @override
  Widget build(BuildContext c) => Pressable(
    semanticLabel:
        AppLocalizations.of(c)?.homeProfileSettings ?? 'Profile and settings',
    onTap: () => openProfile(c),
    child: AvatarCircle(size: 40, accent: accent),
  );
}

/// The end of every tab's header: the coach, then the profile.
class ProfileAvatar extends StatelessWidget {
  final Color accent;
  const ProfileAvatar({super.key, required this.accent});

  @override
  Widget build(BuildContext c) => Row(mainAxisSize: MainAxisSize.min, children: [
        const Flexible(child: CoachButton()),
        const SizedBox(width: S.x2),
        ProfileButton(accent: accent),
      ]);
}

/// Where the photo sits in its circle, from the stored `photo_align` pair.
/// Anything else — absent, or a malformed value from a restored backup — is
/// the centre.
Alignment photoAlignOf(Object? v) {
  if (v is List && v.length == 2 && v[0] is num && v[1] is num) {
    return Alignment(
      (v[0] as num).toDouble().clamp(-1, 1),
      (v[1] as num).toDouble().clamp(-1, 1),
    );
  }
  return Alignment.center;
}

/// How far in the photo is pinched. 1 is the photo just covering the circle.
const double kPhotoZoomMax = 4;

/// The stored `photo_zoom`, clamped; anything malformed is 1.
double photoZoomOf(Object? v) =>
    v is num && v.isFinite ? v.toDouble().clamp(1.0, kPhotoZoomMax) : 1.0;

/// The profile circle: the user's photo, else their initial, else a glyph.
/// Shared by the header avatar and the Edit profile picker so the two can't
/// disagree about what the profile looks like.
class AvatarCircle extends StatelessWidget {
  final double size;
  final Color accent;

  const AvatarCircle({
    super.key,
    required this.size,
    this.accent = C.domHome,
  });

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    String? name, photo;
    Object? storedAlign, storedZoom;
    try {
      name = c.select<AppState, String?>((a) => a.user?['name'] as String?);
      photo = c.select<AppState, String?>((a) => a.profilePhotoPath);
      storedAlign = c.select<AppState, Object?>((a) => a.user?['photo_align']);
      storedZoom = c.select<AppState, Object?>((a) => a.user?['photo_zoom']);
    } catch (_) {
      // No AppState above us (goldens): the plain glyph.
    }
    final initial = (name ?? '').trim();
    Widget glyph() => Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(shape: BoxShape.circle, color: p.fill(accent)),
      child: initial.isEmpty
          ? Icon(LucideIcons.user, size: size * .45, color: p.inkOnFill)
          : ExcludeSemantics(
              child: Text(
                initial.characters.first.toUpperCase(),
                // The header's 40 pt circle keeps body; the 88 pt
                // picker takes the display step.
                style: (size > 60 ? F.display : F.body).copyWith(
                  color: p.inkOnFill,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
    );
    if (photo == null) return glyph();
    final a = photoAlignOf(storedAlign);
    final z = photoZoomOf(storedZoom);
    // Decoded to fit a box 1.5× the shown size (zoom included), so it stays
    // sharp without holding a 12 MP camera photo at full resolution on every
    // tab.
    // ponytail: the box is square, so a very tall or wide photo's short side
    // gets fewer pixels than 1.5× and softens at high zoom. Upgrade: decode
    // by the short side once the photo's dimensions are known here.
    final px = math
        .min(2048, size * z * 1.5 * MediaQuery.devicePixelRatioOf(c))
        .round();
    // No accent fill behind the photo: the antialiased clip edge blended it
    // in as a coloured ring.
    return ClipOval(
      child: Image(
        image: ResizeImage(
          FileImage(File(photo)),
          width: px,
          height: px,
          policy: ResizeImagePolicy.fit,
        ),
        width: size,
        height: size,
        fit: BoxFit.cover,
        alignment: a,
        excludeFromSemantics: true,
        // Scaling the cover crop about its own alignment point puts the
        // zoomed photo's edge at -(a+1)/2 × its overflow — the same rule
        // cover applies at zoom 1, so -1…1 always spans the whole zoomed
        // photo. In frameBuilder, so only a loaded photo is zoomed.
        frameBuilder: (_, child, _, _) =>
            Transform.scale(scale: z, alignment: a, child: child),
        // Deleted underneath us or undecodable: back to the glyph, at its
        // own size (errorBuilder skips frameBuilder).
        errorBuilder: (_, _, _) => glyph(),
      ),
    );
  }
}

/// The photo control at the top of Edit profile: the circle with a pen on
/// it. A tap opens [_PhotoSheet], where the photo is chosen, moved, zoomed
/// and saved. Saves there, not on the form's Save: the photo is a file, not a
/// field the form can hold back.
class ProfilePhotoPicker extends StatelessWidget {
  const ProfilePhotoPicker({super.key});
  static const double _size = 88;

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    return Pressable(
      semanticLabel: l?.profilePhotoEdit ?? 'Edit photo',
      onTap: () => showModalBottomSheet<void>(
        context: c,
        backgroundColor: p.card,
        sheetAnimationStyle: sheetMotion(c),
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(R.xxl)),
        ),
        isScrollControlled: true,
        useSafeArea: true,
        // A drag on the photo moves the photo. With drag-to-dismiss on, the
        // sheet's own recognizer won every vertical drag before the pinch
        // could.
        enableDrag: false,
        builder: (_) => const _PhotoSheet(),
      ),
      child: SizedBox(
        width: _size,
        height: _size,
        child: Stack(
          clipBehavior: Clip.none,
          children: [
            const AvatarCircle(size: _size, accent: C.purple),
            Positioned(
              right: -2,
              bottom: -2,
              child: Container(
                width: 30,
                height: 30,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: p.card2,
                  border: Border.all(color: p.bg, width: 2),
                ),
                child: Icon(LucideIcons.pen, size: 14, color: p.ink2),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Largest photo file the picker result may be, in bytes.
@visibleForTesting
const int kMaxProfilePhotoBytes = 25 * 1024 * 1024;

/// Choose, move, zoom and remove the profile photo, then Save. The whole
/// photo is shown with the part outside the circle behind a translucent
/// veil, so you can see what is cropped away. Nothing is written until Save:
/// a photo chosen here comes straight back to be framed, and closing the
/// sheet leaves the profile as it was.
///
/// The geometry is [AvatarCircle]'s at a bigger diameter, so the circle here
/// is exactly what every avatar shows.
class _PhotoSheet extends StatefulWidget {
  const _PhotoSheet();

  @override
  State<_PhotoSheet> createState() => _PhotoSheetState();
}

class _PhotoSheetState extends State<_PhotoSheet> {
  /// The photo on show: the stored one, a new pick, or null once removed.
  String? _path;

  /// [_path] is a new pick, not yet copied into the profile.
  bool _picked = false;
  // Bumped by every pick and by Remove: a pick whose decode finishes after a
  // later Remove or a newer pick is dropped instead of undoing it.
  int _pickGen = 0;
  bool _changed = false, _saving = false;
  // A picked photo is still being checked: Save would close without it.
  bool _validating = false;
  late Alignment _align;
  late double _zoom;
  double _zoomAtStart = 1;
  Size? _image;

  @override
  void initState() {
    super.initState();
    final app = context.read<AppState>();
    _path = app.profilePhotoPath;
    _align = photoAlignOf(app.user?['photo_align']);
    _zoom = photoZoomOf(app.user?['photo_zoom']);
    final path = _path;
    if (path != null) {
      _sizeOf(path).then((size) {
        if (mounted && size != null && _path == path) {
          setState(() => _image = size);
        }
      });
    }
  }

  /// The photo's pixel size, once one small frame has decoded. Null when it
  /// is not an image Flutter can render.
  static Future<Size?> _sizeOf(String path) async {
    try {
      // The whole file is read to check it and copied in on Save: a huge one
      // is refused before it is held in memory.
      if (await File(path).length() > kMaxProfilePhotoBytes) return null;
      final buf = await ui.ImmutableBuffer.fromUint8List(
        await File(path).readAsBytes(),
      );
      try {
        final d = await ui.ImageDescriptor.encoded(buf);
        try {
          final size = Size(d.width.toDouble(), d.height.toDouble());
          if (size.isEmpty) return null;
          // A readable header is not a photo that renders: decode one small
          // frame, so broken pixel data is refused here, not after Save.
          final codec = await d.instantiateCodec(targetWidth: 64);
          try {
            (await codec.getNextFrame()).image.dispose();
          } finally {
            codec.dispose();
          }
          return size;
        } finally {
          d.dispose();
        }
      } finally {
        // Also when the descriptor itself throws on a bad header.
        buf.dispose();
      }
    } catch (e) {
      debugPrint('profile photo size failed: $e');
      return null;
    }
  }

  /// Shown in the sheet: a SnackBar would be drawn behind it.
  String? _error;

  final _errorKey = GlobalKey();

  void _say(String message) {
    setState(() => _error = message);
    // The sheet may be scrolled up to the photo, with the message below it.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final at = _errorKey.currentContext;
      if (at != null) Scrollable.ensureVisible(at, alignment: .5);
    });
  }

  /// The picked file itself is unusable: choosing another one helps.
  void _sayUnusable() => _say(
    AppLocalizations.of(context)?.profilePhotoFailed ??
        "Couldn't use that photo. Try another one.",
  );

  Future<void> _choose() async {
    // The pick this call owns, once the picker has answered.
    int? mine;
    setState(() => _error = null);
    try {
      final picked = await FilePicker.platform.pickFiles(
        type: FileType.image,
        allowMultiple: false,
      );
      final path = picked?.files.single.path;
      if (path == null || !mounted) return;
      final gen = mine = ++_pickGen;
      setState(() => _validating = true);
      // Read before it is taken: a file that will not decode must not reach
      // Save, where it would replace (and delete) a photo that works.
      final size = await _sizeOf(path);
      if (!mounted || gen != _pickGen) return;
      if (size == null) {
        setState(() => _validating = false);
        _sayUnusable();
        return;
      }
      setState(() {
        _validating = false;
        _path = path;
        _picked = _changed = true;
        _image = size;
        // A new photo starts centred: the old framing was for another one.
        _align = Alignment.center;
        _zoom = 1;
      });
    } catch (e) {
      debugPrint('profile photo pick failed: $e');
      // Only the call that raised the flag lowers it.
      if (mounted && mine != null && mine == _pickGen && _validating) {
        setState(() => _validating = false);
      }
      // The picker itself failed before any photo was chosen: not a reason
      // to try another photo.
      if (mounted) {
        _say(AppLocalizations.of(context)?.profilePhotoPickFailed ??
            "Couldn't open the photo picker. Try again.");
      }
    }
  }

  void _remove() => setState(() {
    _pickGen++;
    _validating = false;
    _path = null;
    _picked = false;
    _changed = true;
    _image = null;
    _error = null;
  });

  Future<void> _save() async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    final app = context.read<AppState>();
    final framing = (align: [_align.x, _align.y], zoom: _zoom);
    try {
      if (_picked) {
        await app.setProfilePhoto(_path, framing: framing);
      } else if (_path == null) {
        if (app.profilePhotoPath != null) await app.setProfilePhoto(null);
      } else {
        // Framing belongs to the photo this sheet showed: if another save
        // has stored a different one since, writing it would put this
        // photo's framing on that one.
        if (app.profilePhotoPath != _path) {
          throw StateError('the stored photo changed while this sheet was open');
        }
        await app.updateProfile({
          'photo_align': framing.align,
          'photo_zoom': framing.zoom,
        });
      }
      if (mounted) Navigator.of(context).pop();
    } catch (e) {
      debugPrint('profile photo save failed: $e');
      if (mounted) {
        // The write failed, not the photo (a framing-only save has no new
        // photo at all): another photo won't help, trying again might.
        _say(
          AppLocalizations.of(context)?.profilePhotoSaveFailed ??
              "Couldn't save the photo. Try again.",
        );
        setState(() => _saving = false);
      }
    }
  }

  /// The photo's on-screen size at [zoom] for a circle of diameter [d]:
  /// cover (short side = d), then zoomed.
  Size _shown(double d, double zoom) {
    final img = _image!;
    final s = math.max(d / img.width, d / img.height) * zoom;
    return Size(img.width * s, img.height * s);
  }

  /// Move by finger travel [delta] at [zoom]. Alignment -1..1 spans the
  /// overflow, so a finger moving right shows more of the left (x falls).
  void _move(double d, Offset delta, double zoom) {
    final shown = _shown(d, zoom);
    final ox = shown.width - d, oy = shown.height - d;
    setState(() {
      _changed = true;
      _zoom = zoom;
      _align = Alignment(
        ox < 1 ? 0 : (_align.x - 2 * delta.dx / ox).clamp(-1.0, 1.0),
        oy < 1 ? 0 : (_align.y - 2 * delta.dy / oy).clamp(-1.0, 1.0),
      );
    });
  }

  Widget _adjuster(BuildContext c, double w, double h) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final d = math.min(w, h) - S.x5 * 2;
    final circle = Rect.fromCenter(
      center: Offset(w / 2, h / 2),
      width: d,
      height: d,
    );
    final path = _path, img = _image;
    if (path == null || img == null) {
      // Nothing chosen (or still reading its size): the circle the avatar
      // shows without a photo.
      return _well(
        p,
        w,
        h,
        Center(
          // A wash, not a fill: a solid disc this big outweighed the whole
          // sheet. Tapping it is the same as Add a photo.
          child: Pressable(
            semanticLabel: path == null
                ? (l?.activityShareAddPhoto ?? 'Add a photo')
                : null,
            onTap: path == null && !_saving && !_validating ? _choose : null,
            child: Container(
              width: d,
              height: d,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: p.wash(C.purple),
              ),
              child: path == null
                  ? Icon(LucideIcons.imagePlus,
                      size: d * .2, color: p.on(C.purple))
                  : null,
            ),
          ),
        ),
      );
    }
    final shown = _shown(d, _zoom);
    // The photo's top-left relative to the circle — the rule AvatarCircle's
    // cover + scale-about-alignment produces.
    final left = circle.left - (shown.width - d) * (_align.x + 1) / 2;
    final top = circle.top - (shown.height - d) * (_align.y + 1) / 2;
    final px = math
        .min(2048, d * kPhotoZoomMax * MediaQuery.devicePixelRatioOf(c))
        .round();
    String pct(double v) => '${(v.clamp(0.0, 1.0) * 100).round()}%';
    final vertical = shown.height >= shown.width;
    final at = ((vertical ? _align.y : _align.x) + 1) / 2;
    void step(double by) => setState(() {
      _changed = true;
      _align = vertical
          ? Alignment(_align.x, (_align.y + by).clamp(-1.0, 1.0))
          : Alignment((_align.x + by).clamp(-1.0, 1.0), _align.y);
    });
    // Each axis that overflows gets its own pair of actions: the slider's
    // increase/decrease only walks the longer one, and a zoomed-in photo
    // overflows both. Pan left shows more of the photo's left (x falls).
    void pan(double dx, double dy) => setState(() {
      _changed = true;
      _align = Alignment(
        (_align.x + dx).clamp(-1.0, 1.0),
        (_align.y + dy).clamp(-1.0, 1.0),
      );
    });
    final ox = shown.width - d >= 1, oy = shown.height - d >= 1;
    void zoomBy(double f) => setState(() {
      _changed = true;
      _zoom = (_zoom * f).clamp(1.0, kPhotoZoomMax);
    });
    return Panner(
      label: l?.profilePhotoDragHint ?? 'Drag to move, pinch or spread to zoom',
      onStart: () => _zoomAtStart = _zoom,
      onMove: _saving
          ? null
          : (delta, scale) => _move(
              d,
              delta,
              (_zoomAtStart * scale).clamp(1.0, kPhotoZoomMax),
            ),
      value: pct(at),
      increasedValue: pct(at + .1),
      decreasedValue: pct(at - .1),
      onIncrease: _saving ? null : () => step(.2),
      onDecrease: _saving ? null : () => step(-.2),
      actions: _saving ? null : {
        CustomSemanticsAction(label: l?.profilePhotoZoomIn ?? 'Zoom in'): () =>
            zoomBy(1.25),
        CustomSemanticsAction(
          label: l?.profilePhotoZoomOut ?? 'Zoom out',
        ): () =>
            zoomBy(1 / 1.25),
        if (ox) ...{
          CustomSemanticsAction(label: l?.profilePhotoPanLeft ?? 'Pan left'):
              () => pan(-.2, 0),
          CustomSemanticsAction(
            label: l?.profilePhotoPanRight ?? 'Pan right',
          ): () =>
              pan(.2, 0),
        },
        if (oy) ...{
          CustomSemanticsAction(label: l?.profilePhotoPanUp ?? 'Pan up'): () =>
              pan(0, -.2),
          CustomSemanticsAction(label: l?.profilePhotoPanDown ?? 'Pan down'):
              () => pan(0, .2),
        },
      },
      child: _well(
        p,
        w,
        h,
        Stack(
          children: [
            Positioned(
              left: left,
              top: top,
              width: shown.width,
              height: shown.height,
              child: Image(
                image: ResizeImage(
                  FileImage(File(path)),
                  width: px,
                  height: px,
                  policy: ResizeImagePolicy.fit,
                ),
                fit: BoxFit.fill,
                excludeFromSemantics: true,
              ),
            ),
            // The veil: the well's own colour, see-through, everywhere but
            // the circle.
            Positioned.fill(
              child: CustomPaint(
                painter: _CircleVeil(
                  hole: circle,
                  veil: p.card2.withValues(alpha: .65),
                  ring: p.ink.withValues(alpha: .3),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// The inset the photo sits in: the app's raised-surface colour and large
  /// radius, clipping whatever overflows.
  Widget _well(P p, double w, double h, Widget child) => ClipRRect(
    borderRadius: R.rLg,
    child: Container(width: w, height: h, color: p.card2, child: child),
  );

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final has = _path != null;
    return SafeArea(
      // Scrolls only when it does not fit (landscape, large text), where Save
      // would otherwise be cut off. Content that fits does not scroll, so the
      // scroll view takes no drags and every drag still moves the photo.
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(S.x5),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Title and a close, like Log food: drag-to-dismiss is off so a
            // drag can move the photo, and this is the visible way out.
            Row(
              children: [
                Expanded(
                  child: Text(
                    l?.profilePhotoEdit ?? 'Edit photo',
                    style: F.t2.copyWith(color: p.ink),
                  ),
                ),
                Pressable(
                  semanticLabel: l?.logFoodClose ?? 'Close',
                  // Closing mid-save would let a second sheet open on the old photo.
                  onTap: _saving ? null : () => Navigator.of(context).pop(),
                  child: Icon(LucideIcons.x, size: 20, color: p.ink3),
                ),
              ],
            ),
            if (has) ...[
              const SizedBox(height: S.x2),
              Text(
                l?.profilePhotoDragHint ?? 'Drag to move, pinch or spread to zoom',
                style: F.cap.copyWith(color: p.ink2, height: 1.5),
              ),
            ],
            const SizedBox(height: S.x4),
            LayoutBuilder(
              builder: (c, box) {
                final w = box.maxWidth;
                final h = math.min(w, MediaQuery.sizeOf(c).height * .42);
                return _adjuster(c, w, h);
              },
            ),
            const SizedBox(height: S.x4),
            // The Share screen's photo rows, words and all: one way to pick
            // and drop a photo across the app.
            // Flat and card2, like the photo well above it: both are insets in
            // the sheet. A raised card on a card-coloured sheet was all shadow.
            Surface(
              pad: const EdgeInsets.symmetric(horizontal: S.x4),
              color: p.card2,
              elevation: 0,
              child: Column(
                children: [
                  SetRow(
                    LucideIcons.imagePlus,
                    C.purple,
                    has
                        ? (l?.activityShareChangePhoto ?? 'Change photo')
                        : (l?.activityShareAddPhoto ?? 'Add a photo'),
                    onTap: _saving || _validating ? null : _choose,
                  ),
                  if (has) ...[
                    Divider(color: p.line, height: 1),
                    SetRow(
                      LucideIcons.trash2,
                      C.red,
                      l?.activityShareRemovePhoto ?? 'Remove the photo',
                      chevron: false,
                      onTap: _saving ? null : _remove,
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: S.x5),
            if (_error != null) ...[
              Semantics(
                key: _errorKey,
                liveRegion: true,
                child: Text(_error!, style: F.cap.copyWith(color: p.on(C.red))),
              ),
              const SizedBox(height: S.x3),
            ],
            BigButton(
              l?.actionSave ?? 'Save',
              icon: LucideIcons.check,
              busy: _saving,
              // Nothing changed is still a Save that closes, not a dead one.
              onTap: _saving || _validating
                  ? null
                  : _changed
                  ? _save
                  : () => Navigator.of(context).pop(),
            ),
          ],
        ),
      ),
    );
  }
}

class _CircleVeil extends CustomPainter implements GuideDecoration {
  final Rect hole;
  final Color veil, ring;
  _CircleVeil({required this.hole, required this.veil, required this.ring});

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawPath(
      Path()
        ..fillType = PathFillType.evenOdd
        ..addRect(Offset.zero & size)
        ..addOval(hole),
      Paint()..color = veil,
    );
    canvas.drawOval(
      hole,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1
        ..color = ring,
    );
  }

  @override
  bool shouldRepaint(_CircleVeil old) =>
      old.hole != hole || old.veil != veil || old.ring != ring;
}

/// Display name for a language code, sourced from a small hardcoded table.
/// Add a row here when a contributor's `app_<code>.arb` lands — nothing else
/// to touch; the picker below only ever offers what [AppLocalizations]
/// actually has translations for.
const Map<String, String> _kLanguageNames = {
  'en': 'English',
  'es': 'Español',
  'fr': 'Français',
  'it': 'Italiano',
  'de': 'Deutsch',
  'zh': '中文',
  'hi': 'हिन्दी',
  'ru': 'Русский',
  'th': 'ไทย',
  'pt': 'Português (Brasil)',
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
    sheetAnimationStyle: sheetMotion(c),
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
                selected: ctrl.code == code,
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
  return '${v < 10 ? displayFixed(v, 1) : v.round()} ${units[i]}';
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
  final _storage = DetailLoad<int?>('profile-storage');

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final about = About.undated(_storage.key, [Localizations.localeOf(context)]);
    final current = _storage.section(_storage.key);
    if (current?.about != about) {
      _load(about, current == null ? LoadCause.initial : LoadCause.dependencies);
    }
  }

  @override
  void dispose() {
    _storage.dispose();
    super.dispose();
  }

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
    _readYear();
  }

  WrapSource? _year;
  int _yearRead = 0;

  Future<void> _readYear() async {
    final read = ++_yearRead;
    final app = context.read<AppState>();
    final wrap = await loadWrap(app.repo, yearInProfile(DateTime.now()));
    if (mounted && read == _yearRead) setState(() => _year = wrap);
  }

  Future<void> _readVersion() async {
    try {
      final i = await PackageInfo.fromPlatform();
      if (mounted) setState(() => _version = '${i.version} (${i.buildNumber})');
    } catch (_) {/* no version, no row */}
  }

  void _load(About about, LoadCause cause) {
    final app = context.read<AppState>();
    _storage.refresh(about, cause,
        () async => app.repo == null ? null : await app.dataFileBytes(),
        (_) => about);
  }

  Future<void> _open(BuildContext c, Widget w) async {
    await goto(c, w);
    // Import and reset can change the file while this route is covered.
    if (!mounted) return;
    _load(_storage.section(_storage.key)!.about, LoadCause.lifecycle);
    _readYear();
  }

  @override
  Widget build(BuildContext c) => ShownScope(
        source: _storage,
        builder: (c) => ProfileHomeView(
          stats: ProfileStats(
            sources: liveSources(c.read<AppState>()).length,
            storageBytes: Shown.failed(c, _storage.key)
                ? null : Shown.data<int>(c, _storage.key),
          ),
          version: _version,
          hasBand: c.select<AppState, bool>((a) => a.isPaired),
          onDevices: () => _open(c, const MyDevices()),
          onSection: (sec) => _open(c, MoreSettings(section: sec)),
          onEdit: () => _open(c, const EditProfile()),
          onConnections: () => _open(c, const ConnectedApps()),
          onVersionTap: () => _tapVersion(c),
          year: _year?.year.year,
          onYear: () => openWrap(c, _year!),
          onHelp: () => _open(c, helpScreenFor(c)),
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
  /// The year there is a wrap for; null draws no row.
  final int? year;
  final VoidCallback? onDevices,
      onEdit,
      onConnections,
      onHelp,
      onVersionTap,
      onYear;
  final ValueChanged<SettingsSection>? onSection;

  const ProfileHomeView(
      {super.key,
      this.stats,
      this.version = '',
      this.hasBand = true,
      this.year,
      this.onYear,
      this.onDevices,
      this.onSection,
      this.onEdit,
      this.onConnections,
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
                  if (year case final y?)
                    SetRow(LucideIcons.calendar, C.orange,
                        l?.wrapTitle('$y') ?? 'Your $y',
                        onTap: onYear),
                ]),
                // One page each; the old single Settings page, split. Language
                // lives in App settings; Connections is a page of its own.
                settingsGroup(c, l?.profileSettingsRow ?? 'Settings', [
                  // Always shown: Heart rate alert (any HR sensor) lives in
                  // this section even without a paired band.
                  SetRow(LucideIcons.sparkles, C.purple,
                      l?.coachNavTitle ?? 'Coach',
                      sub: coachSubtitle(c) ?? l?.coachNotSetUp ?? 'Not set up',
                      onTap: () => goto(c, const CoachSetup())),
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
                  SetRow(LucideIcons.plug, C.purple,
                      l?.profileConnectedApps ?? 'Connections',
                      sub: l?.profileConnectedAppsSub ??
                          'Health apps, intervals.icu, weather, calendar, '
                              'Hue',
                      onTap: onConnections),
                  SetRow(LucideIcons.chartLine, C.teal,
                      settingsSectionTitle(c, SettingsSection.analytics),
                      sub: l?.profileSettingsAnalyticsSub ??
                          'Sleep staging, steps, re-analysing',
                      onTap: () => onSection?.call(SettingsSection.analytics)),
                  SetRow(LucideIcons.database, C.green,
                      settingsSectionTitle(c, SettingsSection.data),
                      sub: l?.profileSettingsDataSub ??
                          'Export, backup, import',
                      valueSection: 'profile-storage',
                      value: s?.storageBytes == null
                          ? (Shown.has(c, 'profile-storage') ? '' : Figure.absent)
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
                          'Source code. A star helps.',
                      external: true,
                      onTap: () => open3rdPartyLink(kGithubUrl)),
                  SetRow.brand(brandGlyph('assets/icons/reddit.svg'), C.orange,
                      l?.profileRedditTitle ?? 'Reddit',
                      sub: l?.profileRedditSub ??
                          'r/OpenStrap',
                      external: true,
                      onTap: () => open3rdPartyLink(kRedditUrl)),
                  SetRow.brand(brandGlyph('assets/icons/discord.svg'),
                      C.indigo, l?.profileDiscordTitle ?? 'Discord',
                      sub: l?.profileDiscordSub ??
                          'Chat with users and builders',
                      external: true,
                      onTap: () => open3rdPartyLink(kDiscordUrl)),
                  SetRow(LucideIcons.heartHandshake, C.pink,
                      l?.profileSponsorTitle ?? 'Sponsor',
                      sub: l?.profileSponsorSub ??
                          'Help fund the project',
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
                  SetRow(LucideIcons.messageSquareWarning, C.orange,
                      l?.settingsReportIssueRowTitle ?? 'Report an issue',
                      onTap: () => goto(c, const ReportIssueScreen())),
                  SetRow(LucideIcons.scale, C.n500,
                      l?.settingsNoticesLicencesRowTitle ??
                          'Notices and licences',
                      sub: l?.settingsNoticesLicencesRowSub ??
                          'Trademarks, data sources, open-source licences',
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
