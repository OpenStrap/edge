// CoachDb — a READ-ONLY SQL layer the AI coach queries directly.
//
// The model emits raw SELECTs; we execute them against a SEPARATE read-only
// handle, over DERIVED-only views (v_metric/v_daily/v_series/v_hypnogram/
// v_sessions/v_baselines/v_insights — created by LocalDb._ensureCoachViews).
//
// THREE layers of safety, all fail-closed:
//
//   1. guardAndPrepare() — a static validator built on a real (small) SQL
//      lexer + table-reference parser, NOT a single regex. It is an
//      ALLOW-LIST: SELECT/WITH only, single statement, no comments, no
//      DML/DDL/PRAGMA, and EVERY table position (including the extra members
//      of a comma-separated implicit cross-join, which the old FROM/JOIN
//      regex never even looked at) must resolve to an allow-listed `v_*` view
//      or a CTE declared in the same statement. Anything else — a base table,
//      a schema-qualified name, sqlite_master/sqlite_schema, a table-valued
//      function, a subquery in FROM — is rejected because it is not on the
//      list, so a table added to the schema tomorrow is closed by default
//      instead of open by default.
//
//   2. _assertAllowedBtrees() — a STRUCTURAL check that does not trust the
//      parser at all. sqflite exposes no sqlite3_set_authorizer() hook and a
//      read-only handle still sees every table in the file, so we ask SQLite
//      itself which btrees a statement would open: `EXPLAIN <sql>` lists the
//      OpenRead/ReopenIdx opcodes with the ROOT PAGE of each btree, and
//      sqlite_master maps root pages back to the owning table. The allowed
//      root-page set is derived (once, at runtime) by EXPLAINing the allowed
//      views themselves, so it is exactly "the base tables the coach views
//      are made of" — every other btree in the database, including
//      workout_route (raw GPS) and sqlite_master, is unreachable no matter
//      what the text-level parser thinks. This is the authorizer we can't
//      install, implemented with the compiler's own answer.
//
//   3. A read-only Database handle (openDatabase readOnly:true) — even if
//      both layers above were bypassed, SQLite physically refuses writes/DDL.

import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import '../data/db.dart';
import '../state/vitals_only.dart';

/// Thrown by [CoachDb.guardAndPrepare] when a query is rejected. The reason is
/// surfaced back to the model so it can self-correct.
class SqlGuardError implements Exception {
  final String reason;
  SqlGuardError(this.reason);
  @override
  String toString() => reason;
}

class CoachDb {
  CoachDb._();

  /// The ONLY relations the coach may name in a table position — derived,
  /// never raw. This is the whole allow-list: a CTE declared inside the same
  /// statement is the only other thing that may appear after FROM/JOIN.
  static const Set<String> allowedViews = {
    'v_metric',
    'v_daily',
    'v_series',
    'v_hypnogram',
    'v_sessions',
    'v_baselines',
    'v_insights',
    'v_ecg_readings',
  };

  // Keywords that must never appear as standalone tokens (anything mutating or
  // schema-touching). SELECT/WITH/FROM/JOIN/WHERE/etc. are fine and not listed.
  static const Set<String> _banned = {
    'insert', 'update', 'delete', 'drop', 'alter', 'create', 'replace',
    'truncate', 'attach', 'detach', 'pragma', 'vacuum', 'reindex', 'analyze',
    'begin', 'commit', 'rollback', 'savepoint', 'grant', 'revoke', 'trigger',
    'into', 'load_extension', 'explain',
    // A recursive CTE's working table is an ephemeral btree (OpenEphemeral/
    // OpenPseudo), which layer 2 deliberately doesn't track — so a query like
    // `WITH RECURSIVE x(n) AS (...) SELECT count(*) FROM x` can touch zero
    // real views and sail through both layers while spinning unboundedly.
    // The coach has no legitimate use for one over 7 small derived views, so
    // it's rejected outright here instead of trusted to layer 2.
    'recursive',
  };

