// Step one of onboarding.
//
// Two things happen here and they are deliberately equal in weight: setting up
// a band, and bringing your history with you. Import is not a settings page
// you find six months later — a health app that starts at zero on day one is
// a health app you delete on day three.
//
// An import that silently drops rows is worse than one that refuses them, so
// [ImportOutcome] carries what the source cost us and [WelcomeView] renders it.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';

import '../../import/backup_crypto.dart';
import '../../import/own_export_import.dart';
import '../../import/import_container.dart';
import '../../import/journal_csv_import.dart';
import '../../import/lab_csv_import.dart';
import '../../import/noop_import.dart' show NoopPartialImportException;
import '../../import/whoop_import.dart' show WhoopPartialImportException;
import '../../l10n/app_localizations.dart';
import '../../state/app_state.dart';
import '../../sync/reset_gate.dart';
import '../ui2.dart';

/// What an import actually achieved, including what it could NOT use.
class ImportOutcome {
  final String source;
  final int days;

  /// Sessions written. A vendor export whose workouts CSV is the only file
  /// selected lands 60 of these and 0 days, and reporting only the days made
  /// that read as an import that did nothing.
  final int workouts;

  /// Days present in the source that were NOT written because this device
  /// already holds a measured day for that date. Never overwritten, and never
  /// silently dropped from the report either.
  final int skippedDays;

  /// Rows whose day had already been derived and pruned before they arrived.
  final int lateRows;

  /// Dates the source presented out of order — folded in as context for the
  /// following day, but never derived in their own right.
  final int strandedDays;

  /// Source tables SQLite reported as corrupt while reading a `.noopbak`
  /// (unreadable pages, not a schema mismatch — see `_isCorruptPageError`).
  /// Every OTHER table still imported; this only names what could not be
  /// read, so a heart-rate stream that came back empty doesn't read as a
  /// complete one.
  final Set<String> corruptTables;

  /// Days of stored raw sensor history in the backup that this build could
  /// not read (a newer archive format), so they were not merged.
  final int archiveBucketsSkipped;

  /// Days of stored raw sensor history (archive buckets) the backup added or
  /// filled in. Its own counter: a re-import of days this phone already
  /// finalized can land only these, and that is not "nothing imported".
  final int archiveBucketsRestored;

  /// Journal days written by the hand-entered CSV path (csv-reimport). Its own
  /// counter: those rows REPLACE the journal for the dates they name, which is
  /// a different promise from "a day the band measured is never overwritten",
  /// and folding them into [days] would hide that.
  final int journalRows;

  /// Lab results written by the hand-entered CSV path — same csv-reimport
  /// idea as [journalRows], one field over. Also replaces rather than adds:
  /// re-importing corrects the (marker, date) rows it names.
  final int labRows;

  final int prefsRestored;
  /// Settings rows the backup held but could not be read; skipped.
  final int prefsRefused;
  final List<String> needsReentry;

  /// Journal or lab CSV lines that were REJECTED, never clamped — "line 12:
  /// note is 40122 characters". Shown up to a cap, because a validation the
  /// user cannot see is a silent drop.
  final List<String> rejectedRows;

  final String? error;

  /// The rows landed and the cross-day rebuild over them threw. Not an error:
  /// the data is in the database, the summaries built from it are not.
  final String? rollupError;

  /// Part of a mixed selection could not be read while the rest imported.
  final String? readError;

  /// Rows added from our own food, breathing and cycle sheets.
  final int entriesAdded;

  /// Rows in those sheets that were already on this phone and left alone.
  final int entriesAlreadyHere;

  /// Rows in those sheets whose place on this phone holds a different entry.
  /// Left alone too, but not "already here".
  final int entriesDiffering;

  /// Rows a database (.db) restore wrote that changed something on this
  /// phone: a food log or journal entries can come back with no day at all,
  /// and without this the report read "Nothing was imported" over them.
  final int rowsRestored;

  /// What happened to each picked file, in the order it was handled, so a
  /// selection of several says which one did what.
  final List<ImportFileResult> files;

  const ImportOutcome({
    required this.source,
    this.days = 0,
    this.workouts = 0,
    this.skippedDays = 0,
    this.lateRows = 0,
    this.strandedDays = 0,
    this.corruptTables = const {},
    this.archiveBucketsSkipped = 0,
    this.archiveBucketsRestored = 0,
    this.journalRows = 0,
    this.labRows = 0,
    this.prefsRestored = 0,
    this.prefsRefused = 0,
    this.needsReentry = const [],
    this.rejectedRows = const [],
    this.error,
    this.rollupError,
    this.readError,
    this.entriesAdded = 0,
    this.entriesAlreadyHere = 0,
    this.entriesDiffering = 0,
    this.rowsRestored = 0,
    this.files = const [],
  });

  bool get lostSomething =>
      lateRows > 0 ||
      strandedDays > 0 ||
      corruptTables.isNotEmpty ||
      archiveBucketsSkipped > 0;

  /// Rows landed, but part of the import was refused or left half-done.
  bool get needsReading =>
      lostSomething ||
      needsReentry.isNotEmpty ||
      prefsRefused > 0 ||
      rejectedRows.isNotEmpty ||
      // The phone kept its own copy over a different one in the file.
      entriesDiffering > 0 ||
      readError != null ||
      rollupError != null ||
      files.any((f) => f.problem);

  /// Nothing at all landed. A zero under a green tick is a no-op that reads as
  /// a success, which is the one thing an import report must never do.
  bool get nothingLanded =>
      days == 0 &&
      workouts == 0 &&
      skippedDays == 0 &&
      journalRows == 0 &&
      labRows == 0 &&
      archiveBucketsRestored == 0 &&
      prefsRestored == 0 &&
      entriesAdded == 0 &&
      entriesAlreadyHere == 0 &&
      entriesDiffering == 0 &&
      rowsRestored == 0;
}

/// One picked file's line in the import report.
class ImportFileResult {
  const ImportFileResult(this.name, this.summary, {this.problem = false});
  final String name;
  final String summary;

  /// It could not be used (refused, unreadable, a read-only copy).
  final bool problem;
}

/// Raised when an encrypted backup was picked and the user closed the
/// passphrase prompt. Not a failure to report as one — they cancelled.
class PassphraseCancelled implements Exception {}

/// Shortest passphrase we will write a file with. Not a policy for its own
/// sake: PBKDF2 buys time against a guess, and four characters is guessed
/// before the derivation finishes no matter how many iterations it runs.
const int kMinPassphraseChars = 8;

/// Ask for the passphrase. Null when the user closed it.
///
/// [creating] switches this between the two halves of the same promise.
/// Writing a file asks twice and says out loud that a forgotten passphrase is
/// the end of that backup; opening one asks once, and again with [wrong] set
/// while the file will not open with what was typed. There is deliberately NO
/// hint field and NO recovery code: both would make it feel safer while being
/// the thing that lets someone else open the file.
Future<String?> askBackupPassphrase(BuildContext c,
        {bool creating = false, bool wrong = false}) =>
    showDialog<String>(
      context: c,
      animationStyle: sheetMotion(c),
      builder: (_) => _PassphraseDialog(creating: creating, wrong: wrong),
    );

class _PassphraseDialog extends StatefulWidget {
  const _PassphraseDialog({required this.creating, this.wrong = false});
  final bool creating;

  /// The last passphrase did not open the file.
  final bool wrong;

  @override
  State<_PassphraseDialog> createState() => _PassphraseDialogState();
}

