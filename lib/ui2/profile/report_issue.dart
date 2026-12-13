// Report an issue: category, title, what happened, an optional screenshot and
// an optional database. Uploaded only when the user taps Create ticket, sealed
// on the phone (lib/support/report_crypto.dart). "Share locally" hands the same
// archive to the share sheet with no network and no size limit.

import 'dart:io';
import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart'
    show Clipboard, ClipboardData, HapticFeedback;
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../data/export_retention.dart' show pruneSharedReports;
import '../../l10n/app_localizations.dart';
import '../../state/app_state.dart';
import '../../support/issue_report.dart';
import '../../sync/file_log.dart';
import '../activity/share.dart' show shareOrigin;
import '../ui2.dart';
import 'profile.dart';

/// Sends or shares a built draft; a test seam in place of collect, seal and
/// upload (or share).
typedef ReportSubmit = Future<void> Function(ReportDraft draft,
    {required bool upload});

class ReportIssueScreen extends StatefulWidget {
  const ReportIssueScreen({
    super.key,
    this.origin,
    this.originCategory = ReportCategory.other,
    this.lastBuzzTest,
    @visibleForTesting this.submitForTest,
  });

  /// Where "Something went wrong?" was tapped. With one, the screen is the
  /// short v11 form (one text box, two attachments); without, the full form.
  final String? origin;
  final ReportCategory originCategory;

  /// The newest buzz-test result file, if any; null means no buzz-test result is available.
  final Future<String?> Function()? lastBuzzTest;
  final ReportSubmit? submitForTest;

  @override
  State<ReportIssueScreen> createState() => _ReportIssueScreenState();
}

class _ReportIssueScreenState extends State<ReportIssueScreen> {
  final _title = TextEditingController();
  final _body = TextEditingController();
  final _contact = TextEditingController();
  ReportCategory _category = ReportCategory.other;
  String? _shot;
  bool _logs = true;
  String? _buzzTest;
  bool _attachBuzzTest = true;
  bool _db = false; // OFF by default: 2 weeks of the user's health record
  bool _full = false; // whole database, Share locally only; OFF by default
  bool _busy = false;
  String? _step; // what the tapped button says while it works
  bool _ticketBusy = false; // which button is the busy one
  SentReport? _sent;
  int? _error; // HTTP status of a failed send, 0 = no answer, -1 = no title, -2 = save failed
  // Whether the failed send carried the database. A 507 without one is the
  // server's hard ceiling: dropping the database cannot help.
  bool _errDb = false;
  List<SentReport> _reports = const [];

  @override
  void initState() {
    super.initState();
    _category = widget.originCategory;
    _reload();
    if (widget.origin != null) _findBuzzTest();
  }

  Future<void> _findBuzzTest() async {
    String? path;
    try {
      path = await widget.lastBuzzTest?.call();
      if (path != null && !File(path).existsSync()) path = null;
    } catch (_) {}
    if (mounted) setState(() => _buzzTest = path);
  }

  /// The origin form's title: the first line typed, at most 120 characters.
  String get _originTitle {
    final first = _body.text.trim().split('\n').first.trim();
    return first.length <= 120 ? first : first.substring(0, 120);
  }

  @override
  void dispose() {
    _title.dispose();
    _body.dispose();
    _contact.dispose();
    super.dispose();
  }

  Future<void> _reload() async {
    final r = await loadSentReports();
    if (mounted) setState(() => _reports = r);
  }

  ReportDraft _draft() => widget.origin != null
      ? ReportDraft(
          category: _category,
          title: _originTitle,
          description: _body.text.trim(),
          includeLogs: _logs,
          buzzTestPath: _attachBuzzTest ? _buzzTest : null,
        )
      : ReportDraft(
          category: _category,
          title: _title.text.trim(),
          description: _body.text.trim(),
          contact: _contact.text.trim(),
          screenshotPath: _shot,
          includeDatabase: _db,
          fullDatabase: _full,
        );

  String _stageText(AppLocalizations l, ReportStage s) => switch (s) {
        ReportStage.collecting => l.reportStageCollecting,
        ReportStage.logs => l.reportStageLogs,
        ReportStage.slice => l.reportStageSlice,
        ReportStage.database => l.reportStageDatabase,
        ReportStage.packing => l.reportStagePacking,
      };

