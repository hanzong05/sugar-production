import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart' show Sqflite;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:sugar_production/core/db.dart';
import 'package:sugar_production/core/services/data.dart';
import 'package:sugar_production/core/services/sync_download.dart';

/// Representative update-endpoint body. Shape is inferred from the field
/// names the app reads (the real server is not in this repo); ids/numbers are
/// deliberately mixed ints and strings.
Map<String, dynamic> body({
  Object? cpr,
  Object? lp,
  Object? permission,
}) => {
  'planters': [
    {'plid': 5, 'plcode': 'P5', 'plname': 'Planter Five', 'traflag': 'S'},
    {'plid': '6', 'plcode': 'P6', 'plname': null, 'traflag': 'S'},
  ],
  'plantersource': [
    {'plid': '7', 'plcode': 'S7', 'plname': 'Src', 'traflag': 'S'},
  ],
  'lotcodes': [
    {'id': 1, 'description': 'LOT-1', 'pl_id': '5', 'traflag': 'S'},
  ],
  'sprequest': [
    {
      'request_id': '100',
      'request_no': 12,
      'request_date': '2026-01-01',
      'pl_code': 'P5',
      'pl_name': 'Planter Five',
      'location': 'North',
      'area': 2.5,
      'qty': '1000.00',
      'remaining_qty': 400,
      'delivered_qty': '600',
      'plid': 5,
      'forcpr': '1',
      'traflag': 'S',
    },
  ],
  'coordinator': [
    {'frid': 3, 'frcode': 'F3', 'frname': 'Coord', 'traflag': 'S'},
  ],
  'cutters': [
    {'id': '2', 'description': 'Cutter', 'traflag': 'S'},
  ],
  'cuttingmode': [
    {'id': 1, 'description': 'Manual', 'traflag': 'S'},
  ],
  'variety': [
    {'id': 4, 'description': 'V4', 'traflag': 'S'},
  ],
  'locationsource': [
    {'loid': '8', 'locode': 'L8', 'location': 'Loc', 'traflag': 'S'},
  ],
  'permission': permission ??
      [
        {'module_id': 1, 'hasaccess': '1', 'traflag': 'U'},
        {'module_id': '2', 'hasaccess': 0, 'traflag': 'U'},
      ],
  'cpr': cpr ??
      [
        {
          'id': 900,
          'cprrefno': 'REF-900',
          'cprrequest_id': '100',
          'cprlosource': 8,
          'cprplsource': '7',
          'cprvariety_id': 4,
          'cprcutter_id': '2',
          'cprqty': '50',
          'cprtrndate': '2026-01-02 08:00:00',
          'cprreceivedby': 'Juan',
          'cprseries': 1,
          'cprpl_id': 5,
          'cprprintcount': 0,
          'cprusername_id': 9,
          'cprrequested_fr_id': 3,
          'hauling_paid': '1.0',
          'hauling_amount': '150.50',
          'cuttingmode': 1,
          'cuttingdate': '2026-01-01',
          'source_lot_code': 'LOT-1',
        },
      ],
  'splotpictures': lp ??
      [
        {
          'id': '50',
          'request_id': 100,
          'picture1': 'a.jpg',
          'datepict1': '2026-01-01',
          'picture2': '',
          'datepict2': null,
          'traflag1': 'S',
          'traflag2': 'E',
        },
      ],
};

UpdatePayload parse(Object? json, {int status = 200}) => parseUpdateResponse(
  statusCode: status,
  contentType: 'application/json',
  body: json is String ? json : jsonEncode(json),
);

void expectFail(void Function() f, DownloadStage stage) {
  try {
    f();
    fail('expected SyncDownloadException($stage)');
  } on SyncDownloadException catch (e) {
    expect(e.stage, stage, reason: e.message);
  }
}