class _PassphraseDialogState extends State<_PassphraseDialog> {
  final _a = TextEditingController();
  final _b = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _a.dispose();
    _b.dispose();
    super.dispose();
  }

  void _submit() {
    final l = AppLocalizations.of(context);
    final v = _a.text;
    if (widget.creating) {
      if (v.length < kMinPassphraseChars) {
        setState(() => _error = l?.welcomePassphraseTooShort(kMinPassphraseChars) ??
            'At least $kMinPassphraseChars characters.');
        return;
      }
      if (v != _b.text) {
        setState(() => _error = l?.welcomePassphraseMismatch ??
            'The two do not match.');
        return;
      }
    } else if (v.isEmpty) {
      setState(() => _error = l?.welcomePassphraseEmpty ?? 'Enter the passphrase.');
      return;
    }
    Navigator.of(context).pop(v);
  }

  @override
  Widget build(BuildContext c) {
    final creating = widget.creating;
    final l = AppLocalizations.of(c);
    // A damaged file reads the same as a mistyped passphrase (GCM cannot tell
    // them apart), so the line names both and Cancel is the way out.
    final error = _error ??
        (widget.wrong
            ? (l?.welcomePassphraseWrong ??
                'Wrong passphrase, or the file has been changed.')
            : null);
    return AlertDialog(
      scrollable: true,
      title: Text(creating
          ? (l?.welcomeChoosePassphrase ?? 'Choose a passphrase')
          : (l?.welcomePassphrase ?? 'Passphrase')),
      content: Column(mainAxisSize: MainAxisSize.min, children: [
        Text(creating
            // Both halves, in the same breath. The second half is not a
            // warning bolted onto a feature — it IS the feature: nothing can
            // open this file without the passphrase, including us, because
            // there is no account and no server holding a key.
            ? (l?.welcomePassphraseCreateNote ??
                'The file can’t be opened without it. There is no account or server holding a copy, so a forgotten passphrase means the backup is lost.')
            : (l?.welcomePassphraseOpenNote ??
                'The one you chose when this backup was written.')),
        const SizedBox(height: S.x4),
        TextField(
          controller: _a,
          obscureText: true,
          autofocus: true,
          decoration: InputDecoration(
              labelText: l?.welcomePassphrase ?? 'Passphrase'),
          onSubmitted: creating ? null : (_) => _submit(),
        ),
        if (creating) ...[
          const SizedBox(height: S.x3),
          TextField(
            controller: _b,
            obscureText: true,
            decoration: InputDecoration(
                labelText: l?.welcomeRepeatIt ?? 'Repeat it'),
            onSubmitted: (_) => _submit(),
          ),
        ],
        if (error != null) ...[
          const SizedBox(height: S.x3),
          Text(error, style: F.cap.copyWith(color: P.of(c).on(C.red))),
        ],
      ]),
      actions: [
        TextButton(
            onPressed: () => Navigator.of(c).pop(),
            child: Text(l?.actionCancel ?? 'Cancel')),
        TextButton(
            onPressed: _submit,
            child: Text(creating
                ? (l?.welcomeEncrypt ?? 'Encrypt')
                : (l?.welcomeUnlock ?? 'Unlock'))),
      ],
    );
  }
}

class WelcomeScreen extends StatefulWidget {
  const WelcomeScreen({super.key});

  @override
  State<WelcomeScreen> createState() => _WelcomeScreenState();
}

class _WelcomeScreenState extends State<WelcomeScreen> {
  bool _busy = false;
  String? _progress;

  /// The last attempt, when it landed nothing.
  ImportOutcome? _outcome;

  /// Every import that landed, newest first. Onboarding is finished only once
  /// the user moves on, because finishing it swaps this screen for pairing in
  /// the same frame and the report is never drawn. Kept across retries: each one's data is in, so
  /// Continue confirms all of them.
  final List<ImportOutcome> _landed = [];

  Future<void> _import() async {
    final app = context.read<AppState>();
    final l = AppLocalizations.of(context);
    FilePickerResult? picked;
    try {
      picked = await FilePicker.platform
          .pickFiles(allowMultiple: true, withReadStream: false);
    } catch (e) {
      if (mounted) {
        setState(() =>
            _outcome = ImportOutcome(
                source: l?.importSourceFilePicker ?? 'File picker',
                error: '$e'));
      }
      return;
    }
    final paths = (picked?.files ?? const [])
        .map((f) => f.path)
        .whereType<String>()
        .toList();
    if (paths.isEmpty) return; // cancelled — not a failure, say nothing

    final last = _outcome;
    setState(() {
      _busy = true;
      _outcome = null;
    });
    try {
      final outcome = await runImport(app, paths,
          askPassphrase: (wrong) => mounted
              ? askBackupPassphrase(context, wrong: wrong)
              : Future.value(null),
          l: l,
          onProgress: (step) {
            if (mounted) setState(() => _progress = step);
          });
      if (!mounted) return;
      final hold = await settleOnboardImport(app, outcome);
      if (!mounted) return;
      setState(() {
        if (hold) {
          _landed.insert(0, outcome);
        } else {
          _outcome = outcome;
        }
      });
    } on PassphraseCancelled {
      // Closing the prompt is a decision, not a failure. Say nothing.
      if (mounted) setState(() => _outcome = last);
    } catch (e) {
      if (mounted) {
        setState(() =>
            _outcome = ImportOutcome(
                source: l?.importSourceImport ?? 'Import',
                error: importErrorText(e, l)));
      }
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _progress = null;
        });
      }
    }
  }

  @override
  Widget build(BuildContext c) {
    final app = context.read<AppState>();
    return WelcomeView(
      busy: _busy,
      progress: _progress,
      outcome: _outcome,
      landed: _landed,
      // History already landed, so "Set up my band" from here is the same
      // step as Continue, and the choice on record stays 'imported'.
      onNew: _landed.isNotEmpty ? app.completeImportOnboard : app.chooseNewUser,
      onImport: _import,
      onContinue: _landed.isNotEmpty ? app.completeImportOnboard : null,
    );
  }
}

/// Whether to hold on the report and offer Continue. Anything that landed is
/// held, so a successful import is confirmed before pairing replaces it.
///
/// Anything that landed counts as bringing history in — a workouts-only
/// vendor export writes sessions and no days, and the gate used to sit there
/// as though the import had not happened.
Future<bool> settleOnboardImport(AppState app, ImportOutcome outcome) async {
  if (outcome.nothingLanded) return false;
  await app.noteImportLanded();
  return true;
}

/// Route [paths] to the importer that understands them and normalise the
/// result. Pure enough to test: the only collaborator is [AppState]'s import
/// surface.
///
/// The picker hands us a COPY it made in the app's cache (Android), and
/// nothing ever deleted it: a 0.8 GB backup left 0.8 GB behind on every
/// attempt. Deleted here, success or failure — see [deletePickerCopies].
Future<ImportOutcome> runImport(
  AppState app,
  List<String> paths, {
  Future<String?> Function(bool wrong)? askPassphrase,
  AppLocalizations? l,
  void Function(String step)? onProgress,
}) async {
  try {
    // Our own export zips are unpacked here, and a settings sheet becomes a
    // settings-only database here: plaintext health data and settings, kept
    // only for the length of this import.
    final scratch = await Directory.systemTemp.createTemp('openstrap_import_');
    try {
      return await _runImport(app, paths, scratch,
          askPassphrase: askPassphrase, l: l, onProgress: onProgress);
    } finally {
      try {
        await scratch.delete(recursive: true);
      } catch (_) {}
    }
  } finally {
    await dropPickerCopies(paths);
  }
}

/// [deletePickerCopies] against this app's cache directory, the one the
/// picker copies into. No cache directory (a test without the plugin): no
/// cleanup.
Future<void> dropPickerCopies(List<String> paths) async {
  final String cache;
  try {
    cache = (await getTemporaryDirectory()).path;
  } catch (_) {
    return;
  }
  await deletePickerCopies(paths, cacheDir: cache);
}