  /// Real on-disk relations. This is NOT the security boundary any more (the
  /// allow-list above is) — it is a redundant net whose only jobs are to give
  /// the model a clearer rejection reason and to stop a CTE from SHADOWING a
  /// real table name. Anything missing from it is still rejected by the
  /// allow-list; nothing here is ever reachable.
  static const Set<String> reservedTableNames = {
    // derived / user tables
    'day_result', 'metric_series', 'baselines', 'derived_day', 'sessions',
    'notifications', 'journal', 'cycle_log', 'cycle_symptom', 'notif_fired',
    'stress_note',
    'sleep_override', 'sleep_session_candidates', 'wake_day_features',
    'workout_suggestions', 'workout_route', 'live_coverage',
    'session_score_mask', 'session_sensor',
    // raw / decoded substrate
    'raw_records', 'raw_archive', 'raw_archive_frames', 'raw_archive_legacy',
    'raw_archive_view',
    'decoded_onehz', 'decoded_rr', 'samples',
    'events', 'band_events', 'band_battery', 'substrate_archive',
    'device_coverage', 'signal_priority',
    // WHOOP MG ECG. `ecg_reading` is a base table of an allowed view, so the
    // structural gate would admit its btree — this token-level block is what
    // keeps `device_id`/`notes` (never in the view) out of run_sql. The two
    // packet tables are unreachable at both layers.
    'ecg_reading', 'ecg_reading_packet', 'ecg_raw_packet',
    // sync / compute bookkeeping
    'sync_ledger', 'sync_quarantine', 'sync_cursor', 'sync_ledger_legacy',
    'sync_quarantine_legacy', 'sync_cursor_legacy', 'compute_jobs',
    'compute_freshness',
    // sqlite internals (the sqlite_* prefix is rejected wholesale as well)
    'sqlite_master', 'sqlite_schema', 'sqlite_temp_master',
    'sqlite_temp_schema', 'sqlite_sequence', 'sqlite_stat1', 'dbstat',
  };

  /// Tokens that can follow a table reference without being an alias.
  static const Set<String> _clauseKeywords = {
    'where', 'group', 'order', 'limit', 'offset', 'having', 'window', 'union',
    'intersect', 'except', 'on', 'using', 'join', 'inner', 'left', 'right',
    'full', 'cross', 'natural', 'and', 'or', 'as', 'values', 'returning',
    'select', 'from', 'with', 'not',
  };

  /// Keywords that end a FROM clause (after them a depth-0 comma is a
  /// GROUP BY / ORDER BY list, not another table). `offset` is left out: it
  /// only ever follows LIMIT, so inside a FROM clause it is a column name.
  /// `window` is a keyword only as `window <name> as` (see [_endsFrom]).
  static const Set<String> _fromEnd = {
    'where', 'group', 'order', 'limit', 'having', 'union', 'intersect',
    'except', 'values', 'returning', 'select',
  };

  static Database? _ro;
  static Set<int>? _allowedRoots;

  /// Open (and cache) a read-only handle. Ensures the RW handle first so the
  /// views exist (a read-only handle can't CREATE VIEW).
  static Future<Database> _readonly() async {
    final cached = _ro;
    if (cached != null && cached.isOpen) return cached;
    await LocalDb.instance; // creates/repairs schema + views on the RW handle
    final dir = await getDatabasesPath();
    // singleInstance:false or sqflite hands back the app's open writer for
    // the same path (readOnly ignored), and closing "ours" closes LocalDb.
    _ro = await openDatabase(p.join(dir, LocalDb.dbName),
        readOnly: true, singleInstance: false);
    return _ro!;
  }

  static Future<void> close() async {
    await _ro?.close();
    _ro = null;
    _allowedRoots = null;
  }

  // ── layer 1: lexer + table-reference parser ────────────────────────────────

