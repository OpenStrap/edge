// VOICE CUES — pick a spoken voice for workout prompts. The pack list is
// fetched only when this screen opens (or Refresh is tapped); nothing is
// downloaded until a Download is tapped. Packs and languages come from the
// catalog, so a new language shows up here without an app update.

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../l10n/app_localizations.dart';
import '../../voice/voice_catalog.dart';
import '../../voice/voice_cues.dart';
import '../../voice/voice_models.dart';
import '../../voice/voice_store.dart';
import '../screens/metric_detail.dart' show detailScaffold;
import '../ui2.dart';
import 'profile.dart' show SetRow, settingsGroup;

/// Native names for the app's own locales; anything else shows its code.
const _langNames = {
  'ar': 'العربية',
  'en': 'English',
  'de': 'Deutsch',
  'es': 'Español',
  'fr': 'Français',
  'it': 'Italiano',
  'pt': 'Português',
  'hi': 'हिन्दी',
  'ru': 'Русский',
  'zh': '中文',
  'th': 'ไทย',
};

String _langName(String code) => _langNames[voiceLangOf(code)] ?? code;

/// Whole megabytes, in the unit the rest of the app uses for this language
/// (the localized `dataSizeMb`, so French reads "Mo", not "MB"). Packs are
/// always more than a megabyte; anything smaller still reads as 1.
String _size(AppLocalizations? l, int bytes) {
  final mb = (bytes / 1000000).round().clamp(1, 1 << 30);
  return l?.dataSizeMb(mb) ?? '$mb MB';
}

class VoiceCuesScreen extends StatefulWidget {
  const VoiceCuesScreen({
    super.key,
    this.store,
    this.loadCatalog,
    this.playDemo,
    this.stopDemo,
    this.appLang,
    this.catalogCurrent = true,
  });

  /// Seams for tests; production uses the real store, catalog and player.
  final VoiceStore? store;
  final Future<List<VoicePack>> Function({bool forceRefresh})? loadCatalog;
  final Future<void> Function(VoicePack)? playDemo;
  final Future<void> Function()? stopDemo;
  final String? appLang;

  /// Test seam: whether a list from [loadCatalog] counts as current. The real
  /// loader reports this itself.
  final bool catalogCurrent;

  @override
  State<VoiceCuesScreen> createState() => _VoiceCuesScreenState();
}

class _VoiceCuesScreenState extends State<VoiceCuesScreen> {
  List<VoicePack>? _packs;
  bool _loading = true, _failed = false, _more = false;
  // True only for a list fetched (or cached within the hour) by the last load.
  bool _current = false;
  final _progress = <String, double>{};
  final _errors = <String>{};
  final _sampleFailed = <String>{};
  String? _demoId;