Future<ImportOutcome> _runImport(
  AppState app,
  List<String> picked,
  Directory scratch, {
  Future<String?> Function(bool wrong)? askPassphrase,
  AppLocalizations? l,
  void Function(String step)? onProgress,
}) async {
  // Read before the first file is opened: a reset that finishes while an
  // earlier file is still being read must stop the later ones too.
  final resetGen = ResetGate.generation;
  // The restores below read the generation when they are CALLED, so a reset
  // that finished since this import began would go unseen by them.
  void notReset() {
    if (ResetGate.changedSince(resetGen)) {
      throw StateError('The import was cancelled because app data was reset.');
    }
  }
  // Each picked file's line in the report, named as the user picked it: a
  // decrypted backup works from a temp copy, a zip from its unpacked CSVs.
  final files = <ImportFileResult>[];
  final shown = <String, String>{};
  String nameOf(String p) => shown[p] ?? p.split(Platform.pathSeparator).last;
  void done(String p, String summary) =>
      files.add(ImportFileResult(nameOf(p), summary));
  // A file that throws mid-selection is named here and the rest still runs:
  // rows from earlier files are already durable, so throwing would report a
  // failed import over history that did land.
  final fileErrors = <String>[];
  void fail(String p, Object e) {
    final why = importErrorText(e, l);
    fileErrors.add('${nameOf(p)}: $why');
    files.add(ImportFileResult(nameOf(p), why, problem: true));
  }
  void say(String step) => onProgress?.call(step);
  var entriesAdded = 0, entriesHere = 0, entriesDiffering = 0, rowsRestored = 0;
  // A zip the export screen wrote is its CSVs, each routed as if picked on
  // its own. Anything else — a vendor's ZIP included — is left as it is.
  final paths = <String>[];
  final members = <(String, String)>[];
  for (final p in picked) {
    final List<String>? unpacked;
    try {
      unpacked = await unpackOwnExportZip(p, scratch);
    } on OwnExportZipException catch (e) {
      // Ours, but unreadable: named against the zip, not handed on to the
      // vendor importer to be called somebody else's file.
      fail(p, e);
      continue;
    }
    if (unpacked != null) {
      say(l?.importStepUnpacking(nameOf(p)) ?? 'Opening ${nameOf(p)}…');
      for (final m in unpacked) {
        members.add((nameOf(p), m));
      }
    }
    paths.addAll(unpacked ?? [p]);
  }
  // Two archives can hold a sheet of the same name: those carry their
  // archive's name, so a refused one says which archive to fix. A sheet with
  // a name of its own keeps it.
  final sheetNames = <String, int>{};
  for (final (_, m) in members) {
    final n = m.split(Platform.pathSeparator).last;
    sheetNames[n] = (sheetNames[n] ?? 0) + 1;
  }
  for (final (zip, m) in members) {
    final n = m.split(Platform.pathSeparator).last;
    if (sheetNames[n]! > 1) shown[m] = '$zip / $n';
  }
  // An encrypted backup is identified by its MAGIC, not its extension: it comes
  // back off iCloud Drive or a mail attachment with whatever name that round
  // trip gave it, and routing a ciphertext into the vendor-CSV importer would
  // report "nothing in it this app could use" for a file that is the user's
  // entire history.
  final decrypted = <String>[];
  final sources = <String>[];
  var days = 0, workouts = 0, skipped = 0, late = 0, stranded = 0;
  var journalRows = 0;
  var labRows = 0, prefsRestored = 0, prefsRefused = 0;
  final needsReentry = <String>{};
  final corruptTables = <String>{};
  var archiveSkipped = 0, archiveRestored = 0;
  final rejected = <String>[];
  String? rollupError;
  String? cryptoError;

  final plain = <String>[];
  // Any throw out of this loop jumps past the try/finally below, which has not
  // been entered yet. The picker is multi-select, so an EARLIER encrypted file
  // may already be sitting in the temp directory as the whole health record in
  // plaintext: cancelling the second prompt, or the prompt throwing because
  // the screen that asked was closed mid-decrypt, used to leave it on disk.
  try {
    for (final p in paths) {
      if (!await isEncryptedBackup(p)) {
        plain.add(p);
        continue;
      }
      if (askPassphrase == null) {
        cryptoError = l?.welcomeEncryptedBackupUseSettings ??
            'That file is an encrypted backup. Open it from '
                'Settings → Data & storage → Import, where the passphrase can be asked for.';
        files.add(ImportFileResult(nameOf(p), cryptoError, problem: true));
        continue;
      }
      var wrong = false;
      var refusal = '';
      while (true) {
        final pass = await askPassphrase(wrong);
        if (pass == null) {
          if (!wrong) throw PassphraseCancelled();
          // A damaged file reads like a wrong passphrase. Giving up on it
          // must not throw away the other picked files.
          cryptoError = refusal;
          files.add(ImportFileResult(nameOf(p), refusal, problem: true));
          break;
        }
        say(l?.importStepUnlocking(nameOf(p)) ?? 'Unlocking ${nameOf(p)}…');
        try {
          final d = await decryptToTemp(p, pass);
          shown[d] = nameOf(p);
          decrypted.add(d);
        } on BackupFormatException catch (e) {
          // ONE message for a wrong passphrase and a tampered file, because GCM
          // cannot tell them apart and pretending otherwise would be a guess.
          // Ask again; any other refusal is about the file.
          if (e.message.startsWith('wrong passphrase')) {
            wrong = true;
            refusal = e.message;
            continue;
          }
          cryptoError = e.message;
          files.add(ImportFileResult(nameOf(p), e.message, problem: true));
        }
        break;
      }
    }
  } catch (_) {
    // The picker is multi-select, so an EARLIER encrypted file in the same
    // selection may already be sitting in the temp directory as the whole
    // health record in plaintext, and any throw here (a cancelled prompt, a
    // full disk, an evicted source file) jumps past the try/finally below
    // that would normally delete it. Shred before letting it out.
    for (final d in decrypted) {
      try {
        await File(d).delete();
      } catch (_) {}
    }
    rethrow;
  }

  // EVERY group runs, not the first one that matches. The picker is
  // multi-select and this used to return inside the winning branch, so a
  // backup selected alongside a vendor CSV imported the backup and threw the
  // CSV away without a word.
  final ownDb = <String>{};
  // Raw-vs-vendor is decided by what the file HOLDS, not by what it is called.
  // See [isNoopExport]: routing on the extension sent NOOP's raw-sensor `.csv`
  // to the vendor importer and WHOOP's `.zip` to the NOOP one — both files
  // fine, both refused, both with advice for the other file.
  final raw = <String>[];
  final csv = <String>[];
  final db = <String>[];

  try {
    // Inside the cleanup boundary: a throw while sniffing must not leave a
    // decrypted backup in the temp directory.
    for (final p in plain) {
      try {
        final own = await isEdgeBackup(p);
        if (own == true) {
          ownDb.add(p);
        } else if (own == null) {
          // Inspection failed: not claimable as ours, and not a NOOP export
          // either, so the vendor path's generic message is the honest one.
          csv.add(p);
        } else {
          (await isNoopExport(p) ? raw : csv).add(p);
        }
      } on ImportStorageException catch (e) {
        fail(p, e);
      }
    }
    db.addAll([...plain.where(ownDb.contains), ...decrypted]);
    for (final (i, p) in db.indexed) {
      say(l?.importStepRestoring(nameOf(p), i + 1, db.length) ??
          'Restoring ${nameOf(p)} (${i + 1} of ${db.length}). A large backup '
              'takes a few minutes');
      final int got;
      try {
        notReset();
        got = await app.importEdgeBackup(p, resetGeneration: resetGen);
        days += got;
      } catch (e) {
        fail(p, e);
        continue;
      }
      // Rows count even when the restore stopped partway: they are committed.
      rowsRestored += app.lastImportRowsRestored;
      final partial = app.lastImportPartial;
      if (partial != null) {
        fail(p, partial);
      } else {
        final refused = app.lastImportPrefsRefused;
        final summary = _restoredSummary(
          l,
          got,
          app.lastImportPrefsRestored,
          app.lastImportArchiveRestored,
          app.lastImportRowsRestored,
          refused,
        );
        files.add(ImportFileResult(nameOf(p), summary, problem: refused > 0));
      }
      if (ownDb.contains(p)) {
        final s = l?.importSourceOpenStrapBackup ?? 'OpenStrap backup';
        if (!sources.contains(s)) sources.add(s);
      } else {
        final s = l?.importSourceEncryptedBackup ?? 'Encrypted backup';
        if (!sources.contains(s)) sources.add(s);
      }
      // The rows are in and the rollup rebuild threw. AppState's own note:
      // reporting the row count alone claims a success the user does not have
      // — which is exactly what this path did until now.
      rollupError ??= app.importRollupError;
      archiveSkipped += app.lastImportArchiveSkipped;
      archiveRestored += app.lastImportArchiveRestored;
      prefsRestored += app.lastImportPrefsRestored;
      prefsRefused += app.lastImportPrefsRefused;
      needsReentry.addAll(app.lastImportNeedsReentry);
    }
  } finally {
    // The decrypted copy is the whole health record in plaintext. It exists
    // for the length of one import and no longer — leaving it in the temp
    // directory would undo the reason the backup was encrypted.
    for (final p in decrypted) {
      try {
        await File(p).delete();
      } catch (_) {}
    }
  }
  if (raw.isNotEmpty) {
    for (final p in raw) {
      say(l?.importStepReading(nameOf(p)) ?? 'Reading ${nameOf(p)}…');
      final int got;
      try {
        got = await app.importNoopCsv(p,
            resetGeneration: resetGen,
            onProgress: (n) => say(l?.importStepDaysScored(n) ??
                '$n day${n == 1 ? '' : 's'} scored so far'));
        days += got;
      } on NoopPartialImportException catch (e) {
        // Days before the failure are committed: counted, not lost.
        final r = e.partial;
        days += r.days;
        skipped += r.keptDates.length;
        late += r.lateRows;
        stranded += r.strandedDates.length;
        corruptTables.addAll(r.corruptTables);
        final s = l?.importSourceRawSensor ?? 'Raw sensor export';
        if (!sources.contains(s)) sources.add(s);
        fail(p, e.cause);
        continue;
      } catch (e) {
        fail(p, e);
        continue;
      }
      final rawSrc = l?.importSourceRawSensor ?? 'Raw sensor export';
      if (!sources.contains(rawSrc)) sources.add(rawSrc);
      final r = app.lastNoopImport;
      if (r != null) {
        if (r.finalizeError != null) rollupError ??= '${r.finalizeError}';
        late += r.lateRows;
        stranded += r.strandedDates.length;
        corruptTables.addAll(r.corruptTables);
        // A NOOP day is derived by this app's own engine, so a re-import of a
        // backup already imported keeps every date. That used to reach the
        // report as 0 days and read "nothing in it this app could use"; it is
        // the same "already measured here and left alone" the vendor path says.
        skipped += r.keptDates.length;
        // A day whose derivation threw (or timed out) was only logged, so a
        // backup whose every day failed also read as "nothing usable".
        if (r.failedDates.isNotEmpty) {
          final first = (r.failedDates.keys.toList()..sort()).first;
          final n = r.failedDates.length;
          final detail = '${r.failedDates[first]}';
          fail(p,
              l?.importNoopDaysFailed(n, first, detail) ?? '$n day${n == 1 ? '' : 's'} could not be calculated (first: $first, $detail)');
          continue;
        }
      }
      done(p, _restoredSummary(l, got, 0));
    }
  }
  // csv-reimport: OUR OWN journal export, coming back after a spreadsheet edit.
  // Routed on the header signature rather than the filename — `parseJournalCsv`
  // reads and validates the whole file before a single row is written, so a
  // file that is not one throws without touching the database and falls
  // through to the vendor importer below.
  final vendor = <String>[];
  for (final p in csv) {
    // Only a TEXT file can be a journal export, and `importJournalCsvFile`
    // reads it as a string. Vendor exports arrive here as ZIPs now that routing
    // is by content, and reading one as a string is #199 all over again — it
    // comes back as `FileSystemException: Failed to decode data using encoding
    // 'utf-8'`, which no catch below was going to turn into advice. The vendor
    // path unwraps archives (and gzip) properly, so hand them straight over.
    // An unreadable file is the vendor path's to report (it is caught below
    // and named); throwing here would lose the counts already landed.
    ImportContainer? kind;
    try {
      kind = await sniffFile(p);
    } catch (_) {}
    if (kind != ImportContainer.text) {
      vendor.add(p);
      continue;
    }
    // Our own exports, by header. Journal and lab sheets keep their importers
    // below; the settings sheet restores like a settings backup; the rest are
    // read-only copies and are named, not handed to the vendor importer.
    final own = await ownCsvKind(p);
    say(l?.importStepReading(nameOf(p)) ?? 'Reading ${nameOf(p)}…');
    if (own == 'settings') {
      try {
        final dbPath = await settingsCsvToBackupDb(p, scratch);
        notReset();
        await app.importEdgeBackup(dbPath, resetGeneration: resetGen);
        rollupError ??= app.importRollupError;
        final restored = app.lastImportPrefsRestored;
        final refused = app.lastImportPrefsRefused;
        prefsRestored += restored;
        prefsRefused += refused;
        needsReentry.addAll(app.lastImportNeedsReentry);
        final s = l?.importSourceSettingsCsv ?? 'Settings CSV';
        if (!sources.contains(s)) sources.add(s);
        final partial = app.lastImportPartial;
        if (partial != null) {
          // Settings written before the failure stay written and are counted
          // above; the file is still named as a problem.
          fail(p, partial);
        } else {
          // A restore only fills settings this phone has not set. Zero written
          // and none refused is that, not a failure, and the report says so;
          // a refused setting is neither written nor "already set", and a
          // sign-in the sheet names but never carried is not either.
          final reenter = app.lastImportNeedsReentry.isNotEmpty;
          files.add(ImportFileResult(
              nameOf(p),
              restored == 0 && refused == 0 && !reenter
                  ? (l?.importSettingsAlreadySetShort ??
                      'Every setting in it is already set here, so none were changed')
                  : [
                      if (restored > 0) _restoredSummary(l, 0, restored),
                      if (reenter)
                        l?.importSettingsReenterShort ??
                            'Sign-ins are never exported, so enter them again '
                                'on this phone',
                      if (refused > 0) _settingsSkippedText(l, refused),
                    ].join(' · '),
              problem: refused > 0));
        }
      } on FormatException {
        rejected.add(_notUtf8(p, l));
        files.add(ImportFileResult(nameOf(p), _notUtf8(p, l), problem: true));
      } catch (e) {
        fail(p, e);
      }
      continue;
    }
    if (own != null && kImportableOwnSheets.contains(own)) {
      try {
        final r = await importOwnSheet(own, p, resetGeneration: resetGen);
        entriesAdded += r.added;
        entriesHere += r.alreadyHere;
        entriesDiffering += r.differing;
        if (r.added > 0) app.bumpInsights();
        rejected.addAll(r.rejected.map((x) => '${nameOf(p)} $x'));
        done(
            p,
            _entriesSummary(l, r.added, r.alreadyHere, r.rejected.length,
                r.differing));
        final s = l?.importSourceOwnSheet ?? 'OpenStrap spreadsheet';
        if (!sources.contains(s)) sources.add(s);
      } on FormatException {
        rejected.add(_notUtf8(p, l));
        files.add(ImportFileResult(nameOf(p), _notUtf8(p, l), problem: true));
      } catch (e) {
        fail(p, e);
      }
      continue;
    }
    if (own != null && own != 'journal' && own != 'labs') {
      // Named in the file list, not as a failure: nothing went wrong, this
      // copy is simply not a way back in.
      files.add(ImportFileResult(
          nameOf(p),
          l?.importFileReadOnly ??
              "A spreadsheet copy, which can't be imported back. To restore "
                  'it, import a database (.db) export',
          problem: true));
      continue;
    }
    try {
      final r = await importJournalCsvFile(p, resetGeneration: resetGen);
      journalRows += r.imported;
      done(p, l?.welcomeJournalDaysWritten(r.imported) ??
          '${r.imported} journal day${r.imported == 1 ? '' : 's'} written');
      // This one writes straight to the journal store rather than through
      // AppState, so it has to raise the signal itself — every other importer
      // here does it from its AppState method.
      if (r.imported > 0) app.bumpInsights();
      rejected.addAll(r.rejected.map((x) => x.toString()));
      final journal = l?.importSourceJournalCsv ?? 'Journal CSV';
      if (!sources.contains(journal)) sources.add(journal);
      continue;
    } on JournalCsvFormatException {
      // Not a journal export — fall through and try the lab-results header
      // before giving up to the vendor importer below.
    } on FormatException {
      // Text, but not UTF-8 — a latin1/cp1252 CSV out of a spreadsheet. The
      // sniff above cannot see that, and the vendor importer decodes leniently.
      // Our own journal or lab export is not something the vendor importer
      // reads, though: it would drop it without a word, so name it instead.
      if (await _isOwnCsvExport(p)) {
        rejected.add(_notUtf8(p, l));
        files.add(ImportFileResult(nameOf(p), _notUtf8(p, l), problem: true));
      } else {
        vendor.add(p);
      }
      continue;
    } on ImportWriteInterrupted catch (e) {
      // Rows before the failed one are committed: counted, not lost.
      journalRows += e.imported;
      if (e.imported > 0) app.bumpInsights();
      fail(p, e.cause);
      continue;
    } catch (e) {
      // A write that failed partway: named against this file, and what
      // earlier files landed is still reported.
      fail(p, e);
      continue;
    }
    try {
      final r = await importLabCsvFile(p, resetGeneration: resetGen);
      labRows += r.imported;
      done(p, l?.welcomeLabResultsWritten(r.imported) ??
          '${r.imported} lab result${r.imported == 1 ? '' : 's'} written');
      if (r.imported > 0) app.bumpInsights();
      rejected.addAll(r.rejected.map((x) => x.toString()));
      final lab = l?.importSourceLabCsv ?? 'Lab results CSV';
      if (!sources.contains(lab)) sources.add(lab);
    } on ImportWriteInterrupted catch (e) {
      labRows += e.imported;
      if (e.imported > 0) app.bumpInsights();
      fail(p, e.cause);
    } on LabCsvFormatException {
      vendor.add(p);
    } on FormatException {
      if (await _isOwnCsvExport(p)) {
        rejected.add(_notUtf8(p, l));
        files.add(ImportFileResult(nameOf(p), _notUtf8(p, l), problem: true));
      } else {
        vendor.add(p);
      }
    } catch (e) {
      fail(p, e);
    }
  }

  String? readError;
  if (vendor.isNotEmpty) {
    // The catch-all group: anything that is not a backup or a raw export is
    // handed to the vendor importer, so it is also where junk in a mixed
    // selection lands. Throwing from here would report an OpenStrap backup
    // that HAS just landed as a failed import, so it is caught and named
    // instead — unless it is the only thing that was picked.
    say(l?.importStepReading(nameOf(vendor.first)) ??
        'Reading ${nameOf(vendor.first)}…');
    try {
      final got = await app.importWhoopCsvs(vendor,
          resetGeneration: resetGen,
          onProgress: (n) => say(l?.importStepDaysScored(n) ??
              '$n day${n == 1 ? '' : 's'} scored so far'));
      days += got;
      final r = app.lastWhoopImport;
      // The batch is read together, so one recognised file made the call
      // succeed; a file it read nothing from is named, not ticked.
      final unread = {...?r?.unrecognisedFiles};
      final failedPicks = r?.failedFiles ?? const <String, Object>{};
      // The rollup after the rows landed: the rows are in, so it is the
      // rebuild that failed, not any file.
      if (r?.finalizeError != null) rollupError ??= '${r!.finalizeError}';
      for (final p in vendor) {
        final why = failedPicks[p];
        if (why != null) {
          // Could not be opened; the others in the batch were still read.
          fail(p, why);
        } else if (unread.contains(p)) {
          files.add(ImportFileResult(
              nameOf(p),
              l?.importFileNotRecognised ??
                  'Not recognised as an export from another app, so nothing '
                      'was read from it',
              problem: true));
        } else {
          done(p, l?.importFileVendor ?? 'Read as an export from another app');
        }
      }
      sources.add(l?.importSourceVendorCsv ?? 'Vendor CSV export');
      if (r != null) {
        workouts += r.workouts;
        skipped += r.skippedExistingDays;
      }
    } catch (e) {
      if (e is WhoopPartialImportException) {
        days += e.partial.days;
        workouts += e.partial.workouts;
        skipped += e.partial.skippedExistingDays;
        sources.add(l?.importSourceVendorCsv ?? 'Vendor CSV export');
        final why = readError = importErrorText(e.cause, l);
        for (final p in vendor) {
          files.add(ImportFileResult(nameOf(p), why, problem: true));
        }
      } else {
        // Something already named (a journal export that isn't UTF-8) keeps its
        // note: a rethrow would replace it with the vendor error alone.
        if (vendor.length <= 1 &&
            db.isEmpty &&
            raw.isEmpty &&
            journalRows == 0 &&
            labRows == 0 &&
            entriesAdded == 0 &&
            entriesHere == 0 &&
            entriesDiffering == 0 &&
            rowsRestored == 0 &&
            files.isEmpty &&
            rejected.isEmpty &&
            fileErrors.isEmpty) {
          rethrow;
        }
        final why = readError = importErrorText(e, l);
        for (final p in vendor) {
          files.add(ImportFileResult(nameOf(p), why, problem: true));
        }
      }
    }
  }

  final errors = [
    ...fileErrors,
    ?readError,
    ?cryptoError,
  ];
  return ImportOutcome(
    source: sources.isEmpty
        ? (l?.importSourceNothingSelected ?? 'Nothing selected')
        : sources.join(' + '),
    days: days,
    workouts: workouts,
    skippedDays: skipped,
    lateRows: late,
    strandedDays: stranded,
    corruptTables: corruptTables,
    archiveBucketsSkipped: archiveSkipped,
    archiveBucketsRestored: archiveRestored,
    journalRows: journalRows,
    labRows: labRows,
    prefsRestored: prefsRestored,
    prefsRefused: prefsRefused,
    needsReentry: needsReentry.toList(),
    rejectedRows: rejected,
    rollupError: rollupError,
    // A file that would not decrypt is reported the same way a file that would
    // not parse is: named, alongside whatever else did land.
    readError: errors.isEmpty ? null : errors.join('\n'),
    entriesAdded: entriesAdded,
    entriesAlreadyHere: entriesHere,
    entriesDiffering: entriesDiffering,
    rowsRestored: rowsRestored,
    files: files,
  );
}

