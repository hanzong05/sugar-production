import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite/sqflite.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:sugar_production/core/constants/globals.dart' as globals;
import 'package:sugar_production/core/db.dart';
import 'package:sugar_production/core/services/sync_download.dart';
import 'package:sugar_production/core/services/sync_service.dart';

import 'sync_download_test.dart' show body;

class Sent {
  Sent(this.phase, this.unsynced, this.user);
  final String phase;
  final Map<String, dynamic> unsynced;
  final String user;
}

void main() {
  late List<Sent> sent;
  late int reportStatus;
  late SyncService svc;
  late Database db;
  late Directory dir;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    globals.globalusernameid = 7;
    sent = [];
    reportStatus = 200;
    svc = SyncService(
      client: MockClient((req) async {
        expect(req.url.path, endsWith('datasyncreport.php'));
        expect(req.headers['Authorization'], isNotEmpty);
        sent.add(
          Sent(
            req.bodyFields['phase']!,
            jsonDecode(req.bodyFields['unsynced']!) as Map<String, dynamic>,
            req.bodyFields['usernameid']!,
          ),
        );
        return http.Response('ok', reportStatus);
      }),
    );
    dir = await Directory.systemTemp.createTemp('sync_report_test');
    await databaseFactory.setDatabasesPath(dir.path);
    db = await DBHelper.initDb();
  });

  tearDown(() async {
    await db.close();
    await dir.delete(recursive: true);
  });

  http.Response ok(Object? json) => http.Response(
    jsonEncode(json),
    200,
    headers: {'content-type': 'application/json'},
  );

  Future<void> addPendingCpr() => db.insert(cprtable, {
    'cpr_id': 5,
    'cpr_refno': 'REF-5',
    'request_id': 100,
    'traflag': 'A',
    'cuttingdate': '',
    'lot_code': 'L',
  });

  group('reportUnsynced', () {
    test('empty report is still POSTed as {}', () async {
      expect(await svc.reportUnsynced('download', {}), isTrue);
      expect(sent, hasLength(1));
      expect(sent.single.phase, 'download');
      expect(sent.single.unsynced, isEmpty);
      expect(sent.single.user, '7');
    });

    test('empty categories are stripped, others kept', () async {
      await svc.reportUnsynced('upload', {
        'cpr': ['REF-1'],
        'lotpictures': [],
      });
      expect(sent.single.unsynced, {'cpr': ['REF-1']});
    });

    test('server rejection or network error does not throw', () async {
      reportStatus = 500;
      expect(await svc.reportUnsynced('upload', {}), isFalse);
      final broken = SyncService(
        client: MockClient((_) async => throw const SocketException('x')),
      );
      expect(await broken.reportUnsynced('upload', {}), isFalse);
    });
  });

  group('upload report', () {
    test('all succeeded -> upload {} is sent', () async {
      await svc.verifyAndReportUpload(db);
      expect(sent.single.phase, 'upload');
      expect(sent.single.unsynced, isEmpty);
    });

    test('failed records stay pending, in server key format', () async {
      await addPendingCpr();
      await db.insert(lotPicturesTable, {
        'id': 9,
        'request_id': '321',
        'lp_traflag': 'A',
        'ap_traflag': 'E',
      });
      await svc.verifyAndReportUpload(db);
      expect(sent.single.unsynced, {
        'cpr': ['REF-5'], // CPR reference, not row id
        'lotpictures': ['request 321'], // PHP contract: "request <id>"
      });
    });

    test('successful retry resolves: pending report then {}', () async {
      await addPendingCpr();
      await svc.verifyAndReportUpload(db);
      await db.update(cprtable, {'traflag': 'S'}, where: 'cpr_id = 5');
      await svc.verifyAndReportUpload(db);
      expect(sent[0].unsynced, {'cpr': ['REF-5']});
      expect(sent[1].unsynced, isEmpty);
      expect(sent.map((s) => s.phase), ['upload', 'upload']);
    });
  });

  test('lot-picture retry resolves: "request <id>" then {}', () async {
    await db.insert(lotPicturesTable, {
      'id': 9,
      'request_id': '321',
      'lp_traflag': 'A',
      'ap_traflag': 'A',
    });
    await svc.verifyAndReportUpload(db);
    await db.update(
      lotPicturesTable,
      {'lp_traflag': 'S', 'ap_traflag': 'S'},
      where: 'id = 9',
    );
    await svc.verifyAndReportUpload(db);
    expect(sent[0].unsynced, {'lotpictures': ['request 321']});
    expect(sent[1].unsynced, isEmpty);
  });

  group('download report (update sync)', () {
    test('missing lot picture is reported as "request <request id>"', () async {
      await db.execute(
        'CREATE TRIGGER vanish_lp AFTER INSERT ON $lotPicturesTable BEGIN '
        'DELETE FROM $lotPicturesTable WHERE id = NEW.id; END',
      );
      await expectLater(
        svc.processDownload(db, ok(body())),
        throwsA(isA<SyncDownloadException>()),
      );
      expect(sent.single.unsynced, {'lotpictures': ['request 100']});
    });

    test('saved + verified -> one download {} report', () async {
      final r = await svc.processDownload(db, ok(body()));
      expect(r.saved['cpr'], 1);
      expect(sent, hasLength(1));
      expect(sent.single.phase, 'download');
      expect(sent.single.unsynced, isEmpty);
    });

    test('http, malformed JSON, wrong shape, bad field: no report', () async {
      for (final resp in [
        http.Response('err', 500),
        http.Response('<html>', 200),
        ok({'hello': 'x'}),
        ok(body(cpr: [
          {'cprrefno': 'R', 'cprrequest_id': 1},
        ])),
      ]) {
        await expectLater(
          svc.processDownload(db, resp),
          throwsA(isA<SyncDownloadException>()),
        );
      }
      expect(sent, isEmpty);
    });

    test('database failure: no report', () async {
      await db.execute('DROP TABLE $cprtable');
      await expectLater(
        svc.processDownload(db, ok(body())),
        throwsA(
          isA<SyncDownloadException>().having(
            (e) => e.stage,
            'stage',
            DownloadStage.save,
          ),
        ),
      );
      expect(sent, isEmpty);
    });

    test('verification failure reports what is still missing', () async {
      // Rows vanish right after insert -> not present after commit.
      await db.execute(
        'CREATE TRIGGER vanish AFTER INSERT ON $cprtable BEGIN '
        'DELETE FROM $cprtable WHERE cpr_id = NEW.cpr_id; END',
      );
      await expectLater(
        svc.processDownload(db, ok(body())),
        throwsA(isA<SyncDownloadException>()),
      );
      expect(sent, hasLength(1));
      expect(sent.single.phase, 'download');
      expect(sent.single.unsynced, {
        'cpr': ['REF-900'], // pending table keys CPRs by refno
      });
    });
  });

  test('phases stay separate: each report carries only its own data', () async {
    await addPendingCpr();
    await svc.verifyAndReportUpload(db); // upload: REF-5 still pending
    await svc.processDownload(db, ok(body())); // download: all saved -> {}
    expect(sent.map((s) => s.phase), ['upload', 'download']);
    expect(sent[0].unsynced, {'cpr': ['REF-5']});
    expect(sent[1].unsynced, isEmpty);
  });
}