  void _setStep(String s) {
    if (mounted) setState(() => _step = s);
  }

  Future<void> _send() async {
    if (_full) return; // the full database is never uploaded
    if (_draft().title.isEmpty) {
      setState(() => _error = -1);
      return;
    }
    final test = widget.submitForTest;
    if (test != null) {
      setState(() => _error = null);
      return test(_draft(), upload: true);
    }
    final l = _l(context);
    setState(() {
      _ticketBusy = true;
      _step = l.reportStageCollecting;
      _busy = true;
      _error = null;
      _sent = null;
    });
    final files = <File>[];
    final draft = _draft();
    try {
      // Too big even with 1 day of second-by-second data: 413, which points
      // to Share locally.
      final r = await prepareReportUpload(context.read<AppState>(), draft,
          onStage: (st) => _setStep(_stageText(l, st)),
          onSealing: () => _setStep(l.reportStageEncrypting),
          maxBytes:
              draft.includeDatabase ? kReportMaxBytesWithDb : kReportMaxBytes);
      files.add(r.blob);
      final mb = r.blob.lengthSync() / (1024 * 1024);
      _setStep(l.reportStageUploading(
          mb >= 10 ? '${mb.round()}' : mb.toStringAsFixed(1)));
      final sent = await sendReport(reportServerMeta(draft, r.meta), r.blob);
      if (mounted) {
        // contact stays; the ID card and My reports keep the reference
        if (_title.text.trim() == draft.title) _title.clear();
        if (_body.text.trim() == draft.description) _body.clear();
        setState(() {
          _sent = sent;
          _shot = null;
          _db = false;
        });
      }
      await _reload().catchError((_) {}); // sent already, a failed list read is not a failed send
    } on ReportSendError catch (e) {
      unawaited(FileLog.write('[report] create ticket failed: $e'));
      if (mounted) {
        setState(() {
          _error = e.status;
          _errDb = draft.includeDatabase;
        });
      }
    } catch (e, st) {
      // Kept in the sync log, so the next report (or Share locally) carries it.
      unawaited(FileLog.write('[report] create ticket failed: $e\n$st'));
      if (mounted) setState(() => _error = 0);
    } finally {
      for (final f in files) {
        try {
          await f.delete();
        } catch (_) {}
      }
      if (mounted) {
        setState(() {
          _busy = false;
          _step = null;
        });
      }
    }
  }

  Future<void> _save() async {
    if (widget.origin != null && _draft().title.isEmpty) {
      setState(() => _error = -1);
      return;
    }
    final test = widget.submitForTest;
    if (test != null) return test(_draft(), upload: false);
    final origin = shareOrigin(context);
    final l = _l(context);
    setState(() {
      _ticketBusy = false;
      _step = l.reportStageCollecting;
      _busy = true;
      _error = null;
    });
    try {
      final r = await collectReport(context.read<AppState>(), _draft(),
          onStage: (st) => _setStep(_stageText(l, st)));
      await pruneSharedReports(r.zip.parent, current: r.zip);
      _setStep(l.reportStageSharing);
      await Share.shareXFiles([XFile(r.zip.path)],
          subject: 'OpenStrap issue report', sharePositionOrigin: origin);
    } catch (e) {
      if (mounted) setState(() => _error = e is ReportSendError ? e.status : -2);
    } finally {
      // The zip is not deleted here: the share target can still be reading
      // it after the sheet returns. pruneSharedReports keeps the newest two,
      // and collectReport sweeps any older than ten minutes on the next run.
      if (mounted) {
        setState(() {
          _busy = false;
          _step = null;
        });
      }
    }
  }

  Future<void> _pickShot() async {
    final picked = await FilePicker.platform.pickFiles(type: FileType.image);
    final path = picked?.files.single.path;
    if (path != null && mounted) setState(() => _shot = path);
  }