String _differText(AppLocalizations? l, int n) =>
    l?.importEntriesDiffer(n) ??
    (n == 1
        ? "1 differs from this phone's entry, which was kept"
        : "$n differ from this phone's entries, which were kept");

String _settingsSkippedText(AppLocalizations? l, int n) =>
    l?.welcomeSettingsSkipped(n) ??
    '$n setting${n == 1 ? ' in the backup could not be read and was' : 's in the backup could not be read and were'} skipped';

/// One backup's line: what it brought, or that it brought nothing new.
String _restoredSummary(AppLocalizations? l, int days, int settings,
    [int archiveDays = 0, int rows = 0, int refused = 0]) {
  final parts = [
    if (days > 0)
      l?.welcomeDaysImported(days) ??
          '$days day${days == 1 ? '' : 's'} imported',
    if (days == 0 && rows > 0)
      l?.importEntriesAdded(rows) ??
          '$rows entr${rows == 1 ? 'y' : 'ies'} added',
    if (settings > 0)
      l?.welcomeSettingsRestored(settings) ?? '$settings settings restored',
    if (archiveDays > 0)
      l?.welcomeArchiveRestored(archiveDays) ??
          'Raw sensor history restored or extended for $archiveDays '
              'day${archiveDays == 1 ? '' : 's'}',
    if (refused > 0) _settingsSkippedText(l, refused),
  ];
  // Not "everything in it is already on this phone": nothing here checked
  // that. A row can be left out because this phone's copy is newer, or a
  // day because it was already measured, and neither is "the same".
  return parts.isEmpty
      ? (l?.importFileNothingNewImported ?? 'Nothing new was imported')
      : parts.join(' · ');
}