  /// Validate + normalize an LLM-supplied SELECT. Throws [SqlGuardError] on any
  /// rejection. Returns the (possibly LIMIT-appended) query to execute.
  static String guardAndPrepare(String raw, {int rowCap = 200}) {
    var s = raw.trim();
    if (s.isEmpty) throw SqlGuardError('Empty query.');
    if (s.codeUnits.contains(0)) throw SqlGuardError('Illegal character.');

    // (a) Strip one optional trailing ';' before anything else, so the
    //     single-statement check below sees only genuine inner separators.
    var body = s.endsWith(';') ? s.substring(0, s.length - 1).trim() : s;
    if (body.isEmpty) throw SqlGuardError('Empty query.');

    // (b) Mask string literals to a neutral numeric token. Quoted IDENTIFIERS
    //     ("x", `x`, [x]) are rejected outright — the coach never needs them,
    //     and SQLite's double-quote fallback (a bare "foo" silently becomes a
    //     string when it doesn't resolve to a column) is a parser trap.
    final masked = _maskStrings(body);

    // (c) No comments (they can hide payloads) — checked on the MASKED text so
    //     an inline '--' inside a legitimate string value isn't a false hit.
    if (masked.contains('--') ||
        masked.contains('/*') ||
        masked.contains('*/')) {
      throw SqlGuardError('Comments are not allowed.');
    }
    // (d) Single statement.
    if (masked.contains(';')) {
      throw SqlGuardError('Only one statement is allowed.');
    }
    // (e) Must start with SELECT or WITH.
    final lower = masked.toLowerCase();
    if (!(lower.startsWith('select') || lower.startsWith('with'))) {
      throw SqlGuardError('Query must start with SELECT or WITH.');
    }

    final toks = _lex(lower);

    // (f) Banned keywords + reserved relation names, anywhere.
    for (final t in toks) {
      if (!t.ident) continue;
      if (_banned.contains(t.text)) {
        throw SqlGuardError('Disallowed keyword: ${t.text}');
      }
      if (t.text.startsWith('sqlite_') || t.text.startsWith('pragma_')) {
        throw SqlGuardError('SQLite internals are not queryable: ${t.text}');
      }
      if (reservedTableNames.contains(t.text)) {
        throw SqlGuardError('Table not allowed: ${t.text}. '
            'Allowed views: ${allowedViews.join(', ')}.');
      }
    }

    // (g) CTE names declared via `<name> AS (` become valid table targets.
    //     A CTE may not shadow an allowed view (that would silently redefine
    //     the coach's data surface) — shadowing a REAL table is already
    //     impossible because (f) rejects every reserved name outright.
    final cte = _cteNames(toks);
    for (final c in cte) {
      if (allowedViews.contains(c)) {
        throw SqlGuardError('A CTE may not shadow the view "$c".');
      }
    }

    // (h) THE allow-list gate: parse every table position and require it to be
    //     an allowed view or a declared CTE. Comma-separated cross-joins,
    //     subqueries in FROM, table-valued functions and schema-qualified
    //     names are all handled here (the old single-regex version only ever
    //     saw the identifier directly after FROM/JOIN).
    final refs = _tableRefs(toks, allowed: {...allowedViews, ...cte});
    if (refs.isEmpty) throw SqlGuardError('No table reference found.');

    // (h2) RECURSIVE is optional in SQLite: a CTE that reads itself in its own
    //      body recurses whether or not the keyword is there, and its working
    //      table is invisible to layer 2. Without this, dropping the keyword
    //      from a rejected query gets an unbounded generator past both layers,
    //      and the read-only handle can't be closed until the statement ends.
    final selfRef = _selfReferencingCte(toks, cte);
    if (selfRef != null) {
      throw SqlGuardError(
          'Recursive CTEs are not allowed: "$selfRef" reads from itself.');
    }

    // (i) Cap the rows. A LIMIT anywhere (a subquery's, or the model's own
    //     LIMIT 100000) does not cap the outer result, and every row crosses
    //     the platform channel before take(rowCap), so wrap instead.
    if (!RegExp(r'\blimit\b', caseSensitive: false).hasMatch(lower)) {
      return '$body LIMIT $rowCap';
    }
    return 'SELECT * FROM ($body) LIMIT $rowCap';
  }

  /// Replace every single-quoted string literal with the neutral token `0`.
  /// Rejects unterminated literals and every quoted-identifier form.
  static String _maskStrings(String src) {
    final out = StringBuffer();
    var i = 0;
    while (i < src.length) {
      final c = src[i];
      if (c == "'") {
        i++;
        var closed = false;
        while (i < src.length) {
          if (src[i] == "'") {
            if (i + 1 < src.length && src[i + 1] == "'") {
              i += 2;
              continue;
            }
            i++;
            closed = true;
            break;
          }
          i++;
        }
        if (!closed) throw SqlGuardError('Unterminated string literal.');
        out.write('0');
        continue;
      }
      if (c == '"' || c == '`' || c == '[' || c == ']') {
        throw SqlGuardError(
            'Quoted identifiers are not allowed — use bare view names.');
      }
      out.write(c);
      i++;
    }
    return out.toString();
  }

  static List<_Tok> _lex(String s) {
    final out = <_Tok>[];
    var i = 0;
    bool identStart(String c) =>
        (c.codeUnitAt(0) >= 97 && c.codeUnitAt(0) <= 122) || c == '_';
    bool identPart(String c) =>
        identStart(c) || (c.codeUnitAt(0) >= 48 && c.codeUnitAt(0) <= 57);
    bool digit(String c) => c.codeUnitAt(0) >= 48 && c.codeUnitAt(0) <= 57;
    while (i < s.length) {
      final c = s[i];
      if (c.trim().isEmpty) {
        i++;
        continue;
      }
      if (identStart(c)) {
        final st = i;
        while (i < s.length && identPart(s[i])) {
          i++;
        }
        out.add(_Tok(s.substring(st, i), true));
        continue;
      }
      if (digit(c)) {
        final st = i;
        while (i < s.length && (digit(s[i]) || s[i] == '.')) {
          i++;
        }
        out.add(_Tok(s.substring(st, i), false));
        continue;
      }
      out.add(_Tok(c, false));
      i++;
    }
    return out;
  }

