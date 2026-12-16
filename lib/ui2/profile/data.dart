// Your data — getting it out, keeping a copy, bringing one back.
//
// Everything here was already written, tested, and reachable from nothing.
// `csv_export.dart`, `LocalDb.exportCopy`, `auto_backup.dart` and the four
// importers all existed; the only code that read the whole database out of
// the app was the UPLOAD path. So the app told the user to "export first"
// immediately before the one destructive action in it, and there was no
// export; and the automatic backup defaulted to off with no way to turn it
// on, which made the foreground hook a permanent no-op and the new-phone
// story "you don't have one".
//
// A local-first app whose data cannot leave is not local-first, it is trapped.

import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../data/auto_backup.dart';
import '../../data/csv_export.dart';
import '../../data/day_label.dart' show dayLabelOf;
import '../../compute/derivation_engine.dart' show CompactStep;
import '../../data/db.dart';
import '../../data/export_retention.dart';
import '../../data/substrate_archive.dart' show SubstrateArchivePolicy;
import '../../import/backup_crypto.dart';
import '../../l10n/app_localizations.dart';
import '../../l10n/date_text.dart' show displayDate, displayDay;
import '../../state/app_state.dart';
import '../../state/clock_format.dart' show formatClockOf;
import '../../state/vitals_only.dart';
import '../activity/share.dart' show shareOrigin;
import '../onboarding/welcome.dart'
    show
        ImportOutcome,
        ImportReport,
        PassphraseCancelled,
        askBackupPassphrase,
        runImport;
import '../screens/home_screen.dart' show dbRebuiltCard;
import '../ui2.dart';
import 'phone_import.dart';
import 'profile.dart';
import '../screens/detail_load.dart';

/// What an action has to say for itself: the line to show, and whether it is a
/// failure. Without the second half every outcome rendered as "Done ✓".
typedef _Note = (String text, bool failed);

/// The Data & storage page's four rows each open this screen on one part.
/// Storage carries Rebuild too: both are about what is kept on the phone.
enum DataSection { export, backup, import, storage }

class DataScreen extends StatefulWidget {
  /// Null draws every part, as the single Your data screen did.
  final DataSection? section;
  const DataScreen({super.key, this.section});

  @override
  State<DataScreen> createState() => _DataScreenState();
}

typedef _Breakdown = ({
  Map<String, int> tables,
  bool approximate,
  bool incomplete,
  int freeBytes,
});

/// A compaction or a shorter retention window supersedes measurements
/// already in flight. Each measurement can finish independently.
class _StorageLoad implements SectionSource {
  final policy = DetailLoad<SubstrateArchivePolicy>('archive-window');
  final disk = DetailLoad<int>('database-size');
  final tables = DetailLoad<_Breakdown>('storage-tables');
  late final _changes = Listenable.merge([policy, disk, tables]);

  @override
  void addListener(VoidCallback listener) => _changes.addListener(listener);
  @override
  void removeListener(VoidCallback listener) => _changes.removeListener(listener);

  @override
  SectionState<Object?>? section(Object key) =>
      policy.section(key) ?? disk.section(key) ?? tables.section(key);

  void refresh(Locale locale, bool breakdown, LoadCause cause) {
    void read<T>(DetailLoad<T> model, Future<T> Function() query) {
      final about = About.undated(model.key, [locale]);
      model.refresh(about, cause, query, (_) => about);
    }

    read(policy, LocalDb.substrateArchivePolicy);
    read(disk, LocalDb.databaseBytesOnDisk);
    if (breakdown) read(tables, LocalDb.storageByTable);
  }

  void dispose() {
    policy.dispose();
    disk.dispose();
    tables.dispose();
  }
}

class _DataScreenState extends State<DataScreen> {
  bool _busy = false;
  String? _note;

  /// Whether [_note] is a failure. Every outcome used to render as "Done" with
  /// a green check — a thrown FileSystemException from the export included.
  bool _noteFailed = false;
  ImportOutcome? _outcome;

  final _storage = _StorageLoad();
  Locale? _locale;