/// One sheet's line: added, already here, refused.
String _entriesSummary(AppLocalizations? l, int added, int here, int refused,
    [int differing = 0]) {
  final parts = [
    if (added > 0)
      l?.importEntriesAdded(added) ??
          '$added entr${added == 1 ? 'y' : 'ies'} added',
    if (here > 0)
      l?.importEntriesAlreadyHere(here) ??
          '$here already here and left alone',
    if (differing > 0) _differText(l, differing),
    if (refused > 0)
      l?.welcomeRowsRefused(refused) ??
          '$refused row${refused == 1 ? ' was' : 's were'} refused',
  ];
  // Not "everything in it is already on this phone": nothing here checked
  // that. A row can be left out because this phone's copy is newer, or a
  // day because it was already measured, and neither is "the same".
  return parts.isEmpty
      ? (l?.importFileNothingNewImported ?? 'Nothing new was imported')
      : parts.join(' · ');
}

/// Whether [path]'s header row is the one our journal or lab-results export
/// writes, read leniently so a file re-saved in a non-UTF-8 encoding still
/// matches.
Future<bool> _isOwnCsvExport(String path) async {
  try {
    final raf = await File(path).open();
    // the header line only, read in chunks so a long one is not cut short
    final head = <int>[];
    try {
      while (head.length < (1 << 20)) {
        final chunk = await raf.read(8192);
        if (chunk.isEmpty) break;
        head.addAll(chunk);
        if (chunk.contains(10)) break;
      }
    } finally {
      await raf.close();
    }
    final first = latin1.decode(head).split(RegExp(r'\r?\n')).first.replaceAll('\u00ef\u00bb\u00bf', '');
    final header = [
      for (final h in first.split(','))
        h.replaceAll('"', '').trim().toLowerCase(),
    ];
    return listEquals(header, kJournalCsvHeader) ||
        listEquals(header, kLabCsvHeader);
  } catch (_) {
    return false;
  }
}