  /// CTE names: an identifier preceded by `with`/`recursive`/`,` and followed
  /// (past an optional parenthesised column list) by `as (`. `recursive` is
  /// recognized here only so a recursive CTE's name still resolves as a valid
  /// alias target for the diagnostics above — the keyword itself is banned by
  /// [_banned], so this path never actually runs for one.
  static Set<String> _cteNames(List<_Tok> toks) {
    final names = <String>{};
    for (var i = 1; i < toks.length; i++) {
      final prev = toks[i - 1];
      final t = toks[i];
      if (!t.ident) continue;
      final opensCte = (prev.ident && (prev.text == 'with' || prev.text == 'recursive')) ||
          (!prev.ident && prev.text == ',');
      if (!opensCte) continue;
      var j = i + 1;
      if (j < toks.length && !toks[j].ident && toks[j].text == '(') {
        j = _skipParens(toks, j);
      }
      if (j < toks.length && toks[j].ident && toks[j].text == 'as') {
        var k = j + 1;
        // AS [NOT] MATERIALIZED (
        while (k < toks.length &&
            toks[k].ident &&
            (toks[k].text == 'not' || toks[k].text == 'materialized')) {
          k++;
        }
        if (k < toks.length && !toks[k].ident && toks[k].text == '(') {
          names.add(t.text);
        }
      }
    }
    return names;
  }

  /// The first CTE whose own `AS (...)` body has its name in a table position,
  /// or null. Table positions come from [_tableRefs] run over the body alone,
  /// so a column that merely shares the CTE's name doesn't count.
  static String? _selfReferencingCte(List<_Tok> toks, Set<String> cte) {
    for (var i = 1; i < toks.length; i++) {
      final prev = toks[i - 1];
      final t = toks[i];
      if (!t.ident || !cte.contains(t.text)) continue;
      final opensCte = (prev.ident && prev.text == 'with') ||
          (!prev.ident && prev.text == ',');
      if (!opensCte) continue;
      var j = i + 1;
      if (j < toks.length && !toks[j].ident && toks[j].text == '(') {
        j = _skipParens(toks, j);
      }
      if (j >= toks.length || !toks[j].ident || toks[j].text != 'as') continue;
      var k = j + 1;
      while (k < toks.length &&
          toks[k].ident &&
          (toks[k].text == 'not' || toks[k].text == 'materialized')) {
        k++;
      }
      if (k >= toks.length || toks[k].ident || toks[k].text != '(') continue;
      final end = _skipParens(toks, k);
      final body = toks.sublist(k + 1, end > k + 1 ? end - 1 : k + 1);
      final refs = _tableRefs(body, allowed: {...allowedViews, ...cte});
      if (refs.contains(t.text)) return t.text;
    }
    return null;
  }

  /// Index just past the balanced ')' that matches the '(' at [open].
  static int _skipParens(List<_Tok> toks, int open) {
    var depth = 0;
    for (var i = open; i < toks.length; i++) {
      if (toks[i].ident) continue;
      if (toks[i].text == '(') depth++;
      if (toks[i].text == ')') {
        depth--;
        if (depth == 0) return i + 1;
      }
    }
    return toks.length;
  }