  /// The compaction step in progress, shown under the spinner.
  String? _progress;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final locale = Localizations.localeOf(context);
    if (_locale == locale) return;
    final cause = _locale == null ? LoadCause.initial : LoadCause.dependencies;
    _locale = locale;
    _measure(cause);
  }

  @override
  void didUpdateWidget(DataScreen old) {
    super.didUpdateWidget(old);
    if (old.section != widget.section) _measure(LoadCause.filter);
  }

  void _measure(LoadCause cause) {
    if (mounted && (widget.section == null || widget.section == DataSection.storage)) {
      _storage.refresh(_locale!, widget.section == DataSection.storage, cause);
    }
  }

  @override
  void dispose() {
    _storage.dispose();
    super.dispose();
  }

  void _say(String s, {bool failed = false}) {
    if (mounted) {
      setState(() {
        _note = s;
        _noteFailed = failed;
      });
    }
  }

  /// Run [job] with the screen locked, reporting whatever it says or throws.
  ///
  /// Every action on this screen is slow, destructive-adjacent or both, and a
  /// second tap while one is running would race the first over the same files.
  Future<void> _run(Future<_Note> Function() job) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _note = null;
      _outcome = null;
    });
    final l = AppLocalizations.of(context);
    try {
      final (text, failed) = await job();
      _say(text, failed: failed);
    } on PassphraseCancelled {
      // Closing the passphrase prompt is a decision. "Failed:" over it would
      // report the user's own choice back to them as a fault.
    } catch (e) {
      _say(l?.dataFailed(e.toString()) ?? 'Failed: $e',
          failed: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<_Note> _exportCsv() async {
    final l = AppLocalizations.of(context);
    // Read before the export runs: an anchor taken after a multi-second await
    // may be measuring a screen the user has already left.
    final origin = shareOrigin(context);
    final res = await exportCsvFiles(kCsvExportSets);
    if (res.paths.isEmpty) {
      return res.hasFailures
          ? (l?.dataNothingExportedFailed(res.failed.join(', ')) ??
                  'Nothing exported (${res.failed.join(', ')} failed).',
              true)
          : (l?.dataNothingToExportYet ?? 'Nothing to export yet.', false);
    }
    final shared = await Share.shareXFiles([for (final p in res.paths) XFile(p)],
        subject: 'OpenStrap export', sharePositionOrigin: origin);
    if (shared.status == ShareResultStatus.dismissed) return ('', false);
    final n = res.paths.length;
    final failed = res.hasFailures
        ? ' ${l?.dataSetsFailed(res.failed.length, res.failed.join(', ')) ?? '${res.failed.length} set(s) failed: ${res.failed.join(', ')}.'}'
        : '';
    return (
      (l?.dataFilesShared(n) ?? '$n file${n == 1 ? '' : 's'} shared.') + failed,
      res.hasFailures
    );
  }

  /// Minute-by-minute heart rate for a chosen range. The picker is bounded to
  /// the derived days that exist, and its heading says which those are, so
  /// "what range is there" is answered before anything is chosen.
  Future<_Note> _exportHeartRate() async {
    final days = await LocalDb.availableDayIds();
    if (!mounted) return ('', false);
    final l = AppLocalizations.of(context);
    if (days.isEmpty) {
      return (l?.dataNothingToExportYet ?? 'Nothing to export yet.', false);
    }
    DateTime parse(String d) => DateTime.parse(d);
    final first = parse(days.last), last = parse(days.first);
    final range = await showDateRangePicker(
      context: context,
      firstDate: first,
      lastDate: last,
      initialDateRange: DateTimeRange(
        start: () {
          final week = DateTime(last.year, last.month, last.day - 6);
          return week.isBefore(first) ? first : week;
        }(),
        end: last,
      ),
      helpText: l?.dataHeartRateRangeHelp(displayDay(days.last, l), displayDay(days.first, l)) ??
          'Heart rate is kept from ${days.last} to ${days.first}',
    );
    if (range == null || !mounted) return ('', false);
    final origin = shareOrigin(context);
    final path = await exportHeartRateCsv(
        dayLabelOf(range.start), dayLabelOf(range.end));
    if (path == null) {
      return (l?.dataNothingToExportYet ?? 'Nothing to export yet.', false);
    }
    final shared = await Share.shareXFiles([XFile(path)],
        subject: 'OpenStrap heart rate', sharePositionOrigin: origin);
    if (shared.status == ShareResultStatus.dismissed) return ('', false);
    return (l?.dataFilesShared(1) ?? '1 file shared.', false);
  }

  Future<_Note> _exportDb() async {
    final l = AppLocalizations.of(context);
    final origin = shareOrigin(context);
    // VACUUM INTO — a transactionally consistent snapshot, not a file copy.
    final path = await _manualExportCopy();
    final shared = await Share.shareXFiles([XFile(path)],
        subject: 'OpenStrap database', sharePositionOrigin: origin);
    if (shared.status == ShareResultStatus.dismissed) return ('', false);
    return (
      l?.dataDatabaseShared ?? 'Database shared. It is the complete copy.',
      false
    );
  }

  /// A full snapshot in the manual-export folder, with older exports swept.
  ///
  /// Each one is the whole health record, and the share sheet is handed the
  /// file without ever telling us when it is done with it, so they used to
  /// pile up in temp forever. The sweep runs after the new copy exists and
  /// keeps the previous export too, in case its share sheet is still open.
  Future<String> _manualExportCopy() async {
    final dir = await sharedExportDir();
    final path = await LocalDb.exportCopy(into: dir);
    await pruneSharedExports(dir, current: path);
    await pruneLegacyRootExports(dir.parent);
    return path;
  }

  /// The same VACUUM'd snapshot as [_exportDb], sealed with AES-256-GCM under
  /// a key derived from a passphrase this app never stores.
  ///
  /// The plaintext intermediate is deleted whatever happens: an encrypted
  /// backup that leaves a readable copy of the whole health record in the
  /// share directory has encrypted nothing.
  Future<_Note> _exportEncrypted() async {
    final pass = await askBackupPassphrase(context, creating: true);
    if (pass == null) return ('', false); // cancelled
    if (!mounted) return ('', false);
    final l = AppLocalizations.of(context);
    final origin = shareOrigin(context);
    final plain = await _manualExportCopy();
    final dest = '$plain.osbk';
    try {
      // 210 000 PBKDF2 rounds is seconds of solid CPU. On the UI isolate that
      // is a frozen app; nothing in the crypto path touches a plugin, which is
      // what makes the worker legal.
      await Isolate.run(
          () => encryptBackupFile(File(plain), File(dest), pass));
    } finally {
      try {
        await File(plain).delete();
      } catch (_) {}
    }
    final shared = await Share.shareXFiles([XFile(dest)],
        subject: 'OpenStrap encrypted backup', sharePositionOrigin: origin);
    if (shared.status == ShareResultStatus.dismissed) return ('', false);
    return (
      l?.dataEncryptedBackupShared ??
          'Encrypted backup shared. Without that passphrase nobody can open it — '
              'including this app, and including us.',
      false
    );
  }

  /// Step to the next archive window. A shorter one deletes archived days
  /// for good, so it asks first.
  Future<_Note> _stepArchiveWindow(AppState app) async {
    final l = AppLocalizations.of(context);
    final current = await LocalDb.substrateArchivePolicy();
    final next = current.next;
    if (current.keepsLongerThan(next)) {
      if (!mounted) return ('', false);
      final window = _windowLabel(l, next.keepDays);
      final ok = await confirmRemove(
        context,
        title: l?.dataKeepShorterTitle(window) ??
            'Keep $window of raw readings?',
        body: l?.dataKeepShorterBody(window) ??
            'Readings more than about $window before your latest one are '
                'deleted now. Those days keep their scores, but '
                "can't be re-scored after future updates.",
        remove: l?.dataKeepShorterConfirm ?? 'Delete older readings',
        keep: l?.dataKeepShorterCancel ?? 'Keep them',
      );
      if (!ok) return ('', false);
    }
    await app.setSubstrateArchiveWindow(next);
    // A shorter window deletes archived readings now: re-measure.
    _measure(LoadCause.filter);
    return ('', false);
  }

  Future<_Note> _compact(AppState app) async {
    final l = AppLocalizations.of(context);
    try {
      final r = await app.compactDatabase(onStep: (step) {
        if (!mounted) return;
        setState(() => _progress = switch (step) {
              CompactStep.prune =>
                l?.dataCompactPruning ?? 'Clearing old data…',
              CompactStep.vacuum => l?.dataCompactVacuuming ?? 'Compacting…',
            });
      });
      if (r == null) {
        return (
          l?.dataCompactBusy ??
              "A sync or a live session is running. Try again once it's done.",
          true
        );
      }
      int mb(int bytes) => (bytes / (1 << 20)).round();
      _measure(LoadCause.filter);
      if (!r.vacuumed) {
        final free = r.freeBytes;
        return free == null
            ? (
                l?.dataCompactUnknownSpace ??
                    "Old data was cleared, but the phone's free space couldn't "
                        'be read, so the file was not compacted.',
                true
              )
            : (
                l?.dataCompactNoSpace(mb(r.neededBytes), mb(free)) ??
                    'Old data was cleared, but compacting needs '
                        '${mb(r.neededBytes)} MB free and the phone has '
                        '${mb(free)} MB.',
                true
              );
      }
      return (
        l?.dataCompactFreed(mb(r.freedBytes), mb(r.afterBytes)) ??
            'Freed ${mb(r.freedBytes)} MB. The database is now '
                '${mb(r.afterBytes)} MB.',
        false
      );
    } finally {
      if (mounted) setState(() => _progress = null);
    }
  }

  Future<_Note> _reanalyze(AppState app) => reanalyzeEverything(context, app);

  Future<_Note> _backupNow(AppState app) async {
    final l = AppLocalizations.of(context);
    final outcome = await app.runBackupNow();
    if (outcome.error != null) {
      return (l?.dataBackupFailed(outcome.error!) ?? 'Backup failed: ${outcome.error}', true);
    }
    if (!outcome.succeeded) {
      return (l?.dataBackupSkipped ?? 'Backup skipped.', false);
    }
    return (l?.dataBackedUpTo(outcome.path!) ?? 'Backed up to ${outcome.path}', false);
  }

  Future<_Note> _chooseBackupFolder(AppState app) async {
    final l = AppLocalizations.of(context);
    final folder = await AndroidBackupStorage.pick();
    if (folder == null) return ('', false);
    // The grant is already persisted; save it even if the screen closed, and
    // hand it back if saving fails so no unreferenced grant is left behind.
    final current = app.backupFolder?.uri;
    try {
      await app.setBackupFolder(folder);
    } catch (_) {
      if (folder.uri != current) {
        try {
          await AndroidBackupStorage.release(folder);
        } catch (_) {}
      }
      rethrow;
    }
    return (l?.dataBackupFolderSaved ?? 'Backup folder saved.', false);
  }

  Future<_Note> _useDefaultBackupFolder(AppState app) async {
    final l = AppLocalizations.of(context);
    await app.setBackupFolder(null);
    return (l?.dataBackupFolderReset ?? 'Backups go to the app folder again.', false);
  }

  Future<_Note> _import(AppState app) async {
    final l = AppLocalizations.of(context);
    FilePickerResult? picked;
    try {
      picked = await FilePicker.platform
          .pickFiles(allowMultiple: true, withReadStream: false);
    } catch (e) {
      return (
        l?.dataCouldNotOpenPicker(e.toString()) ??
            'Could not open the file picker: $e',
        true
      );
    }
    final paths = (picked?.files ?? const [])
        .map((f) => f.path)
        .whereType<String>()
        .toList();
    // cancelled — not a failure, say nothing
    if (paths.isEmpty) return ('', false);
    final outcome = await runImport(app, paths,
        // Back out mid-decrypt and the next prompt has no screen to open on;
        // treat that as a cancel rather than a dialog thrown at a dead context.
        askPassphrase: () =>
            mounted ? askBackupPassphrase(context) : Future.value(null),
        l: l);
    if (mounted) setState(() => _outcome = outcome);
    return ('', false);
  }

  /// Tables grouped by what a person would recognise. Anything not named
  /// here lands in "Everything else", so the parts never silently drop one.
  static const _readingTables = {
    'decoded_onehz', 'decoded_rr', 'samples', 'events', 'external_hr',
  };
  // raw_archive_frames is where frames live; raw_archive_legacy holds them
  // mid-migration, and an older build after a rollback can recreate raw_archive.
  static const _archiveTables = {
    'substrate_archive', 'raw_archive_frames', 'raw_archive_legacy', 'raw_archive',
  };
  static const _recordingTables = {
    'ecg_raw_packet', 'ecg_reading', 'ecg_reading_packet', 'workout_route',
  };
  static const _scoreTables = {
    'day_result', 'metric_series', 'metric_series_version', 'derived_day',
    'baselines', 'wake_day_features', 'day_checkpoint',
  };

  Widget _breakdownGroup(BuildContext c, AppLocalizations? l, int? disk) {
    final title = l?.storageBreakdownGroup ?? "What's using space";
    final onDisk = SetRow(LucideIcons.hardDrive, C.n500,
        l?.storageOnDisk ?? 'Database on disk',
        valueSection: _storage.disk.key,
        value: disk == null ? Figure.absent : formatBytes(disk),
        chevron: false);
    if (Shown.failed(c, _storage.tables.key)) {
      return settingsGroup(c, title, [
        onDisk,
        SetRow(LucideIcons.triangleAlert, C.orange,
            l?.storageBreakdownFailed ??
                "Couldn't measure this. Open the page again to retry",
            chevron: false),
      ]);
    }
    final b = Shown.data<_Breakdown>(c, _storage.tables.key);
    int? sum(Set<String> names) => b?.tables.entries
        .where((e) => names.contains(e.key))
        .fold<int>(0, (a, e) => a + e.value);
    final named = {
      ..._readingTables, ..._archiveTables, ..._recordingTables, ..._scoreTables,
    };
    final other = b?.tables.entries
        .where((e) => !named.contains(e.key))
        .fold<int>(0, (a, e) => a + e.value);
    // "≈" only where the size is an estimate; free pages are always exact.
    String size(int bytes) =>
        b!.approximate ? '≈ ${formatBytes(bytes)}' : formatBytes(bytes);
    final parts = [
      (LucideIcons.activity, C.red, l?.storageCatReadings ?? 'Second-by-second readings', sum(_readingTables)),
      (LucideIcons.archive, C.teal, l?.storageCatArchive ?? 'Archived raw readings', sum(_archiveTables)),
      (LucideIcons.route, C.blue, l?.storageCatRecordings ?? 'ECG and workout routes', sum(_recordingTables)),
      (LucideIcons.chartLine, C.green, l?.storageCatScores ?? 'Scores and summaries', sum(_scoreTables)),
      (LucideIcons.layers, C.purple, l?.storageCatOther ?? 'Everything else', other),
    ];
    if (b != null) parts.sort((a, b) => b.$4!.compareTo(a.$4!));
    final p = P.of(c);
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      settingsGroup(c, title, [
        onDisk,
        for (final (icon, color, name, bytes) in parts)
          if (bytes == null || bytes > 0)
            SetRow(icon, color, name, key: ValueKey(icon), chevron: false,
                valueSection: _storage.tables.key,
                value: bytes == null ? Figure.absent : size(bytes)),
        if (b != null && b.freeBytes > 0)
          SetRow(LucideIcons.minimize2, C.n500,
              l?.storageCatFree ?? 'Unused space',
              sub: l?.storageCatFreeSub ??
                  'Compact database gives this back to the phone',
              value: formatBytes(b.freeBytes),
              chevron: false),
        // A part that could not be read is left out, not drawn as 0; say so.
        if (b != null && b.incomplete)
          SetRow(LucideIcons.triangleAlert, C.orange,
              l?.storageBreakdownIncomplete ??
                  "Some parts couldn't be measured and are left out. Open "
                      'the page again to retry',
              chevron: false),
      ]),
      if (b != null && b.approximate)
        Padding(
          padding: const EdgeInsets.fromLTRB(S.x4, S.x2, S.x4, 0),
          child: Text(
              l?.storageBreakdownApproxNote ??
                  "Estimated from the data each part holds. Indexes aren't "
                      'included, so the parts add up to less than the file',
              style: F.cap.copyWith(color: p.ink3)),
        ),
    ]);
  }

  @override
  Widget build(BuildContext c) => ShownScope(source: _storage, builder: _build);

  Widget _build(BuildContext c) {
    final disk = Shown.failed(c, _storage.disk.key)
        ? null : Shown.data<int>(c, _storage.disk.key);
    final policy = Shown.failed(c, _storage.policy.key)
        ? null : Shown.data<SubstrateArchivePolicy>(c, _storage.policy.key);
    final app = c.watch<AppState>();
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final last = app.lastBackupAt;
    final folder = app.backupFolder;
    final backupError = app.lastBackupError;
    final folderLabel = folder == null
        ? (l?.dataBackupFolderDefault ?? 'App folder (default)')
        : folder.name.isEmpty
            ? (l?.dataBackupFolder ?? 'Backup folder')
            : folder.name;
    final o = _outcome;
    final rebuilt = dbRebuiltCard(app.dbRebuild);
    final sec = widget.section;
    bool show(DataSection s) => sec == null || sec == s;
    return Scaffold(
      backgroundColor: p.bg,
      body: SafeArea(
        child: Column(children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: S.x4),
            child: NavBar(switch (sec) {
              null => l?.dataNavTitle ?? 'Your data',
              DataSection.export => l?.dataExportGroup ?? 'Export',
              DataSection.backup => l?.dataBackupTitle ?? 'Backup',
              DataSection.import => l?.dataImportTitle ?? 'Import',
              DataSection.storage => l?.dataStorageGroup ?? 'Storage',
            }),
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(S.x4, 0, S.x4, S.x10),
              children: [
                // Home shows this too, on the launch it happened. It belongs
                // here as well because this is the screen someone opens when
                // they notice their food log is empty, and it is the only
                // screen where the card is ALSO an instruction: "Import a
                // file" three rows down reads the quarantined file back.
                // (It is named `openstrap.db.unopenable-<ms>`, not `.db` —
                // `runImport` matches that shape explicitly, because routing
                // on the suffix alone sent a SQLite file into the vendor-CSV
                // importer.)
                if (rebuilt != null &&
                    (show(DataSection.import) || show(DataSection.storage))) ...[
                  rebuilt,
                  const SizedBox(height: S.x5),
                ],
                if (_busy) ...[
                  Center(child: CircularProgressIndicator(color: p.on(C.blue))),
                  if (_progress != null) ...[
                    const SizedBox(height: S.x3),
                    Center(
                        child: Text(_progress!,
                            style: F.cap.copyWith(color: p.ink2))),
                  ],
                  const SizedBox(height: S.x5),
                ],
                if (_note != null && _note!.isNotEmpty) ...[
                  StatusCard(
                      _noteFailed
                          ? (l?.dataThatDidNotWork ?? 'That did not work')
                          : (l?.actionDone ?? 'Done'),
                      _note!,
                      icon: _noteFailed
                          ? LucideIcons.triangleAlert
                          : LucideIcons.check),
                  const SizedBox(height: S.x5),
                ],
                if (app.importRollupError != null) ...[
                  StatusCard(
                    l?.welcomeSummariesDidNotTitle ??
                        'The days landed, the summaries did not',
                    l?.dataSummariesDidNotBodyShort(
                            '${app.importRollupError}') ??
                        'Every imported row is saved, but updating your trends failed (${app.importRollupError}). Trends and insights still show the data you had before.',
                    fix: l?.dataReanalyzeEverything ?? 'Re-analyze everything',
                    icon: LucideIcons.triangleAlert,
                    onFix: _busy ? null : () => _run(() => _reanalyze(app)),
                  ),
                  const SizedBox(height: S.x5),
                ],
                // The onboarding report, not a second copy of it. This
                // screen used to render its own paraphrase, which had already
                // drifted: it lost the rollup error entirely and stated the
                // loss counts in one run-on sentence.
                if (o != null) ...[
                  ImportReport(o),
                  const SizedBox(height: S.x5),
                ],
                if (show(DataSection.export)) ...[
                settingsGroup(c, l?.dataExportGroup ?? 'Export', [
                  SetRow(LucideIcons.fileSpreadsheet, C.green,
                      l?.dataExportSpreadsheets ?? 'Export as spreadsheets',
                      // export-provenance: the daily file now carries `source`
                      // and `algo_version` per day, so an imported vendor
                      // snapshot and a day derived from 1 Hz rows stop being
                      // byte-identical. An empty source cell is unknown
                      // provenance — never back-filled to 'band'.
                      sub: l?.dataExportSpreadsheetsSub(kCsvExportSets.length) ??
                          '${kCsvExportSets.length} CSV files: daily metrics, workouts, sleep, journal, labs and all you entered. Each day notes its source and scoring version',
                      onTap: _busy ? null : () => _run(_exportCsv)),
                  SetRow(LucideIcons.heartPulse, C.red,
                      l?.dataExportHeartRate ?? 'Export heart rate, minute by minute',
                      sub: l?.dataExportHeartRateSub ??
                          'One CSV for the days you pick, with a 1-minute average for every recorded minute. Second-by-second data is in the database export',
                      onTap: _busy ? null : () => _run(_exportHeartRate)),
                  SetRow(LucideIcons.database, C.blue,
                      l?.dataExportDatabase ?? 'Export the database',
                      sub: l?.dataExportDatabaseSub ??
                          'One .db file, lossless, and the only format that restores onto another phone. Any SQLite reader can open it, so keep it safe',
                      onTap: _busy ? null : () => _run(_exportDb)),
                  SetRow(LucideIcons.lock, C.purple,
                      l?.dataExportEncrypted ?? 'Export an encrypted backup',
                      sub: l?.dataExportEncryptedSub ??
                          'The same full copy, locked with a passphrase, for somewhere like iCloud. Forget the passphrase and no one can open the file',
                      onTap: _busy ? null : () => _run(_exportEncrypted)),
                ]),
                const SizedBox(height: S.x5),
                ],
                if (show(DataSection.backup)) ...[
                settingsGroup(c, l?.dataAutoBackupGroup ?? 'Automatic backup', [
                  SetRow(LucideIcons.calendarClock, C.purple,
                      l?.dataHowOften ?? 'How often',
                      // Unencrypted, and it says so. The encrypted format is
                      // new and its restore path has not yet run green against
                      // a file written by an older build — defaulting the
                      // automatic copy to a format that might not open is
                      // worse than the plaintext it replaced.
                      sub: app.backupCadence == BackupCadence.off
                          ? (l?.dataHowOftenOffSub(folder == null ? kBackupDirName : folderLabel) ??
                              'Off. Tap to keep copies in ${folder == null ? kBackupDirName : folderLabel}')
                          : l?.dataHowOftenSub(folder == null ? kBackupDirName : folderLabel, kBackupsKept) ??
                          'Writes a compressed, unencrypted copy to '
                              '${folder == null ? kBackupDirName : folderLabel}, keeping the last $kBackupsKept',
                      value: switch (app.backupCadence) {
                        BackupCadence.off => l?.stateOff,
                        BackupCadence.daily => l?.settingsBackupDaily,
                        BackupCadence.weekly => l?.settingsBackupWeekly,
                      } ??
                          app.backupCadence.label,
                      onTap: _busy
                          ? null
                          : () => _run(() async {
                              await app.setBackupCadence(_nextCadence(app.backupCadence));
                              return ('', false);
                            })),
                  if (defaultTargetPlatform == TargetPlatform.android)
                    SetRow(LucideIcons.folder, C.purple,
                        l?.dataBackupFolder ?? 'Backup folder',
                        sub: '$folderLabel\n${l?.dataBackupFolderSub ?? 'Choose where new backups are saved. Existing backups stay where they are'}',
                        onTap: _busy ? null : () => _run(() => _chooseBackupFolder(app))),
                  if (defaultTargetPlatform == TargetPlatform.android && folder != null)
                    SetRow(LucideIcons.folderClosed, C.n500,
                        l?.dataBackupFolderUseDefault ?? 'Use default folder',
                        onTap: _busy ? null : () => _run(() => _useDefaultBackupFolder(app))),
                  SetRow(LucideIcons.clock, C.n500,
                      l?.dataLastBackup ?? 'Last backup',
                      value: last == null
                          ? (l?.dataNever ?? 'Never')
                          : _stamp(c, last),
                      chevron: false),
                  if (backupError != null)
                    SetRow(LucideIcons.triangleAlert, C.orange,
                        l?.dataBackupFailed(backupError) ?? 'Backup failed: $backupError',
                        sub: defaultTargetPlatform == TargetPlatform.android
                            ? (l?.dataBackupFolderRetry ?? 'Retry with Back up now, or choose another folder')
                            : '',
                        chevron: false),
                  SetRow(LucideIcons.hardDriveDownload, C.teal,
                      l?.dataBackUpNow ?? 'Back up now',
                      onTap: _busy ? null : () => _run(() => _backupNow(app))),
                ]),
                const SizedBox(height: S.x5),
                ],
                if (show(DataSection.import)) ...[
                settingsGroup(c, l?.dataBringDataInGroup ?? 'Bring data in', [
                  SetRow(LucideIcons.upload, C.orange,
                      l?.dataImportFile ?? 'Import a file',
                      sub: l?.dataImportFileSub ??
                          'An OpenStrap backup, a journal CSV, a raw sensor export or a vendor CSV. Days the band already measured are never overwritten',
                      onTap: _busy ? null : () => _run(() => _import(app))),
                  // Progressive disclosure: two health-store reads, each with
                  // its own consent and its own ceiling, behind one row rather
                  // than two more rows on this screen.
                  SetRow(LucideIcons.smartphone, C.blue,
                      l?.dataFromYourPhone ?? 'From your phone',
                      sub: l?.dataFromYourPhoneSub ??
                          'Resting heart rate, blood pressure, glucose and '
                              'body temperature',
                      onTap: _busy ? null : () => goto(c, const PhoneImport())),
                ]),
                const SizedBox(height: S.x5),
                ],
                if (show(DataSection.storage)) ...[
                if (sec == DataSection.storage) ...[
                  _breakdownGroup(c, l, disk),
                  const SizedBox(height: S.x5),
                ],
                settingsGroup(c, l?.dataStorageGroup ?? 'Storage', [
                  SetRow(LucideIcons.archive, C.teal,
                      l?.dataKeepHistory ?? 'Keep raw readings',
                      sub: l?.dataKeepHistorySub ??
                          "A compressed copy of each day's second-by-second "
                              'readings, kept after the app clears them. A day '
                              "older than this keeps its scores but can't be "
                              're-scored when scoring improves',
                      valueSection: _storage.policy.key,
                      value: policy == null
                          ? Figure.absent
                          : _windowLabel(l, policy.keepDays),
                      onTap: _busy ? null : () => _run(() => _stepArchiveWindow(app))),
                  SetRow(LucideIcons.minimize2, C.blue,
                      l?.dataCompact ?? 'Compact database',
                      sub: l?.dataCompactSub ??
                          'Clears what the settings above no longer keep, then '
                              'gives the unused space back to the phone. Needs '
                              "free space of about twice the database's size",
                      valueSection: _storage.disk.key,
                      value: disk == null
                          ? Figure.absent
                          : (l?.dataSizeMb((disk / (1 << 20)).round()) ??
                              '${(disk / (1 << 20)).round()} MB'),
                      onTap: _busy ? null : () => _run(() => _compact(app))),
                ]),
                // Re-analyze sits on the Data & storage menu itself now.
                if (sec == null) ...[
                const SizedBox(height: S.x5),
                settingsGroup(c, l?.dataRebuildGroup ?? 'Rebuild', [
                  // The engine puts days on hold after a ≥3 h timezone jump
                  // "until Re-analyze data runs" — and nothing in the app ran
                  // it. A flight abroad quietly stopped days updating with no
                  // control anywhere to release them.
                  SetRow(LucideIcons.refreshCcw, C.blue,
                      l?.dataReanalyzeEverything ?? 'Re-analyze everything',
                      sub: l?.dataReanalyzeEverythingSub ??
                          'Scores every day again from what is stored. Needed '
                              'after a long-haul flight, and after an import that '
                              'landed days out of order',
                      value: app.reanalyzeProgress,
                      onTap: _busy || app.reanalyzing
                          ? null
                          : () => _run(() => _reanalyze(app))),
                ]),
                ],
                ],
              ],
            ),
          ),
        ]),
      ),
    );
  }
}

