import 'dart:convert';

import 'package:sqflite/sqflite.dart';
import 'package:sugar_production/core/db.dart';
import 'package:sugar_production/models/modcoord.dart';
import 'package:sugar_production/models/modcpr.dart';
import 'package:sugar_production/models/modcutter.dart';
import 'package:sugar_production/models/modcutting.dart';
import 'package:sugar_production/models/modlocation.dart';
import 'package:sugar_production/models/modlotcode.dart';
import 'package:sugar_production/models/modlotpicture.dart';
import 'package:sugar_production/models/modplanter.dart';
import 'package:sugar_production/models/modrequests.dart';
import 'package:sugar_production/models/modsrcplanter.dart';
import 'package:sugar_production/models/moduserpermissions.dart';
import 'package:sugar_production/models/modvariety.dart';

/// Where the second-sync download failed. Used to tell the user (and the
/// logs) which stage broke instead of a generic "sync failed".
enum DownloadStage {
  http('Download failed'),
  parse('Download data could not be read'),
  save('Download could not be saved');

  const DownloadStage(this.label);
  final String label;
}

class SyncDownloadException implements Exception {
  SyncDownloadException(
    this.stage,
    this.message, {
    this.missing = const {},
  });
  final DownloadStage stage;
  final String message;

  /// Records still absent locally after commit, in the server's report
  /// pending-table format (cpr -> refno, requests -> request id,
  /// lotpictures -> "request <id>"). Empty when nothing identifiable is known.
  final Map<String, List<String>> missing;

  @override
  String toString() => '${stage.label}: $message';
}

/// Sections the update endpoint is expected to send, in apply order.
const downloadSections = <String>[
  'planters',
  'plantersource',
  'lotcodes',
  'sprequest',
  'coordinator',
  'cutters',
  'cuttingmode',
  'variety',
  'locationsource',
  'permission',
  'cpr',
  'splotpictures',
];

/// Safe, credential-free description of a response: status, content type,
/// top-level keys and per-section item counts. Never contains row values.
class ResponseSummary {
  ResponseSummary({
    required this.statusCode,
    required this.contentType,
    required this.keys,
    required this.counts,
  });
  final int statusCode;
  final String contentType;
  final List<String> keys;
  final Map<String, int> counts;

  @override
  String toString() =>
      'http=$statusCode type=$contentType keys=$keys counts=$counts';
}

// ---------------------------------------------------------------------------
// JSON boundary: accept int / num / numeric string, reject everything else.
// ---------------------------------------------------------------------------

SyncDownloadException _bad(String where, String why) =>
    SyncDownloadException(DownloadStage.parse, '$where: $why');

/// Required integer id. Missing, null, empty or non-numeric -> error.
int reqInt(Map m, String key, String where) {
  final v = m[key];
  if (v == null) throw _bad(where, 'missing required "$key"');
  final n = _toInt(v);
  if (n == null) throw _bad(where, 'field "$key" is not numeric');
  return n;
}

/// Optional integer. Missing/null/empty -> [def]; present but junk -> error.
int optInt(Map m, String key, String where, {int def = 0}) {
  final v = m[key];
  if (v == null || (v is String && v.trim().isEmpty)) return def;
  final n = _toInt(v);
  if (n == null) throw _bad(where, 'field "$key" is not numeric');
  return n;
}

int? _toInt(Object v) {
  if (v is int) return v;
  if (v is num) return v.toInt();
  if (v is String) {
    final s = v.trim();
    return int.tryParse(s) ?? double.tryParse(s)?.toInt();
  }
  return null;
}

/// Required non-empty string (numbers are stringified).
String reqStr(Map m, String key, String where) {
  final v = m[key];
  if (v == null) throw _bad(where, 'missing required "$key"');
  final s = _toStr(v, key, where);
  if (s.trim().isEmpty) throw _bad(where, 'required "$key" is empty');
  return s;
}

String optStr(Map m, String key, String where, {String def = ''}) {
  final v = m[key];
  if (v == null) return def;
  return _toStr(v, key, where);
}

String _toStr(Object v, String key, String where) {
  if (v is String) return v;
  if (v is num || v is bool) return v.toString();
  throw _bad(where, 'field "$key" has unexpected type ${v.runtimeType}');
}

// ---------------------------------------------------------------------------
// Parsed payload
// ---------------------------------------------------------------------------