  /// Every table position in the statement, validated against [allowed].
  /// Walks the FULL table-reference list after each FROM/JOIN — including the
  /// comma-separated members of an implicit cross-join.
  static List<String> _tableRefs(List<_Tok> toks, {required Set<String> allowed}) {
    final refs = <String>[];
    // Commas that start another table after a join's ON/USING constraint
    // (`a JOIN b ON 1, x`) — validated like a FROM when the walk reaches them.
    final commaStarts = <int>{};
    for (var i = 0; i < toks.length; i++) {
      final t = toks[i];
      if (!commaStarts.contains(i) &&
          (!t.ident || (t.text != 'from' && t.text != 'join'))) {
        continue;
      }
      var j = i + 1;
      while (true) {
        if (j >= toks.length) {
          throw SqlGuardError('Malformed FROM clause.');
        }
        final n = toks[j];
        if (!n.ident) {
          if (n.text == '(') {
            throw SqlGuardError(
                'Subqueries in FROM are not allowed — query a view directly.');
          }
          throw SqlGuardError('Expected a view name after FROM/JOIN.');
        }
        final name = n.text;
        j++;
        // Schema-qualified (main.x / temp.x) or a table-valued function.
        if (j < toks.length && !toks[j].ident && toks[j].text == '.') {
          throw SqlGuardError('Schema-qualified names are not allowed: $name');
        }
        if (j < toks.length && !toks[j].ident && toks[j].text == '(') {
          throw SqlGuardError('Functions are not allowed in FROM: $name');
        }
        if (!allowed.contains(name)) {
          throw SqlGuardError(
              'Table "$name" is not queryable. Allowed views: '
              '${allowedViews.join(', ')}.');
        }
        refs.add(name);
        // Optional alias: `AS x` or a bare `x`.
        if (j < toks.length && toks[j].ident && toks[j].text == 'as') {
          j++;
          if (j >= toks.length || !toks[j].ident) {
            throw SqlGuardError('Malformed alias after "$name".');
          }
          j++;
        } else if (j < toks.length &&
            toks[j].ident &&
            !_clauseKeywords.contains(toks[j].text) &&
            !(toks[j].text == 'indexed' && _isWord(toks, j + 1, 'by'))) {
          j++;
        }
        // `INDEXED BY idx` / `NOT INDEXED` may sit before the next comma.
        if (_isWord(toks, j, 'indexed') && _isWord(toks, j + 1, 'by')) {
          j += 3;
        } else if (_isWord(toks, j, 'not') && _isWord(toks, j + 1, 'indexed')) {
          j += 2;
        }
        // Another member of the same (comma-separated) table list?
        if (j < toks.length && !toks[j].ident && toks[j].text == ',') {
          j++;
          continue;
        }
        break;
      }
      if (j < toks.length &&
          toks[j].ident &&
          (toks[j].text == 'on' || toks[j].text == 'using')) {
        // A depth-0 comma before the FROM clause ends is another table. And
        // since a bare word can pass for a keyword (or the reverse), any
        // allowed name after ON that isn't half of `a.b` counts as a table
        // ref no matter where the clause seems to end: that keeps a CTE's
        // own name after ON visible to the self-reference check. A column
        // that shares its CTE's name and is used bare after ON trips it too.
        var depth = 0;
        var inFrom = true;
        for (var k = j + 1; k < toks.length; k++) {
          final x = toks[k];
          if (x.ident) {
            if (depth == 0 && _endsFrom(toks, k)) inFrom = false;
            if (allowed.contains(x.text) &&
                !_isSym(toks, k - 1, '.') &&
                !_isSym(toks, k + 1, '.')) {
              refs.add(x.text);
            }
            continue;
          }
          if (x.text == '(') depth++;
          if (x.text == ')' && --depth < 0) break;
          if (x.text == ';') break;
          if (x.text == ',' && depth == 0 && inFrom) commaStarts.add(k);
        }
      }
      i = j - 1;
    }
    return refs;
  }

  static bool _isWord(List<_Tok> toks, int i, String w) =>
      i >= 0 && i < toks.length && toks[i].ident && toks[i].text == w;

  static bool _isSym(List<_Tok> toks, int i, String c) =>
      i >= 0 && i < toks.length && !toks[i].ident && toks[i].text == c;

  /// Whether the word at [k] ends a FROM clause. `window` only does as
  /// `window <name> as`; anywhere else SQLite reads it as a column name.
  static bool _endsFrom(List<_Tok> toks, int k) {
    if (_isSym(toks, k - 1, '.')) return false;
    final w = toks[k].text;
    if (w == 'window') {
      return k + 2 < toks.length &&
          toks[k + 1].ident &&
          _isWord(toks, k + 2, 'as');
    }
    return _fromEnd.contains(w);
  }

  // ── layer 2: structural btree gate (SQLite's own answer) ───────────────────

  /// Root pages of every btree the ALLOWED VIEWS themselves read. Computed
  /// once per read-only handle by EXPLAINing `SELECT * FROM <view>`; SQLite
  /// expands the view and reports exactly which base tables/indexes it opens.
  static Future<Set<int>> _allowedRootPages(Database db) async {
    final cached = _allowedRoots;
    if (cached != null) return cached;
    final roots = <int>{};
    for (final v in allowedViews) {
      try {
        roots.addAll(await _btreeRoots(db, 'SELECT * FROM $v'));
      } catch (_) {/* a view that can't compile contributes nothing */}
    }
    // Indexes on an allowed base table are allowed too (the planner may pick
    // one for a WHERE the plain scan above never used).
    final schema = await db.rawQuery(
        'SELECT type, name, tbl_name, rootpage FROM sqlite_master');
    final tableOfRoot = <int, String>{};
    for (final r in schema) {
      final rp = (r['rootpage'] as num?)?.toInt();
      final tbl = r['tbl_name']?.toString();
      if (rp != null && rp > 0 && tbl != null) tableOfRoot[rp] = tbl;
    }
    final allowedTables = <String>{
      for (final rp in roots)
        if (tableOfRoot[rp] != null) tableOfRoot[rp]!,
    };
    for (final e in tableOfRoot.entries) {
      if (allowedTables.contains(e.value)) roots.add(e.key);
    }
    _allowedRoots = roots;
    return roots;
  }