/// Re-derive every stored day, and say what it did: the line to show and
/// whether it failed. Shared by the Data & storage menu and this screen's
/// summaries-failed card. A second call while one runs returns ('', false),
/// which callers show as nothing: `reanalyzeAll` would answer it with "0
/// days", which reads as a finished run.
Future<(String, bool)> reanalyzeEverything(
    BuildContext context, AppState app) async {
  if (_reanalyzeInFlight || app.reanalyzing) return ('', false);
  final l = AppLocalizations.of(context);
  final ml = MaterialLocalizations.of(context);
  _reanalyzeInFlight = true;
  try {
    return await _reanalyzeEverything(l, ml, app);
  } finally {
    _reanalyzeInFlight = false;
  }
}

/// Set from the tap, not from `reanalyzeAll`: the readiness read before it
/// is a gap a second tap could otherwise get through.
bool _reanalyzeInFlight = false;

Future<(String, bool)> _reanalyzeEverything(AppLocalizations? l,
    MaterialLocalizations ml, AppState app) async {
  // Settings › Vitals only: no "Recovery changed" line, so nothing to read.
  final scores = !VitalsOnlyMode.instance.on;
  Future<Map<String, int>> recovery() async => {
        if (scores)
          for (final r in await LocalDb.metricSeries('readiness'))
          r['date'] as String: (r['value'] as num).round(),
      };
  final before = await recovery();
  final (days: n, failedDays: failedDays, error: error) =
      await app.reanalyzeAll();
  // The derive reports a failed pass as 0 days, the same as nothing to do;
  // shown as an ordinary "0 days re-analyzed." it reads as "there is nothing
  // here" on the very screens this button exists to repair.
  if (error != null) {
    return (
      l?.dataReanalyzeFailed(error) ?? 'Re-analysis failed: $error',
      true
    );
  }
  final after = await recovery();
  // Which days' recovery a re-analysis actually moved, newest first.
  // ponytail: first 5 only; the note is a heads-up, not an audit log.
  final changed = [
    for (final e in after.entries)
      if (before[e.key] != null && before[e.key] != e.value)
        (day: e.key, from: before[e.key]!, to: e.value),
  ].reversed.take(5).map((c) {
    final d = DateTime.tryParse(c.day);
    final label = d == null ? c.day : ml.formatShortMonthDay(d);
    return '$label ${c.from} → ${c.to}';
  }).join(', ');
  var done =
      l?.dataDaysReanalyzed(n) ?? '$n day${n == 1 ? '' : 's'} re-analyzed.';
  if (failedDays > 0) {
    final notDone = l?.dataReanalyzeDaysFailed(failedDays) ??
        '$failedDays day${failedDays == 1 ? '' : 's'} could not be analyzed.';
    done = '$done $notDone';
  }
  // Vitals only may have gone on while this ran: the line is a score's.
  return (
    changed.isEmpty || VitalsOnlyMode.instance.on
        ? done
        : '$done ${l?.dataRecoveryChanged(changed) ?? 'Recovery changed: $changed'}',
    failedDays > 0
  );
}

/// The archive window as the row shows it.
String _windowLabel(AppLocalizations? l, int keepDays) => keepDays < 0
    ? (l?.dataKeepForever ?? 'Forever')
    : keepDays == 365
        ? (l?.dataKeepYear ?? '1 year')
        : (l?.dataKeepDays(keepDays) ?? '$keepDays days');

/// Off → Daily → Weekly → Off. Three states cycle in a row; a picker for three
/// options is a sheet nobody needs.
BackupCadence _nextCadence(BackupCadence c) => BackupCadence
    .values[(c.index + 1) % BackupCadence.values.length];

String _stamp(BuildContext c, DateTime t) =>
    '${displayDate(c, t)} ${formatClockOf(t)}';