/// Why a file could not be imported, in the app's language when the importer
/// named the reason. English keeps the importer's own, fuller sentence.
String importErrorText(Object e, AppLocalizations? l) {
  if (l == null || l.localeName == 'en' || e is! ImportFormatException) {
    return '$e';
  }
  return switch (e.fault) {
    ImportFault.notAnExport => l.importFileNotRecognised,
    ImportFault.damaged => l.importErrorDamaged,
    ImportFault.notUtf8 => l.welcomeNotUtf8('${e.detail}'),
    ImportFault.noSamples => l.importErrorNoSamples,
    ImportFault.corruptBackup => l.importErrorCorruptBackup('${e.detail}'),
    ImportFault.notWhoop => l.importErrorNotWhoop('${e.detail ?? 'none'}'),
    ImportFault.badDates => l.importErrorBadDates(e.detail! as int),
    null => e.message,
  };
}

String _notUtf8(String path, AppLocalizations? l) {
  final name = path.split(Platform.pathSeparator).last;
  return l?.welcomeNotUtf8(name) ??
      '$name: not saved as UTF-8 — save it as "CSV UTF-8" and import it again';
}

/// True when [path] starts with the encrypted-backup magic. Four bytes, so a
/// mis-picked file costs one read and not a key derivation.
Future<bool> isEncryptedBackup(String path) async {
  try {
    final raf = await File(path).open();
    try {
      return listEquals(await raf.read(kBackupMagic.length), kBackupMagic);
    } finally {
      await raf.close();
    }
  } catch (_) {
    return false;
  }
}

/// Decrypt [path] into the temp directory and return the plaintext path.
///
/// PBKDF2 at 210 000 iterations is a multi-second block by design, so it runs
/// on a worker isolate — on the UI isolate it is a frozen app that looks
/// crashed. Nothing here touches a plugin, which is what makes that legal.
Future<String> decryptToTemp(String path, String passphrase) async {
  final tmp = await getTemporaryDirectory();
  final dest =
      '${tmp.path}/restore-${DateTime.now().millisecondsSinceEpoch}.db';
  await Isolate.run(
      () => decryptBackupFile(File(path), File(dest), passphrase));
  return dest;
}

class WelcomeView extends StatelessWidget {
  final bool busy;

  /// The import's current step, under the spinner. Null shows the spinner
  /// alone.
  final String? progress;
  final ImportOutcome? outcome;

  /// Earlier attempts that did land, shown under [outcome].
  final List<ImportOutcome> landed;
  final VoidCallback onNew;
  final VoidCallback onImport;

  /// Shown under the report when the import landed, so it is seen before the
  /// gate moves on to pairing.
  final VoidCallback? onContinue;

  const WelcomeView({
    super.key,
    required this.onNew,
    required this.onImport,
    this.busy = false,
    this.progress,
    this.outcome,
    this.landed = const [],
    this.onContinue,
  });

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    final reports = [?outcome, ...landed];
    return Scaffold(
      backgroundColor: p.bg,
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(S.x4, S.x8, S.x4, S.x8),
          children: [
            Icon(LucideIcons.activity, size: 40, color: p.on(C.green)),
            const SizedBox(height: S.x5),
            Text(l?.welcomeHeadline ?? 'Set up your band',
                style: F.display.copyWith(color: p.ink)),
            const SizedBox(height: S.x6),
            // With a report to read, the only way on is Continue below it, so
            // nobody leaves before seeing what was rejected.
            if (onContinue == null) ...[
              BigButton(l?.welcomeSetUpMyBand ?? 'Set up my band',
                  icon: LucideIcons.bluetooth,
                  color: C.green,
                  onTap: busy ? null : onNew),
              const SizedBox(height: S.x3),
            ],
            // One primary path. Importing first is a real choice but a rarer
            // one, so it is a text link rather than a second button of equal
            // weight beside "Set up my band".
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: busy ? null : onImport,
                icon: const Icon(LucideIcons.upload, size: 16),
                label: Text(busy
                    ? (l?.welcomeImporting ?? 'Importing…')
                    : (l?.welcomeBringMyHistoryFirst ??
                        'Bring my history first')),
              ),
            ),
            Text(
              // Was: "imported days are marked as imported — they are never
              // mixed into days this app measured itself". There is no source
              // column on day_result or metric_series, two of the four
              // importers write no marker at all, and imported values do feed
              // the same rolling baselines. What IS true is the half that
              // protects data: no import overwrites a day this band measured.
              l?.welcomeImportFooterNote ??
                  'A WHOOP export (CSV or ZIP), a NOOP backup or raw CSV, or an OpenStrap backup or database (.db) export. Imported days count toward your usual range, and never overwrite a day the band measured.',
              style: F.cap.copyWith(color: p.ink3),
            ),
            if (busy) ...[
              const SizedBox(height: S.x6),
              Center(child: CircularProgressIndicator(color: p.on(C.blue))),
              if (progress != null) ...[
                const SizedBox(height: S.x3),
                Center(
                    child: Semantics(
                        liveRegion: true,
                        child: Text(progress!,
                            textAlign: TextAlign.center,
                            style: F.cap.copyWith(color: p.ink2)))),
              ],
            ],
            for (final o in reports) ...[
              const SizedBox(height: S.x6),
              ImportReport(o,
                  onRetry: busy ? null : onImport,
                  // A later import that added days or workouts rebuilt the
                  // trends for every day stored, so an older failure is over.
                  showRollup: identical(o, outcome) ||
                      !landed.takeWhile((x) => !identical(x, o)).any(
                          (x) =>
                              (x.days > 0 || x.workouts > 0) &&
                              x.rollupError == null)),
            ],
            if (reports.isNotEmpty && onContinue != null) ...[
              const SizedBox(height: S.x4),
              BigButton(l?.actionContinue ?? 'Continue',
                  icon: LucideIcons.arrowRight,
                  color: C.green,
                  onTap: busy ? null : onContinue),
            ],
          ],
        ),
      ),
    );
  }
}