  /// Root pages of every btree a prepared [sql] opens, per SQLite's own
  /// bytecode. Only cursor-opening opcodes carry a root page in P2 —
  /// OpenEphemeral/SorterOpen/OpenPseudo reuse P2 for a column count and are
  /// deliberately ignored. NOTE: a recursive CTE's working table is exactly
  /// one of those ignored ephemeral btrees, so this layer can't see it at
  /// all — `RECURSIVE` is rejected at layer 1 (`_banned`) instead.
  static Future<Set<int>> _btreeRoots(Database db, String sql) async {
    const opening = {'OpenRead', 'OpenWrite', 'ReopenIdx'};
    final rows = await db.rawQuery('EXPLAIN $sql');
    final out = <int>{};
    for (final r in rows) {
      final op = r['opcode']?.toString();
      if (op == null || !opening.contains(op)) continue;
      final p2 = (r['p2'] as num?)?.toInt();
      if (p2 != null && p2 > 0) out.add(p2);
    }
    return out;
  }

  /// Fail-closed structural gate: reject unless every btree the statement
  /// opens belongs to a base table one of the allowed views is built from.
  static Future<void> _assertAllowedBtrees(Database db, String sql) async {
    final allowed = await _allowedRootPages(db);
    if (allowed.isEmpty) {
      throw SqlGuardError('Query surface unavailable.');
    }
    final Set<int> used;
    try {
      used = await _btreeRoots(db, sql);
    } catch (e) {
      throw SqlGuardError('Query could not be compiled: $e');
    }
    for (final r in used) {
      if (!allowed.contains(r)) {
        throw SqlGuardError('Query reaches storage outside the coach views. '
            'Allowed views: ${allowedViews.join(', ')}.');
      }
    }
  }

  @visibleForTesting
  static Future<Database> debugReader() => _readonly();

  /// Test seam for layer 2 on its own (layer 1 normally rejects these first).
  @visibleForTesting
  static Future<void> debugAssertAllowedBtrees(String sql) async =>
      _assertAllowedBtrees(await _readonly(), sql);

  /// Shadow v_daily / v_metric with TEMP views whose today readiness is the
  /// headline's. Unqualified names resolve to temp first, the temp schema is
  /// writable on a read-only handle, and the views read the same btrees, so
  /// neither guard layer changes. Rebuilt per query; dropped when [today] is
  /// null.
  ///
  /// [scores] false (Settings › Vitals only) shadows every view that carries a
  /// score instead: the score columns read NULL and the score rows are gone,
  /// so the model is never handed one. They stay stored either way.
  static Future<void> _serveToday(
      Database db, ({String day, num? readiness, bool pending})? today,
      {bool scores = true}) async {
    for (final v in _shadowed) {
      await db.execute('DROP VIEW IF EXISTS temp.$v');
    }
    if (!scores) return _serveNoScores(db, today);
    if (today == null) return;
    final day = today.day.replaceAll("'", "''");
    final v = today.readiness?.toString() ?? 'NULL';
    final names = [
      for (final r in await db.rawQuery('PRAGMA main.table_info(v_daily)'))
        '${r['name']}',
    ];
    // Not final yet: the stored overnight values are the partial night's, the
    // same ones Home withholds, so today's row reads them as NULL too.
    // A final night that abstained (need_baseline) is not pending: its sleep
    // and vitals are settled even with no readiness number.
    final pending = today.pending;
    final cols = [
      for (final n in names)
        n == 'readiness'
            ? "CASE WHEN date = '$day' THEN $v ELSE readiness END AS readiness"
            : pending && _overnightCols.contains(n)
                ? "CASE WHEN date = '$day' THEN NULL ELSE \"$n\" END AS \"$n\""
                : '"$n"',
    ];
    // A pinned headline whose day has no stored readiness (the live composite
    // abstained on a later derive) still has to read the same as Home.
    final added = [
      for (final n in names)
        n == 'date' ? "'$day'" : (n == 'readiness' ? v : 'NULL'),
    ];
    await db.execute(
        'CREATE TEMP VIEW v_daily AS SELECT ${cols.join(', ')} FROM main.v_daily '
        "UNION ALL SELECT ${added.join(', ')} WHERE $v IS NOT NULL AND NOT "
        "EXISTS (SELECT 1 FROM main.v_daily WHERE date = '$day')");
    await db.execute('CREATE TEMP VIEW v_metric AS SELECT date, key, '
        "CASE WHEN date = '$day' AND key = 'readiness' THEN $v "
        "${pending ? "WHEN date = '$day' AND key IN ($_overnightKeys) THEN NULL " : ''}"
        'ELSE value END AS value FROM main.v_metric '
        "UNION ALL SELECT '$day', 'readiness', $v WHERE $v IS NOT NULL AND NOT "
        "EXISTS (SELECT 1 FROM main.v_metric WHERE date = '$day' "
        "AND key = 'readiness')");
    if (pending) {
      await db.execute('CREATE TEMP VIEW v_hypnogram AS SELECT * '
          "FROM main.v_hypnogram WHERE date <> '$day'");
      await db.execute('CREATE TEMP VIEW v_series AS SELECT * '
          "FROM main.v_series WHERE NOT (date = '$day' "
          'AND series IN ($_overnightSeries))');
    }
  }