/// One table's worth of rows, ready to insert, plus the primary-key column
/// and ids used to verify the commit.
class TableRows {
  TableRows(this.table, this.idCol);
  final String table;
  final String idCol;
  final List<Map<String, dynamic>> rows = [];
  List<String> get ids => rows.map((r) => '${r[idCol]}').toList();
}

class UpdatePayload {
  UpdatePayload(this.summary, this.sections);
  final ResponseSummary summary;

  /// Keyed by section name; only sections present (non-null) in the response.
  final Map<String, TableRows> sections;
}

/// Parses the update-endpoint body. Throws [SyncDownloadException] with stage
/// `http` (non-200) or `parse` (not JSON / wrong shape / bad field).
UpdatePayload parseUpdateResponse({
  required int statusCode,
  required String? contentType,
  required String body,
}) {
  final type = contentType ?? 'unknown';
  if (statusCode != 200) {
    throw SyncDownloadException(
      DownloadStage.http,
      statusCode == 401
          ? 'authentication rejected (HTTP 401)'
          : 'server returned HTTP $statusCode',
    );
  }

  Object? decoded;
  try {
    decoded = jsonDecode(body);
  } on FormatException {
    throw SyncDownloadException(
      DownloadStage.parse,
      'response is not JSON (content-type $type, ${body.length} bytes)',
    );
  }
  if (decoded is! Map) {
    throw _bad('response', 'top-level JSON is ${decoded.runtimeType}, not an object');
  }
  final json = Map<String, dynamic>.from(decoded);

  final st = json['status']?.toString().toLowerCase();
  if (json['error'] != null ||
      json['success'] == false ||
      st == 'error' ||
      st == 'fail' ||
      st == 'failed') {
    throw _bad('response', 'server reported an error');
  }

  final counts = <String, int>{};
  for (final s in downloadSections) {
    final v = json[s];
    if (v == null) continue;
    if (v is! List) {
      throw _bad(s, 'expected a list but got ${v.runtimeType}');
    }
    counts[s] = v.length;
  }
  final summary = ResponseSummary(
    statusCode: statusCode,
    contentType: type,
    keys: json.keys.toList(),
    counts: counts,
  );
  if (counts.isEmpty) {
    throw SyncDownloadException(
      DownloadStage.parse,
      'none of the expected sections are present ($summary)',
    );
  }

  final out = <String, TableRows>{};
  for (final s in downloadSections) {
    if (!counts.containsKey(s)) continue;
    final list = json[s] as List;
    final t = _tableFor(s);
    for (var i = 0; i < list.length; i++) {
      final item = list[i];
      if (item is! Map) throw _bad('$s[$i]', 'item is not an object');
      t.rows.add(_rowFor(s, item, '$s[$i]'));
    }
    out[s] = t;
  }
  return UpdatePayload(summary, out);
}

TableRows _tableFor(String s) => switch (s) {
  'planters' => TableRows(planterTable, 'pl_id'),
  'plantersource' => TableRows(srcplanterTable, 'plsrc_id'),
  'lotcodes' => TableRows(lotcodeTable, 'lotcode_id'),
  'sprequest' => TableRows(requestTable, 'request_id'),
  'coordinator' => TableRows(frTable, 'fr_id'),
  'cutters' => TableRows(cuttertable, 'id'),
  'cuttingmode' => TableRows(cuttingmodetable, 'id'),
  'variety' => TableRows(varietytable, 'id'),
  'locationsource' => TableRows(locationtable, 'id'),
  'permission' => TableRows(userpermissionstable, 'module_id'),
  'cpr' => TableRows(cprtable, 'cpr_id'),
  'splotpictures' => TableRows(lotPicturesTable, collpid),
  _ => throw ArgumentError(s),
};