  Future<void> _delete(SentReport r) async {
    final l = _l(context);
    final messenger = ScaffoldMessenger.of(context);
    if (_busy) return;
    // The row is the whole tap target and its title is the ID people come
    // here to copy, while the delete drops the ticket on the server and the
    // only copy of its delete token, so one stray tap had no way back.
    final ok = await confirmRemove(context,
        title: l.reportDeleteConfirmTitle(r.id),
        body: l.reportDeleteConfirmBody,
        remove: l.reportDelete);
    if (!ok || !mounted || _busy) return;
    setState(() => _busy = true);
    try {
      await deleteReport(r);
      await _reload().catchError((_) {}); // deleted already, a failed list read is not a failed delete
    } catch (_) {
      messenger.showSnackBar(SnackBar(content: Text(l.reportDeleteFailed)));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  static AppLocalizations _l(BuildContext c) =>
      AppLocalizations.of(c) ?? lookupAppLocalizations(const Locale('en'));

  String _why(AppLocalizations l, int status) => switch (status) {
        -1 => widget.origin != null ? l.reportSayWhatFirst : l.reportNeedTitle,
        413 => l.reportTooLarge,
        429 => l.reportRateLimited,
        507 => _errDb ? l.reportStorageFull : l.reportStorageFullNoDb,
        _ => l.reportSendFailed,
      };

  Widget _field(BuildContext c, TextEditingController ctl, String label,
      String hint, {int lines = 1, int? max, String? error}) {
    final p = P.of(c);
    return Padding(
      padding: const EdgeInsets.only(bottom: S.x4),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        ExcludeSemantics(
            child: Text(label, style: F.over.copyWith(color: p.ink3))),
        Semantics(
          label: label,
          child: TextField(
          controller: ctl,
          onChanged: (_) {
            if (_error == -1) setState(() => _error = null);
          },
          minLines: lines,
          maxLines: lines == 1 ? 1 : null,
          maxLength: max,
          style: F.body.copyWith(color: p.ink),
          decoration: InputDecoration(
            hintText: hint,
            errorText: error,
            errorStyle: F.cap.copyWith(color: p.on(C.red)),
            hintStyle: F.body.copyWith(color: p.ink3),
            isDense: true,
            counterText: '',
            contentPadding: const EdgeInsets.symmetric(vertical: S.x3),
            enabledBorder:
                UnderlineInputBorder(borderSide: BorderSide(color: p.line)),
            focusedBorder: UnderlineInputBorder(
                borderSide: BorderSide(color: p.on(C.green))),
          ),
        )),
      ]),
    );
  }