  static const _overnightCols = {
    'sleep_min', 'deep_min', 'rem_min', 'light_min', 'sleep_efficiency',
    'resting_hr', 'hrv', 'sdnn', 'resp_rate', 'skin_temp_z',
    'dip_pct', 'lf_hf', 'hrv_cv', 'brv_cv', 'odi_per_hour', 'stress',
  };
  static const _overnightKeys = "'tst_min', 'deep_min', 'rem_min', "
      "'light_min', 'efficiency', 'rhr', 'rmssd', 'sdnn', 'resp_rate', "
      "'skin_temp_z', 'dip_pct', 'lf_hf', 'hrv_cv', 'brv_cv', 'odi_per_hour', "
      "'ln_rmssd', 'ln_rmssd_dev', 'readiness_z', 'sol_min', 'awakenings', "
      "'longest_sleep_min', 'unobserved_min', 'midsleep_sec', "
      "'sleep_onset_sec', 'skin_temp_adc', 'skin_temp_coverage_frac', 'prsa_dc', 'stress', 'stress_si', "
      "'spo2'";
  static const _overnightSeries =
      "'hrv_day', 'hrv_timeline', 'resp_day', 'skin_temp_day'";

  static const _shadowed = [
    'v_daily',
    'v_metric',
    'v_series',
    'v_hypnogram',
    'v_sessions',
    'v_baselines',
    'v_insights',
  ];

  /// Settings › Vitals only: the coach views with no score in them.
  /// `v_daily`/`v_sessions` keep their columns (a query naming `strain` still
  /// runs, and reads NULL); the long-form views drop the score rows. A night
  /// not final yet is held back here as it is with scores on ([_serveToday]).
  static Future<void> _serveNoScores(Database db,
      ({String day, num? readiness, bool pending})? today) async {
    final pendingDay = today != null && today.pending
        ? today.day.replaceAll("'", "''")
        : null;
    final keys = [
      for (final k in VitalsOnlyMode.scoreKeys) "'$k'",
    ].join(', ');
    Future<String> colsOf(String view) async => [
          for (final r in await db.rawQuery('PRAGMA main.table_info($view)'))
            isScoreKey('${r['name']}')
                ? 'NULL AS "${r['name']}"'
                : '"${r['name']}"',
        ].join(', ');
    final daily = [
      for (final r in await db.rawQuery('PRAGMA main.table_info(v_daily)'))
        if (isScoreKey('${r['name']}'))
          'NULL AS "${r['name']}"'
        else if (pendingDay != null && _overnightCols.contains(r['name']))
          "CASE WHEN date = '$pendingDay' THEN NULL ELSE \"${r['name']}\" END "
              'AS "${r['name']}"'
        else
          '"${r['name']}"',
    ].join(', ');
    await db.execute(
        'CREATE TEMP VIEW v_daily AS SELECT $daily FROM main.v_daily');
    await db.execute('CREATE TEMP VIEW v_sessions AS SELECT '
        '${await colsOf('v_sessions')} FROM main.v_sessions');
    final value = pendingDay == null
        ? 'value'
        : "CASE WHEN date = '$pendingDay' AND key IN ($_overnightKeys) "
            'THEN NULL ELSE value END AS value';
    await db.execute('CREATE TEMP VIEW v_metric AS SELECT date, key, $value '
        'FROM main.v_metric WHERE key NOT IN ($keys)');
    await db.execute('CREATE TEMP VIEW v_baselines AS SELECT * '
        'FROM main.v_baselines WHERE key NOT IN ($keys)');
    await db.execute('CREATE TEMP VIEW v_series AS SELECT * '
        "FROM main.v_series WHERE series <> 'strain_curve'"
        "${pendingDay == null ? '' : " AND NOT (date = '$pendingDay' AND series IN ($_overnightSeries))"}");
    if (pendingDay != null) {
      await db.execute('CREATE TEMP VIEW v_hypnogram AS SELECT * '
          "FROM main.v_hypnogram WHERE date <> '$pendingDay'");
    }
    // The old in-app feed's rows ("Low recovery, scored 31"): any that names
    // a score is left out.
    const text = "lower(coalesce(kind, '') || ' ' || coalesce(title, '') "
        "|| ' ' || coalesce(body, ''))";
    await db.execute('CREATE TEMP VIEW v_insights AS SELECT * '
        'FROM main.v_insights WHERE NOT ('
        "$text GLOB '*recover*' OR $text GLOB '*readiness*' OR "
        "$text GLOB '*strain*' OR $text GLOB '*stress*')");
  }