Map<String, dynamic> _rowFor(String s, Map m, String w) {
  switch (s) {
    case 'planters':
      return Planter(
        reqInt(m, 'plid', w),
        optStr(m, 'plcode', w),
        optStr(m, 'plname', w),
        optStr(m, 'traflag', w),
      ).toMap();
    case 'plantersource':
      return SourcePlanter(
        reqInt(m, 'plid', w),
        optStr(m, 'plcode', w),
        optStr(m, 'plname', w),
        optStr(m, 'traflag', w),
      ).toMap();
    case 'lotcodes':
      return Lots(
        reqInt(m, 'id', w),
        optStr(m, 'description', w),
        optInt(m, 'pl_id', w),
        optStr(m, 'traflag', w),
      ).toMap();
    case 'sprequest':
      return Requests(
        reqInt(m, 'request_id', w),
        optInt(m, 'request_no', w),
        optStr(m, 'request_date', w),
        optStr(m, 'pl_code', w),
        optStr(m, 'pl_name', w),
        optStr(m, 'location', w),
        optStr(m, 'area', w),
        optInt(m, 'qty', w),
        optInt(m, 'remaining_qty', w),
        optInt(m, 'delivered_qty', w),
        optInt(m, 'plid', w),
        optInt(m, 'forcpr', w),
        optStr(m, 'traflag', w),
      ).toMap();
    case 'coordinator':
      return Coordinators(
        reqInt(m, 'frid', w),
        optStr(m, 'frcode', w),
        optStr(m, 'frname', w),
        optStr(m, 'traflag', w),
      ).toMap();
    case 'cutters':
      return Cutters(
        reqInt(m, 'id', w),
        optStr(m, 'description', w),
        optStr(m, 'traflag', w),
      ).toMap();
    case 'cuttingmode':
      return Cutting(
        reqInt(m, 'id', w),
        optStr(m, 'description', w),
        optStr(m, 'traflag', w),
      ).toMap();
    case 'variety':
      return Variety(
        reqInt(m, 'id', w),
        optStr(m, 'description', w),
        optStr(m, 'traflag', w),
      ).toMap();
    case 'locationsource':
      return Location(
        reqInt(m, 'loid', w),
        optStr(m, 'locode', w),
        optStr(m, 'location', w),
        optStr(m, 'traflag', w),
      ).toMap();
    case 'permission':
      return UserPermissions(
        reqInt(m, 'module_id', w),
        optInt(m, 'hasaccess', w),
      ).toMap();
    case 'cpr':
      return CPR(
        reqInt(m, 'id', w),
        reqStr(m, 'cprrefno', w),
        reqInt(m, 'cprrequest_id', w),
        optInt(m, 'cprlosource', w),
        optInt(m, 'cprvariety_id', w),
        optInt(m, 'cprpl_id', w),
        optInt(m, 'cprcutter_id', w),
        optInt(m, 'cprqty', w),
        optStr(m, 'cprtrndate', w),
        optInt(m, 'cprprintcount', w),
        optInt(m, 'cprusername_id', w),
        optStr(m, 'cprreceivedby', w),
        optInt(m, 'cprseries', w),
        optInt(m, 'cprplsource', w),
        'S', // rows coming from the server are already synced
        optInt(m, 'cprrequested_fr_id', w),
        optInt(m, 'hauling_paid', w),
        optInt(m, 'hauling_amount', w),
        optInt(m, 'cuttingmode', w),
        optStr(m, 'cuttingdate', w),
        optInt(m, 'cutting_paid', w),
        optInt(m, 'cutting_amount', w),
        optInt(m, 'sacks_paid', w),
        optInt(m, 'sacks_amount', w),
        optInt(m, 'others_paid', w),
        optInt(m, 'others_amount', w),
        optStr(m, 'source_lot_code', w),
      ).toMap();
    case 'splotpictures':
      return LotPicture(
        reqInt(m, 'id', w),
        reqStr(m, 'request_id', w),
        optStr(m, 'picture1', w),
        optStr(m, 'datepict1', w),
        optStr(m, 'picture2', w),
        optStr(m, 'datepict2', w),
        optStr(m, 'traflag1', w),
        optStr(m, 'traflag2', w),
      ).toMap();
  }
  throw ArgumentError(s);
}

// ---------------------------------------------------------------------------
// Persistence
// ---------------------------------------------------------------------------

class DownloadResult {
  DownloadResult(this.saved, this.skippedPending, this.cprImages, this.lpImages);

  /// Rows written per section (after pending rows were skipped).
  final Map<String, int> saved;

  /// Server rows skipped because a local row is still pending upload.
  final Map<String, int> skippedPending;

  /// (cpr id, refno) and (lp id, request id) for image download.
  final List<(int, String)> cprImages;
  final List<(int, String)> lpImages;

  String get summary {
    final s = saved.entries.map((e) => '${e.key}=${e.value}').join(' ');
    final k = skippedPending.entries
        .where((e) => e.value > 0)
        .map((e) => '${e.key}=${e.value}')
        .join(' ');
    return 'saved: $s${k.isEmpty ? '' : '; kept pending: $k'}';
  }
}