/// What the import got, and what it could not use. The second half is the
/// point — "imported 412 days" beside a silently dropped fortnight is a lie
/// of omission.
class ImportReport extends StatelessWidget {
  final ImportOutcome o;

  /// Picks another file. Null leaves the cards as text.
  final VoidCallback? onRetry;

  /// False when the screen already shows its own summaries-failed card.
  final bool showRollup;
  const ImportReport(this.o, {super.key, this.onRetry, this.showRollup = true});

  Widget _rollupFailed(ImportOutcome o, AppLocalizations? l) => StatusCard(
    l?.welcomeSummariesDidNotTitle ??
        'Imported, but trends didn’t update',
    l?.welcomeSummariesDidNotBody('${o.rollupError}') ??
        'Your imported data is saved, but trends couldn’t be updated (${o.rollupError}). Open Analytics and tap Re-analyze everything.',
    icon: LucideIcons.triangleAlert,
  );

  Widget _prefsSkipped(ImportOutcome o, AppLocalizations? l) => StatusCard(
    _settingsSkippedText(l, o.prefsRefused),
    l?.welcomeSettingsSkippedBody ??
        'Those keep this phone\'s values.',
    icon: LucideIcons.fileWarning,
  );

  Widget _lost(ImportOutcome o, AppLocalizations? l) => StatusCard(
      l?.welcomePartOfFileNotUsedTitle ??
          'Part of that file could not be used',
      [
        if (o.strandedDays > 0)
          l?.welcomeStrandedDays(o.strandedDays) ??
              '${o.strandedDays} day${o.strandedDays == 1 ? '' : 's'} arrived '
              'out of order and were only used as context for the day '
              'that followed.',
        if (o.lateRows > 0)
          l?.welcomeLateRows(o.lateRows) ??
              '${o.lateRows} row${o.lateRows == 1 ? '' : 's'} arrived after '
                  'their day had already been scored and closed.',
        if (o.corruptTables.isNotEmpty)
          l?.welcomeCorruptTablesPlain(o.corruptTables.join(', ')) ??
              'Part of this backup is damaged and could not be read '
                  '(${o.corruptTables.join(', ')}).',
        if (o.archiveBucketsSkipped > 0) _archiveSkipped(o, l),
      ].join(' '),
      fix: o.corruptTables.isNotEmpty
          ? (l?.actionTryAnotherFile ?? 'Try another file')
          : (o.lateRows > 0 || o.strandedDays > 0)
          ? (l?.welcomeExportAgainInDateOrder ??
                'Export again in date order')
          : (l?.actionUpdateApp ?? 'Update the app'),
      icon: LucideIcons.fileWarning,
      onFix: o.corruptTables.isNotEmpty ? onRetry : null,
    );