  /// Run an LLM SELECT and return compact JSON for the tool result. On a guard
  /// rejection, returns the reason (so the model fixes its query) — never throws.
  ///
  /// [today] is today's readiness as the Home headline serves it (null until
  /// the night is final, the pin when there is one). Today's row in v_daily /
  /// v_metric is otherwise whatever the last derive wrote, which mid-sync is a
  /// partial night — the 2 Home once froze on.
  ///
  /// [scores] defaults to the Settings › Vitals only switch (off = scores).
  static Future<String> runCoachSql(String llmSql,
      {int rowCap = 200,
      ({String day, num? readiness, bool pending})? today,
      bool? scores}) async {
    scores ??= !VitalsOnlyMode.instance.on;
    String sql;
    try {
      sql = guardAndPrepare(llmSql, rowCap: rowCap);
    } on SqlGuardError catch (e) {
      return jsonEncode({'error': e.reason});
    }
    // One query at a time: the TEMP views are per connection, so a second
    // turn's _serveToday could otherwise swap them out between this one's
    // setup and its query.
    final previous = _sqlTail;
    final turn = Completer<void>();
    _sqlTail = turn.future;
    await previous;
    try {
      return await _runServed(sql, rowCap, today, scores);
    } finally {
      turn.complete();
    }
  }

  static Future<void> _sqlTail = Future<void>.value();

  static Future<String> _runServed(String sql, int rowCap,
      ({String day, num? readiness, bool pending})? today, bool scores) async {
    try {
      final db = await _readonly();
      await LocalDb.refreshSessionScoreMask();
      await _serveToday(db, today, scores: scores);
      await _assertAllowedBtrees(db, sql);
      // ponytail: sqflite exposes no sqlite3_progress_handler, so a slow
      // query (e.g. a giant cross-join of allowed views) can't be cancelled
      // in-flight — the abandoned native call keeps burning CPU on sqflite's
      // worker until SQLite itself finishes, and repeated slow queries could
      // still saturate that worker. This backstop bounds the WAIT, not the
      // execution: it drops the cached handle so the app/coach isn't
      // permanently wedged behind one bad query. Upgrade path: a platform
      // channel calling sqlite3_progress_handler on the underlying
      // connection (or the `sqlite3` FFI package) for a real hard cancel.
      List<Map<String, Object?>> rows;
      try {
        rows = await db.rawQuery(sql).timeout(const Duration(seconds: 10));
      } on TimeoutException {
        // Drop the wedged handle without awaiting its close: sqflite queues
        // close() behind the still-running statement, so awaiting it would
        // put the wait right back. The next query opens a fresh handle.
        final wedged = _ro;
        _ro = null;
        unawaited(wedged?.close().catchError((_) {}));
        return jsonEncode({'error': 'Query took too long and was abandoned. '
            'Add a tighter WHERE, aggregate instead of selecting all rows, '
            'or simplify the query.'});
      }
      final shown = rows.take(rowCap).toList();
      final out = <String, dynamic>{
        'columns': shown.isEmpty ? <String>[] : shown.first.keys.toList(),
        'row_count': shown.length,
      };
      // A page AT THE CAP is the one the row count cannot expose: an injected
      // LIMIT, or a model-written LIMIT of 200 or more, returns exactly rowCap
      // rows whether or not more exist, so `rows.length > rowCap` never fires
      // on the common path. Say the page may be incomplete whenever the result
      // fills it. A genuine `LIMIT 5` cannot fill a 200-row page, so it stays
      // unmarked.
      if (rows.length > rowCap) {
        out['note'] = 'Truncated to $rowCap of ${rows.length}+ rows. Add a '
            'tighter WHERE or aggregate (AVG/MIN/MAX/COUNT) instead of selecting '
            'all rows.';
      } else if (rows.length >= rowCap) {
        out['note'] = 'Shown: $rowCap rows, the query cap. There may be more. '
            'Add a tighter WHERE or aggregate (AVG/MIN/MAX/COUNT) rather than '
            'describing this page as the whole answer.';
      }
      // NOTE BEFORE ROWS. The 16,000-character clip below cuts the tail, so a
      // note placed after `rows` would be the first thing lost on a wide page
      // — exactly the page that needs the warning.
      out['rows'] = shown;
      var s = jsonEncode(out);
      if (s.length > 16000) s = '${s.substring(0, 16000)}…(truncated)';
      return s;
    } on SqlGuardError catch (e) {
      return jsonEncode({'error': e.reason});
    } catch (e) {
      return jsonEncode({'error': 'Query failed: $e'});
    }
  }
}

class _Tok {
  final String text;
  final bool ident;
  const _Tok(this.text, this.ident);
}