void main() {
  group('parseUpdateResponse', () {
    test('accepts ints and numeric strings for ids and numbers', () {
      final p = parse(body());
      expect(p.sections['planters']!.ids, ['5', '6']);
      expect(p.sections['sprequest']!.rows.single['qty'], 1000);
      expect(p.sections['cpr']!.rows.single['cpr_id'], 900);
      expect(p.sections['cpr']!.rows.single['hauling_amount'], 150);
      expect(p.sections['cpr']!.rows.single['traflag'], 'S');
      expect(p.summary.statusCode, 200);
      expect(p.summary.counts['cpr'], 1);
      expect(p.summary.keys, contains('sprequest'));
    });

    test('null and empty sections are fine', () {
      final j = body()..['cpr'] = null;
      j['splotpictures'] = [];
      j.remove('permission');
      final p = parse(j);
      expect(p.sections.containsKey('cpr'), isFalse);
      expect(p.sections['splotpictures']!.rows, isEmpty);
      expect(p.sections.containsKey('permission'), isFalse);
    });

    test('summary has no row values', () {
      final s = parse(body()).summary.toString();
      expect(s, isNot(contains('REF-900')));
      expect(s, isNot(contains('Juan')));
    });

    test('old wrong key names are explicit errors, not id 0', () {
      expectFail(
        () => parse(body()..['coordinator'] = [{'fr_id': 3, 'fr_code': 'x'}]),
        DownloadStage.parse,
      );
      expectFail(
        () => parse(body(permission: [{'moduleid': 1, 'hasaccess': 1}])),
        DownloadStage.parse,
      );
    });

    test('non-200 is an http failure', () {
      expectFail(() => parse('boom', status: 500), DownloadStage.http);
      expectFail(() => parse('', status: 401), DownloadStage.http);
    });

    test('malformed JSON / html / wrong top-level is a parse failure', () {
      expectFail(() => parse('{not json'), DownloadStage.parse);
      expectFail(() => parse('<html>login</html>'), DownloadStage.parse);
      expectFail(() => parse('[1,2]'), DownloadStage.parse);
    });

    test('unexpected shape is explicit error', () {
      expectFail(() => parse({'hello': 'world'}), DownloadStage.parse);
      expectFail(() => parse({'status': 'error', ...body()}), DownloadStage.parse);
      expectFail(() => parse(body()..['planters'] = {'a': 1}), DownloadStage.parse);
      expectFail(() => parse(body()..['planters'] = ['x']), DownloadStage.parse);
    });

    test('missing / non-numeric required fields never become id 0', () {
      expectFail(
        () => parse(body(cpr: [{'cprrefno': 'R', 'cprrequest_id': 1}])),
        DownloadStage.parse,
      );
      expectFail(
        () => parse(body(cpr: [{'id': 'abc', 'cprrefno': 'R', 'cprrequest_id': 1}])),
        DownloadStage.parse,
      );
      expectFail(
        () => parse(body(cpr: [{'id': 1, 'cprrefno': '', 'cprrequest_id': 1}])),
        DownloadStage.parse,
      );
      expectFail(
        () => parse(body(lp: [{'request_id': 1}])),
        DownloadStage.parse,
      );
    });
  });

  group('applyUpdatePayload (sqlite)', () {
    late Database db;
    late Directory dir;

    setUpAll(() {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
    });

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('sync_dl_test');
      await databaseFactory.setDatabasesPath(dir.path);
      db = await DBHelper.initDb();
    });

    tearDown(() async {
      await db.close();
      await dir.delete(recursive: true);
    });

    Future<int> count(String t) async =>
        Sqflite.firstIntValue(await db.rawQuery('SELECT COUNT(*) FROM $t'))!;

    test('persists every section and verifies ids', () async {
      final r = await applyUpdatePayload(db, parse(body()));
      expect(await count(planterTable), 2);
      expect(await count(srcplanterTable), 1);
      expect(await count(lotcodeTable), 1);
      expect(await count(requestTable), 1);
      expect(await count(frTable), 1);
      expect(await count(cuttertable), 1);
      expect(await count(cuttingmodetable), 1);
      expect(await count(varietytable), 1);
      expect(await count(locationtable), 1);
      expect(await count(userpermissionstable), 2);
      expect(await count(cprtable), 1);
      expect(await count(lotPicturesTable), 1);
      expect(r.saved['cpr'], 1);
      expect(r.cprImages, [(900, 'REF-900')]);
      expect(r.summary, contains('planters=2'));
      final cpr = (await db.query(cprtable)).single;
      expect(cpr['cpr_refno'], 'REF-900');
      expect(cpr['traflag'], 'S');
    });

    test('permissions are replaced, not duplicated, on repeat sync', () async {
      await applyUpdatePayload(db, parse(body()));
      await applyUpdatePayload(db, parse(body()));
      expect(await count(userpermissionstable), 2);
    });

    test('permissions are a delta: unmentioned modules are kept', () async {
      await applyUpdatePayload(db, parse(body()));
      await applyUpdatePayload(
        db,
        parse(body(permission: [
          {'module_id': 2, 'hasaccess': 1, 'traflag': 'U'},
        ])),
      );
      final rows = await db.query(userpermissionstable, orderBy: 'module_id');
      expect(rows.map((r) => r['module_id']), [1, 2]);
      expect(rows.map((r) => r['has_access']), [1, 1]);
      await applyUpdatePayload(db, parse(body(permission: [])));
      expect(await count(userpermissionstable), 2);
    });

    test('pending local CPR and lot pictures stay unchanged', () async {
      // Local pending CPR (A) with same id, pending CPR (U) with same refno
      // as an incoming row, and a pending lot picture for request 100.
      await db.insert(cprtable, {
        'cpr_id': 900,
        'cpr_refno': 'LOCAL-A',
        'request_id': 100,
        'traflag': 'A',
        'cuttingdate': '',
        'lot_code': 'LOCAL',
        'qty': 1,
      });
      await db.insert(cprtable, {
        'cpr_id': 901,
        'cpr_refno': 'REF-902',
        'request_id': 100,
        'traflag': 'U',
        'cuttingdate': '',
        'lot_code': 'LOCAL',
        'qty': 2,
      });
      await db.insert(lotPicturesTable, {
        'id': 77,
        'request_id': '100',
        'lp_traflag': 'A',
        'ap_traflag': 'E',
      });

      final incoming = body(
        cpr: [
          {'id': 900, 'cprrefno': 'REF-900', 'cprrequest_id': 100},
          {'id': 902, 'cprrefno': 'REF-902', 'cprrequest_id': 100},
          {'id': 903, 'cprrefno': 'REF-903', 'cprrequest_id': 100},
        ],
      ); // default lp is request 100 -> must be skipped (pending)
      final r = await applyUpdatePayload(db, parse(incoming));

      expect(r.skippedPending['cpr'], 2);
      expect(r.skippedPending['splotpictures'], 1);
      final a = (await db.query(cprtable, where: 'cpr_id = 900')).single;
      expect(a['cpr_refno'], 'LOCAL-A');
      expect(a['traflag'], 'A');
      final u = (await db.query(cprtable, where: 'cpr_id = 901')).single;
      expect(u['cpr_refno'], 'REF-902');
      expect(u['traflag'], 'U');
      expect(await db.query(cprtable, where: 'cpr_id = 902'), isEmpty);
      expect(await db.query(cprtable, where: 'cpr_id = 903'), hasLength(1));
      final lp = (await db.query(lotPicturesTable)).single;
      expect(lp['id'], 77);
      expect(lp['lp_traflag'], 'A');
    });

    test('database failure is a save-stage failure, nothing half-written', () async {
      await db.execute('DROP TABLE $cprtable');
      expectLater(
        () => applyUpdatePayload(db, parse(body())),
        throwsA(
          isA<SyncDownloadException>().having(
            (e) => e.stage,
            'stage',
            DownloadStage.save,
          ),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 200));
      // Same transaction: planters must have been rolled back too.
      expect(await count(planterTable), 0);
    });

    test('UI refresh: listener reloading from sqlite sees committed rows', () async {
      var seenCpr = -1;
      void listener() => db.query(cprtable).then((r) => seenCpr = r.length);
      DataNotifier.instance.addListener(listener);
      addTearDown(() => DataNotifier.instance.removeListener(listener));

      await applyUpdatePayload(db, parse(body()));
      DataNotifier.instance.notify(); // caller notifies after commit
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(seenCpr, 1);
    });
  });
}