/// Writes every section in ONE transaction, never touching local CPR /
/// lot-picture rows still waiting to upload (traflag A/U). The pending lookup
/// runs inside the same transaction, so a row created meanwhile cannot be
/// overwritten. After commit, re-reads the DB and checks every id landed.
/// Throws [SyncDownloadException] (stage `save`) on any DB failure or mismatch.
/// Does NOT notify the UI: the caller does that after this returns.
Future<DownloadResult> applyUpdatePayload(
  Database db,
  UpdatePayload payload,
) async {
  final skipped = <String, int>{};
  final written = <String, TableRows>{};
  try {
    await db.transaction((txn) async {
      final pendingCpr = await txn.query(
        cprtable,
        columns: ['cpr_id', 'cpr_refno'],
        where: '$colcprtraflag = ? OR $colcprtraflag = ?',
        whereArgs: ['A', 'U'],
      );
      final pCprIds = pendingCpr.map((r) => '${r['cpr_id']}').toSet();
      final pCprRefs = pendingCpr.map((r) => '${r['cpr_refno']}').toSet();
      final pendingLp = await txn.query(
        lotPicturesTable,
        where: '$collptraflag = ? OR $colaptraflag = ?',
        whereArgs: ['A', 'A'],
      );
      final pLpIds = pendingLp.map((r) => '${r[collpid]}').toSet();
      final pLpReqs = pendingLp.map((r) => '${r['request_id']}').toSet();

      final batch = txn.batch();
      for (final e in payload.sections.entries) {
        final t = e.value;
        final keep = TableRows(t.table, t.idCol);
        for (final row in t.rows) {
          final isPending = switch (e.key) {
            'cpr' =>
              pCprIds.contains('${row['cpr_id']}') ||
                  pCprRefs.contains('${row['cpr_refno']}'),
            'splotpictures' =>
              pLpIds.contains('${row[collpid]}') ||
                  pLpReqs.contains('${row['request_id']}'),
            _ => false,
          };
          if (isPending) {
            skipped[e.key] = (skipped[e.key] ?? 0) + 1;
          } else {
            keep.rows.add(row);
          }
        }
        written[e.key] = keep;
        // The server sends only CHANGED permissions (queue rows), and
        // user_permissions has no unique key on module_id (id is auto), so
        // replace per module instead of piling up duplicates - and never
        // delete modules the server did not mention.
        if (e.key == 'permission') {
          for (final row in keep.rows) {
            batch.delete(
              userpermissionstable,
              where: 'module_id = ?',
              whereArgs: [row['module_id']],
            );
          }
        }
        for (final row in keep.rows) {
          batch.insert(
            t.table,
            row,
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        }
      }
      await batch.commit(noResult: true);
    });
  } catch (e) {
    throw SyncDownloadException(DownloadStage.save, 'database write failed: $e');
  }

  // Verify after commit: every id we wrote must be present.
  var lostTotal = 0;
  final report = <String, List<String>>{};
  try {
    for (final e in written.entries) {
      if (e.key == 'permission') continue; // no stable id to compare
      final t = e.value;
      if (t.rows.isEmpty) continue;
      final have = (await db.query(t.table, columns: [t.idCol]))
          .map((r) => '${r[t.idCol]}')
          .toSet();
      final lost = t.rows.where((r) => !have.contains('${r[t.idCol]}'));
      lostTotal += lost.length;
      // Keys follow the server's pending table: cpr = refno,
      // lotpictures = "request <request id>", requests = request id.
      final (key, label) = switch (e.key) {
        'cpr' => ('cpr', (Map r) => '${r['cpr_refno']}'),
        'sprequest' => ('requests', (Map r) => '${r['request_id']}'),
        'splotpictures' => (
          'lotpictures',
          (Map r) => 'request ${r['request_id']}',
        ),
        _ => ('', (Map r) => ''),
      };
      if (key.isNotEmpty && lost.isNotEmpty) {
        report[key] = lost.map(label).toList();
      }
    }
  } catch (e) {
    throw SyncDownloadException(DownloadStage.save, 'verification failed: $e');
  }
  if (lostTotal > 0) {
    throw SyncDownloadException(
      DownloadStage.save,
      'rows missing after commit ($lostTotal)',
      missing: report,
    );
  }

  return DownloadResult(
    {for (final e in written.entries) e.key: e.value.rows.length},
    skipped,
    [
      for (final r in written['cpr']?.rows ?? const <Map<String, dynamic>>[])
        (r['cpr_id'] as int, '${r['cpr_refno']}'),
    ],
    [
      for (final r
          in written['splotpictures']?.rows ?? const <Map<String, dynamic>>[])
        (r[collpid] as int, '${r['request_id']}'),
    ],
  );
}