  VoiceStore get _store => widget.store ?? VoiceStore.instance;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    if (_demoId != null) (widget.stopDemo ?? VoiceCues.stop)();
    super.dispose();
  }

  Future<void> _load({bool force = false}) async {
    setState(() {
      _loading = true;
      _failed = false;
    });
    try {
      final List<VoicePack> all;
      final bool current;
      final seam = widget.loadCatalog;
      if (seam != null) {
        all = await seam(forceRefresh: force);
        current = widget.catalogCurrent;
      } else {
        final r = await VoiceCatalog.loadChecked(forceRefresh: force);
        all = r.packs;
        current = r.current;
      }
      if (!mounted) return;
      setState(() {
        _packs = all;
        _current = current;
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _failed = true;
        _current = false;
      });
    }
  }

  Future<void> _install(VoicePack p) async {
    if (_progress.containsKey(p.id)) return;
    setState(() {
      _progress[p.id] = 0;
      _errors.remove(p.id);
    });
    try {
      // The first voice turns cues on: downloading one asks for them. A later
      // voice or an update leaves a switched-off switch alone. Read what is on
      // disk first: a failed start has not, and would call any voice the first.
      final choices = _store.enabledChoices;
      await _store.init();
      final first = _store.installedPacks.isEmpty;
      await _store.install(p, onProgress: (f) {
        final prev = _progress[p.id];
        if (!mounted ||
            (prev != null && (prev * 100).round() == (f * 100).round())) {
          return;
        }
        setState(() => _progress[p.id] = f);
      });
      // Still the only one, and the switch untouched since: neither a second
      // first download nor this one undoes a switch turned off meanwhile.
      if (first &&
          _store.installedIds.length == 1 &&
          _store.enabledChoices == choices) {
        await _store.setEnabled(true);
      }
    } catch (_) {
      // VoiceInstallException, or anything the store did not translate.
      if (mounted) _errors.add(p.id);
    } finally {
      if (mounted) setState(() => _progress.remove(p.id));
    }
  }

  Future<void> _remove(VoicePack p) async {
    final l = AppLocalizations.of(context);
    final used = await _store.bytesOnDisk(p.id);
    if (!mounted) return;
    final ok = await confirmRemove(
      context,
      title: l?.voiceCuesRemoveTitle ?? 'Remove this voice?',
      // Promise a re-download only if the catalog we just fetched lists the
      // pack, and say it is gone only if that same catalog lacks it. A failed
      // or stale load promises neither.
      body: !_current || _packs == null
          ? (l?.voiceCuesRemoveBodyUnsure(_size(l, used)) ??
              'This frees ${_size(l, used)}. It may not be available to download again.')
          : !_packs!.any((v) => v.id == p.id)
              ? (l?.voiceCuesRemoveBodyGone(_size(l, used)) ??
                  'This frees ${_size(l, used)}. It is no longer offered, so it can\'t be downloaded again.')
              : (l?.voiceCuesRemoveBody(_size(l, used)) ??
                  'This frees ${_size(l, used)}. You can download it again later.'),
      remove: l?.voiceCuesRemove ?? 'Remove',
      keep: l?.voiceCuesKeep ?? 'Keep it',
    );
    if (ok) await _store.remove(p.id);
  }

  Future<void> _sample(VoicePack p) async {
    if (_demoId == p.id) {
      setState(() => _demoId = null);
      await (widget.stopDemo ?? VoiceCues.stop)();
      return;
    }
    setState(() {
      _demoId = p.id;
      _sampleFailed.remove(p.id);
    });
    try {
      await (widget.playDemo ?? VoiceCues.playDemo)(p);
    } catch (_) {
      if (mounted && _demoId == p.id) _sampleFailed.add(p.id);
    }
    // Ended, failed, 404 or replaced: only reset if this row still owns it.
    if (mounted && _demoId == p.id) setState(() => _demoId = null);
  }

  @override
  Widget build(BuildContext c) {
    final l = AppLocalizations.of(c);
    final p = P.of(c);
    final lang = widget.appLang ?? Localizations.localeOf(c).languageCode;
    return AnimatedBuilder(
      animation: _store,
      builder: (c, _) => detailScaffold(
        c,
        l?.voiceCuesTitle ?? 'Voice cues',
        [
          Surface(
            pad: const EdgeInsets.symmetric(horizontal: S.x4),
            child: SetRow(LucideIcons.volume2, C.blue,
                l?.voiceCuesSwitchTitle ?? 'Voice cues',
                sub: l?.voiceCuesRowSub ??
                    'Spoken rest and finish prompts in workouts',
                toggle: _store.enabled,
                chevron: false,
                onTap: () => _store.setEnabled(!_store.enabled)),
          ),
          const SizedBox(height: S.x4),
          if (_loading)
            Padding(
              padding: const EdgeInsets.all(S.x6),
              child: Center(
                child: Column(children: [
                  const CircularProgressIndicator(),
                  const SizedBox(height: S.x3),
                  Text(l?.voiceCuesLoading ?? 'Loading voices',
                      style: F.cap.copyWith(color: p.ink3)),
                ]),
              ),
            )
          else if (_failed) ...[
            StatusCard(
              l?.voiceCuesUnavailable ??
                  'Voices could not be loaded. Check your connection and try again.',
              '',
              fix: l?.voiceCuesRetry ?? 'Try again',
              icon: LucideIcons.cloudOff,
              onFix: () => _load(force: true),
            ),
            // what is already on the phone stays usable and removable
            if (_store.installedPacks.isNotEmpty) ...[
              const SizedBox(height: S.x4),
              ..._lists(c, lang),
            ],
          ] else
            ..._lists(c, lang),
        ],
        trailing: Pressable(
          onTap: _loading ? null : () => _load(force: true),
          semanticLabel: l?.voiceCuesRefresh ?? 'Refresh',
          child: Icon(LucideIcons.refreshCw, size: 20, color: p.ink2),
        ),
      ),
    );
  }

  List<Widget> _lists(BuildContext c, String lang) {
    final l = AppLocalizations.of(c);
    // Installed packs stay listed (and removable) even if the catalog dropped
    // them or never loaded.
    final cat = _packs ?? const <VoicePack>[];
    final ids = {for (final v in cat) v.id};
    final all = VoiceCatalog.orderedFor(
        [...cat, for (final v in _store.installedPacks) if (!ids.contains(v.id)) v], lang);
    if (all.isEmpty) {
      return [
        Text(l?.voiceCuesEmpty ?? 'No voices are available yet.',
            style: F.body.copyWith(color: P.of(c).ink3)),
      ];
    }
    final code = voiceLangOf(lang);
    final mine = all.where((v) => voiceLangOf(v.lang) == code).toList();
    final others = all.where((v) => voiceLangOf(v.lang) != code).toList();
    List<Widget> group(List<VoicePack> ps) {
      final langs = <String>[];
      for (final v in ps) {
        final g = voiceLangOf(v.lang);
        if (!langs.contains(g)) langs.add(g);
      }
      return [
        for (final g in langs) ...[
          settingsGroup(c, _langName(g),
              [for (final v in ps.where((v) => voiceLangOf(v.lang) == g)) _row(c, v)]),
          const SizedBox(height: S.x4),
        ],
      ];
    }

    return [
      ...group(mine),
      if (others.isNotEmpty && mine.isNotEmpty)
        Pressable(
          onTap: () => setState(() => _more = !_more),
          semanticLabel: l?.voiceCuesMoreLanguages ?? 'More languages',
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: S.x3),
            child: Row(children: [
              Expanded(
                child: Text(l?.voiceCuesMoreLanguages ?? 'More languages',
                    style: F.body.copyWith(color: P.of(c).ink)),
              ),
              Icon(_more ? LucideIcons.chevronUp : LucideIcons.chevronDown,
                  size: 18, color: P.of(c).ink3),
            ]),
          ),
        ),
      if (others.isNotEmpty && (_more || mine.isEmpty)) ...group(others),
    ];
  }

  Widget _row(BuildContext c, VoicePack v) {
    final l = AppLocalizations.of(c);
    final p = P.of(c);
    final installed = _store.isInstalled(v.id);
    final active = _store.activeId == v.id;
    final busy = _progress[v.id];
    final iv = _store.installedVersion(v.id);
    final outdated = installed && iv != null && v.version > iv && v.sha256.isNotEmpty;
    final gender = switch (v.gender.toLowerCase()) {
      'male' => l?.voiceCuesMale ?? 'Male',
      'female' => l?.voiceCuesFemale ?? 'Female',
      _ => v.gender,
    };
    final playing = _demoId == v.id;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: S.x1),
      child: Row(children: [
        Pressable(
          onTap: () => _sample(v),
          semanticLabel: playing
              ? (l?.voiceCuesStopSample ?? 'Stop sample')
              : (l?.voiceCuesPlaySample ?? 'Play sample'),
          child: Icon(playing ? LucideIcons.square : LucideIcons.play,
              size: 20, color: p.ink2),
        ),
        const SizedBox(width: S.x2),
        Expanded(
          child: Pressable(
            onTap: installed && !active ? () => _store.setActive(v.id) : null,
            semanticLabel: installed && !active
                ? '$gender, ${l?.voiceCuesUseThis ?? 'Use this voice'}'
                : gender,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: S.x2),
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(gender, style: F.body.copyWith(color: p.ink)),
                    Text(
                      _errors.contains(v.id)
                          ? (l?.voiceCuesInstallFailed ??
                              'The download failed. Try again.')
                          : _sampleFailed.contains(v.id)
                              ? (l?.voiceCuesSampleFailed ??
                                  'Could not play the sample. Check your connection.')
                              : _size(l, v.bytes),
                      style: F.cap.copyWith(
                          color: _errors.contains(v.id) ||
                                  _sampleFailed.contains(v.id)
                              ? p.on(C.red)
                              : p.ink3),
                    ),
                  ]),
            ),
          ),
        ),
        const SizedBox(width: S.x2),
        Flexible(
          child: Wrap(
            alignment: WrapAlignment.end,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: S.x2,
            children: [
        if (busy != null)
          Text(
              l?.voiceCuesDownloading((busy * 100).round().toString()) ??
                  'Downloading ${(busy * 100).round()}%',
              style: F.cap.copyWith(color: p.ink3))
        else if (!installed)
          Pressable(
            onTap: () => _install(v),
            child: Text(l?.voiceCuesDownload ?? 'Download',
                style: F.cap
                    .copyWith(color: p.on(C.blue), fontWeight: FontWeight.w600)),
          )
        else ...[
          if (outdated)
            Pressable(
              onTap: () => _install(v),
              child: Text(l?.voiceCuesUpdate ?? 'Update',
                  style: F.cap.copyWith(
                      color: p.on(C.blue), fontWeight: FontWeight.w600)),
            ),
          if (active && _store.enabled)
            Text(l?.voiceCuesInUse ?? 'In use',
                style: F.cap
                    .copyWith(color: p.on(C.green), fontWeight: FontWeight.w600)),
          Pressable(
            onTap: () => _remove(v),
            semanticLabel: l?.voiceCuesRemove ?? 'Remove',
            child: Icon(LucideIcons.trash2, size: 20, color: p.ink3),
          ),
        ],
            ],
          ),
        ),
      ]),
    );
  }
}