  @override
  Widget build(BuildContext c) {
    final p = P.of(c);
    final l = _l(c);
    final draft = _draft();
    final names = {
      ReportCategory.sync: l.reportCategorySync,
      ReportCategory.sleep: l.reportCategorySleep,
      ReportCategory.recovery: l.reportCategoryRecovery,
      ReportCategory.workout: l.reportCategoryWorkout,
      ReportCategory.pairing: l.reportCategoryPairing,
      ReportCategory.other: l.reportCategoryOther,
    };
    final err = _error;
    return Scaffold(
      backgroundColor: p.bg,
      body: SafeArea(
        child: Column(children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: S.x4),
            child: NavBar(widget.origin == null ? l.reportNavTitle : l.ghSomethingWentWrong),
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(S.x4, 0, S.x4, S.x10),
              children: widget.origin != null
                  ? [..._originRows(c, p, l), ..._outcome(c, p, l), ..._history(c, l)]
                  : [
                Text(l.reportCategoryGroup,
                    style: F.over.copyWith(color: p.ink3)),
                const SizedBox(height: S.x2),
                Wrap(spacing: S.x2, runSpacing: S.x2, children: [
                  for (final e in names.entries)
                    Pressable(
                      onTap: () => setState(() => _category = e.key),
                      semanticLabel: e.key == _category
                          ? '${e.value}${l.settingsSelectedSuffix}'
                          : e.value,
                      child: Pill(e.value,
                          e.key == _category ? C.green : C.n500,
                          icon: e.key == _category ? LucideIcons.check : null),
                    ),
                ]),
                const SizedBox(height: S.x5),
                _field(c, _title, l.reportTitleLabel, l.reportTitleHint,
                    max: 120, error: err == -1 ? l.reportNeedTitle : null),
                _field(c, _body, l.reportDescriptionLabel,
                    l.reportDescriptionHint,
                    lines: 4, max: 4000),
                _field(c, _contact, l.reportContactLabel, l.reportContactHint,
                    max: 200),
                settingsGroup(c, l.reportAttachGroup, [
                  SetRow(LucideIcons.image, C.blue,
                      _shot == null
                          ? l.reportScreenshotRow
                          : l.reportScreenshotRemove,
                      sub: _shot?.split(Platform.pathSeparator).last ?? '',
                      onTap: _busy
                          ? null
                          : _shot == null
                              ? _pickShot
                              : () => setState(() => _shot = null)),
                  SetRow(LucideIcons.database, C.red, l.reportDatabaseRow,
                      sub: _full
                          ? l.reportDatabaseCovered
                          : l.reportDatabaseWarning,
                      trailing: Switch(
                          value: _db || _full,
                          onChanged: _busy || _full
                              ? null
                              : (v) => setState(() => _db = v)),
                      chevron: false,
                      onTap: _busy || _full
                          ? null
                          : () => setState(() => _db = !_db)),
                  SetRow(LucideIcons.database, C.red, l.reportFullDatabaseRow,
                      sub: l.reportFullDatabaseWarning,
                      trailing: Switch(
                          value: _full,
                          onChanged:
                              _busy ? null : (v) => setState(() => _full = v)),
                      chevron: false,
                      onTap:
                          _busy ? null : () => setState(() => _full = !_full)),
                ]),
                const SizedBox(height: S.x5),
                settingsGroup(c, l.reportIncludedGroup, [
                  for (final path in reportPaths(
                      screenshotExt: draft.screenshotExt,
                      database: draft.includeDatabase,
                      fullDatabase: draft.fullDatabase))
                    SetRow(LucideIcons.fileText, C.n500, path,
                        sub: describeReportFile(l, path), chevron: false),
                ]),
                const SizedBox(height: S.x2),
                Text(l.reportIncludedNote,
                    style: F.cap.copyWith(color: p.ink2, height: 1.5)),
                ..._outcome(c, p, l),
                const SizedBox(height: S.x5),
                Opacity(
                  opacity: _full ? 0.4 : 1,
                  child: BigButton(
                      _step != null && _ticketBusy ? _step! : l.reportSend,
                      icon: LucideIcons.send,
                      busy: _step != null && _ticketBusy,
                      onTap: _busy || _full ? null : _send),
                ),
                if (_full) ...[
                  const SizedBox(height: S.x2),
                  Text(l.reportFullDatabaseNoUpload,
                      style: F.cap.copyWith(color: p.ink2, height: 1.5)),
                ],
                const SizedBox(height: S.x3),
                BigButton(
                    _step != null && !_ticketBusy
                        ? _step!
                        : l.reportSaveInstead,
                    icon: LucideIcons.share2,
                    soft: true,
                    busy: _step != null && !_ticketBusy,
                    onTap: _busy ? null : _save),
                ..._history(c, l),
              ],
            ),
          ),
        ]),
      ),
    );
  }
  /// The v11 form behind a "Something went wrong?" link: what happened, the
  /// app log and the last buzz test, and copy that says what is really sent
  /// (pilot-15 Q-7: the title and text travel as written in the ticket's
  /// meta; the archive is sealed on the phone).
  List<Widget> _originRows(BuildContext c, P p, AppLocalizations l) => [
        Text(l.ghFromOrigin(widget.origin!),
            style: F.cap.copyWith(color: p.ink3)),
        const SizedBox(height: S.x3),
        TextField(
          controller: _body,
          onChanged: (_) {
            if (_error == -1) setState(() => _error = null);
          },
          minLines: 4,
          maxLines: null,
          maxLength: 4000,
          style: F.body.copyWith(color: p.ink),
          decoration: InputDecoration(
            hintText: l.reportOriginHint,
            hintStyle: F.body.copyWith(color: p.ink3),
            counterText: '',
            filled: true,
            fillColor: p.card,
            contentPadding: const EdgeInsets.all(S.x3),
            border: OutlineInputBorder(
                borderRadius: R.rMd, borderSide: BorderSide.none),
          ),
        ),
        const SizedBox(height: S.x3),
        _tick(c, p, l.reportAttachLog, l.reportAttachLogSub, _logs,
            _busy ? null : () => setState(() => _logs = !_logs),
            key: const ValueKey('report-attach-log')),
        if (_buzzTest != null)
          _tick(c, p, l.reportAttachBuzzTest, l.reportAttachBuzzTestSub,
              _attachBuzzTest,
              _busy
                  ? null
                  : () => setState(() => _attachBuzzTest = !_attachBuzzTest),
              key: const ValueKey('report-attach-buzz-test')),
        const SizedBox(height: S.x4),
        BigButton(_step != null && _ticketBusy ? _step! : l.reportSendReport,
            key: const ValueKey('report-send'),
            icon: LucideIcons.send,
            busy: _step != null && _ticketBusy,
            onTap: _busy ? null : _send),
        const SizedBox(height: S.x3),
        BigButton(_step != null && !_ticketBusy ? _step! : l.reportShareAsFile,
            key: const ValueKey('report-share'),
            icon: LucideIcons.share2,
            soft: true,
            busy: _step != null && !_ticketBusy,
            onTap: _busy ? null : _save),
        const SizedBox(height: S.x3),
        Text(l.reportOriginFootnote,
            style: F.cap.copyWith(color: p.ink2, height: 1.5)),
      ];

  /// One tick row: a check box, a label and one faint line under it.
  Widget _tick(BuildContext c, P p, String label, String sub, bool on,
          VoidCallback? onTap, {Key? key}) =>
      Pressable(
        key: key,
        onTap: onTap,
        semanticLabel: label,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: S.x2),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Icon(on ? LucideIcons.squareCheck : LucideIcons.square,
                size: 20, color: on ? p.on(C.green) : p.ink3),
            const SizedBox(width: S.x3),
            Expanded(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(label, style: F.body.copyWith(color: p.ink)),
                    Text(sub, style: F.cap.copyWith(color: p.ink3)),
                  ]),
            ),
          ]),
        ),
      );

  List<Widget> _outcome(BuildContext c, P p, AppLocalizations l) {
    final err = _error;
    final sent = _sent;
    return [
                if (sent != null) ...[
                  const SizedBox(height: S.x5),
                  StatusCard(l.reportSentTitle, l.reportSentBody(sent.id),
                      icon: LucideIcons.check,
                      fix: l.reportCopyId,
                      onFix: () async {
                        final messenger = ScaffoldMessenger.of(c);
                        await Clipboard.setData(ClipboardData(text: sent.id));
                        HapticFeedback.selectionClick();
                        messenger.showSnackBar(
                            SnackBar(content: Text(l.reportIdCopied(sent.id))));
                      }),
                ],
                if (err != null && (err != -1 || widget.origin != null)) ...[
                  const SizedBox(height: S.x5),
                  StatusCard(
                      err == -2 ? l.reportSaveFailedTitle : l.reportNotSentTitle,
                      err == -2 ? l.reportSaveFailedBody : _why(l, err),
                      icon: LucideIcons.triangleAlert,
                      fix: err == -1 ? '' : err == -2
                              ? l.reportSaveRetry
                              : err == 507 && _errDb
                                  ? l.reportSendWithoutDb
                                  : l.reportSaveInstead,
                      onFix: err == -1 ? null : err == 507 && _errDb
                              ? () {
                                  setState(() => _db = false);
                                  _send();
                                }
                              : _save),
                ],
    ];
  }
  List<Widget> _history(BuildContext c, AppLocalizations l) {
    final date = MaterialLocalizations.of(c);
    return [
                if (_reports.isNotEmpty) ...[
                  const SizedBox(height: S.x5),
                  settingsGroup(c, l.reportMyReportsGroup, [
                    for (final r in _reports.reversed)
                      SetRow(LucideIcons.fileText, C.n500, r.id,
                          sub: l.reportMyReportsSub(
                              date.formatMediumDate(r.expiresAt.toLocal())),
                          value: l.reportDelete,
                          chevron: false,
                          onTap: _busy ? null : () => _delete(r)),
                  ]),
                ],
    ];
  }
}