  Widget _keyReentry(AppLocalizations? l, List<String> keys) =>
      Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
    if (keys.contains('coach_api_key')) StatusCard(
      l?.coachApiKeyLabel ?? 'API key',
      l?.welcomeCoachKeyReentry ??
          'The backup doesn’t include your coach API key. Enter it again in AI settings.',
      icon: LucideIcons.keyRound,
    ),
    if (keys.length > 1) const SizedBox(height: S.x3),
    if (keys.contains('coach_base_url')) StatusCard(
      l?.coachBaseUrlLabel ?? 'Base URL',
      l?.welcomeCoachServerReentry ??
          'The backup doesn’t include your coach server address. Enter it again in AI settings.',
      icon: LucideIcons.keyRound,
    ),
    if (keys.contains('coach_chatgpt')) StatusCard(
      'ChatGPT',
      l?.welcomeCoachChatGptReentry ??
          'The backup doesn’t include your ChatGPT sign-in. Sign in again in AI settings.',
      icon: LucideIcons.keyRound,
    ),
  ]);

  /// Each picked file and what became of it: a tick when it was used, a
  /// warning when it could not be. One line per file, so a selection of five
  /// never leaves the user guessing which one the headline was about.
  Widget _fileList(BuildContext c, AppLocalizations? l) {
    final p = P.of(c);
    return Surface(
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(l?.importFilesTitle ?? 'Each file', style: F.over.copyWith(color: p.ink3)),
        for (final f in o.files)
          Semantics(
            container: true,
            label: '${f.name}. ${f.summary}',
            excludeSemantics: true,
            child: Padding(
              padding: const EdgeInsets.only(top: S.x3),
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Icon(f.problem ? LucideIcons.fileWarning : LucideIcons.check,
                    size: 17, color: p.on(f.problem ? C.orange : C.green)),
                const SizedBox(width: S.x3),
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(f.name,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: F.body.copyWith(color: p.ink)),
                    Text(f.summary, style: F.over.copyWith(color: p.ink3)),
                  ]),
                ),
              ]),
            ),
          ),
      ]),
    );
  }

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = AppLocalizations.of(c);
    if (o.error != null) {
      return Semantics(
          container: true,
          liveRegion: true,
          child: StatusCard(
            l?.welcomeSourceCouldNotBeRead(o.source) ??
                '${o.source} could not be read',
            o.error!,
            fix: l?.actionTryAnotherFile ?? 'Try another file',
            icon: LucideIcons.triangleAlert,
            onFix: onRetry,
          ));
    }
    // A zero is not a success. Same tick, same words, nothing in the database.
    if (o.nothingLanded) {
      final nothing = Semantics(
          container: true,
          liveRegion: true,
          child: StatusCard(
        l?.welcomeNothingWasImported ?? 'Nothing was imported',
        // Every row refused is its own answer to "why is it empty?", and it
        // has to survive the empty case or the validation is invisible.
        o.rejectedRows.isNotEmpty
            ? [
                l?.welcomeEveryRowRefused(_rejects(o, l)) ??
                    'Every row was refused: ${_rejects(o, l)}',
                if (o.readError != null) o.readError!,
              ].join('\n')
            : o.readError ??
                // With a loss card below, that card is the reason.
                (o.lostSomething
                    ? ''
                    : l?.welcomeNothingUsableInFile ??
                        'The file was read but there was nothing in it this app '
                            'could use, or every day in it was one this band had '
                            'already measured.'),
        fix: l?.actionTryAnotherFile ?? 'Try another file',
        icon: LucideIcons.fileWarning,
        onFix: onRetry,
      ));
      // A re-import of days this phone already finalized lands nothing — and
      // can still have skipped archive buckets it could not read. That is the
      // one part of the answer the user can act on, so it is not swallowed
      // by the empty case.
      if (!o.lostSomething &&
          o.needsReentry.isEmpty &&
          o.prefsRefused == 0 &&
          o.rollupError == null &&
          o.files.isEmpty) {
        return nothing;
      }
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        nothing,
        const SizedBox(height: S.x3),
        if (o.files.isNotEmpty) ...[
          _fileList(c, l),
          const SizedBox(height: S.x3),
        ],
        if (o.needsReentry.isNotEmpty) _keyReentry(l, o.needsReentry),
        if (o.prefsRefused > 0) _prefsSkipped(o, l),
        // The rebuild after an import that added nothing can still have
        // failed; the recovery step is the same.
        if (showRollup && o.rollupError != null) _rollupFailed(o, l),
        if (o.lostSomething) _lost(o, l),
      ]);
    }
    // A journal or lab CSV writes no days, so the old headline read "0 days
    // imported" over a successful import of 300 notes / results.
    // Whichever of these is the FIRST positive one becomes the headline;
    // every other positive one folds into `also`. A vendor export with only
    // a workouts.csv selected lands 0 days, 0 journal rows and 0 lab rows, so
    // falling all the way through to "0 lab results written" used to be the
    // answer for that case too (with "journal" in place of "lab", before labs
    // existed) — `nothingLanded` already guarantees at least one is positive.
    final days = o.days > 0
        ? l?.welcomeDaysImported(o.days) ?? '${o.days} day${o.days == 1 ? '' : 's'} imported'
        : null;
    final journal = o.journalRows > 0
        ? l?.welcomeJournalDaysWritten(o.journalRows) ??
            '${o.journalRows} journal day${o.journalRows == 1 ? '' : 's'} written'
        : null;
    final labs = o.labRows > 0
        ? l?.welcomeLabResultsWritten(o.labRows) ??
            '${o.labRows} lab result${o.labRows == 1 ? '' : 's'} written'
        : null;
    final workouts = o.workouts > 0
        ? l?.welcomeWorkoutsCount(o.workouts) ??
            '${o.workouts} workout${o.workouts == 1 ? '' : 's'}'
        : null;
    final skipped = o.skippedDays > 0
        ? l?.welcomeDaysAlreadyMeasured(o.skippedDays) ??
            '${o.skippedDays} day${o.skippedDays == 1 ? '' : 's'} already measured '
                'here and left alone'
        : null;
    final archive = o.archiveBucketsRestored > 0
        ? l?.welcomeArchiveRestored(o.archiveBucketsRestored) ??
            'Raw sensor history restored or extended for '
                '${o.archiveBucketsRestored} day'
                '${o.archiveBucketsRestored == 1 ? '' : 's'}'
        : null;
    final settings = o.prefsRestored > 0
        ? l?.welcomeSettingsRestored(o.prefsRestored) ??
            '${o.prefsRestored} settings restored'
        : null;
    // A backup's rows are named only when it brought no days: next to
    // "3 days imported" a count of every row behind them says nothing more.
    final added = o.entriesAdded + (o.days == 0 ? o.rowsRestored : 0);
    final entries = added > 0
        ? l?.importEntriesAdded(added) ??
            '$added entr${added == 1 ? 'y' : 'ies'} added'
        : null;
    final entriesHere = o.entriesAlreadyHere > 0
        ? l?.importEntriesAlreadyHere(o.entriesAlreadyHere) ??
            '${o.entriesAlreadyHere} already here and left alone'
        : null;
    final differing =
        o.entriesDiffering > 0 ? _differText(l, o.entriesDiffering) : null;
    final headline = [days, journal, labs, workouts, entries, skipped, archive, settings, entriesHere, differing].firstWhere((c) => c != null)!;
    // journal is NEVER folded in here — when it isn't the headline, days > 0
    // means it gets its own "N journal days REPLACED" line below instead (a
    // different fact: a journal CSV always replaces, on any day it names).
    final also = [labs, workouts, entries, skipped, archive, settings, entriesHere, differing].whereType<String>().where((c) => c != headline).toList();
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Surface(
        child: Row(children: [
          Icon(LucideIcons.check, size: 20, color: p.on(C.green)),
          const SizedBox(width: S.x3),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Semantics(
                  liveRegion: true,
                  child: Text(headline, style: F.head.copyWith(color: p.ink))),
              Text(o.source, style: F.over.copyWith(color: p.ink3)),
              if (also.isNotEmpty)
                Text(also.join(' · '), style: F.over.copyWith(color: p.ink3)),
              if (o.days > 0 && o.journalRows > 0)
                Text(l?.welcomeJournalDaysReplaced(o.journalRows) ??
                        '${o.journalRows} journal '
                        'day${o.journalRows == 1 ? '' : 's'} replaced',
                    style: F.over.copyWith(color: p.ink3)),
            ]),
          ),
        ]),
      ),
      if (o.files.length > 1 || o.files.any((f) => f.problem)) ...[
        const SizedBox(height: S.x3),
        _fileList(c, l),
      ],
      if (o.needsReentry.isNotEmpty) ...[
        const SizedBox(height: S.x3),
        _keyReentry(l, o.needsReentry),
      ],
      if (o.prefsRefused > 0) ...[
        const SizedBox(height: S.x3),
        _prefsSkipped(o, l),
      ],
      // REJECTED, never clamped. A row outside its declared range is not
      // salvageable by trimming it — that would store a value the user never
      // wrote — so it is refused by line number and the other 300 land.
      if (o.rejectedRows.isNotEmpty) ...[
        const SizedBox(height: S.x3),
        StatusCard(
          l?.welcomeRowsRefused(o.rejectedRows.length) ??
              '${o.rejectedRows.length} '
                  'row${o.rejectedRows.length == 1 ? ' was' : 's were'} refused',
          l?.welcomeRejectedDetail(_rejects(o, l)) ??
              '${_rejects(o, l)} Nothing was trimmed to fit — fix those lines and '
                  'import again.',
          icon: LucideIcons.fileWarning,
        ),
      ],
      if (o.readError != null) ...[
        const SizedBox(height: S.x3),
        StatusCard(
          l?.welcomeOneFileCouldNotBeRead ??
              'One of those files could not be read',
          l?.welcomeRestImported('${o.readError}') ??
              'The rest imported. ${o.readError}',
          icon: LucideIcons.fileWarning,
        ),
      ],
      if (showRollup && o.rollupError != null) ...[
        const SizedBox(height: S.x3),
        _rollupFailed(o, l),
      ],
      if (o.lostSomething) ...[
        const SizedBox(height: S.x3),
        _lost(o, l),
      ],
    ]);
  }
}

/// Archive buckets a backup import could not use. Shared by the empty and
/// the partial report so the two can never say different things.
String _archiveSkipped(ImportOutcome o, AppLocalizations? l) {
  final n = o.archiveBucketsSkipped;
  return l?.welcomeArchiveSkipped(n) ??
      '$n day${n == 1 ? '' : 's'} of saved sensor history '
          '${n == 1 ? 'is' : 'are'} in a format this version can’t read. '
          'Update the app, then import the backup again.';
}

/// The first few refusals, with a count for the rest. Six is where a
/// StatusCard stops being read.
String _rejects(ImportOutcome o, AppLocalizations? l) {
  final shown = o.rejectedRows.take(6).join('; ');
  final more = o.rejectedRows.length - 6;
  if (more <= 0) return '$shown.';
  return l?.welcomeRejectsMore(shown, more) ?? '$shown; and $more more.';
}
