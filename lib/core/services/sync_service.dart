// lib/services/sync_service.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:sqflite/sqflite.dart';
import 'package:http/http.dart' as http;
import 'package:http/http.dart' show Response;
import 'package:http/io_client.dart';
import 'package:sugar_production/models/modcoord.dart';
import 'package:sugar_production/core/constants/api_constants.dart';
import 'package:sugar_production/core/db.dart';
import 'package:sugar_production/models/modsynctoserver.dart';
import 'package:sugar_production/models/modplanter.dart';
import 'package:sugar_production/models/modsrcplanter.dart';
import 'package:sugar_production/models/modcutter.dart';
import 'package:sugar_production/models/modcpr.dart';
import 'package:sugar_production/models/modlocation.dart';
import 'package:sugar_production/models/modrequests.dart';
import 'package:sugar_production/models/modvariety.dart';
import 'package:sugar_production/models/modcutting.dart';
import 'package:sugar_production/models/modlotcode.dart';
import 'package:sugar_production/models/modlotpicture.dart';
import 'package:sugar_production/models/moduserpermissions.dart';
import 'package:sugar_production/core/constants/globals.dart' as globals;
import 'package:sugar_production/core/services/app_storage.dart';
import 'package:sugar_production/core/services/data.dart';

IOClient _makeImageClient() {
  final ioClient = HttpClient();
  ioClient.badCertificateCallback = (cert, host, port) => true;
  return IOClient(ioClient);
}

Future<void> download_cpr_Image(int imageName, String refno) async {
  const baseUrl =
      'https://cattarlac.synology.me:8182/web_images/sugar_production/cane_points/';

  final cprFiles = {
    'pic': {'server': '$imageName-pic.jpg', 'local': 'pic_$refno.jpg'},
    'sig': {'server': '$imageName-sig.jpg', 'local': 'sig_$refno.jpg'},
    'sppic': {'server': '$imageName-sppic.jpg', 'local': 'spd_$refno.jpg'},
  };

  final client = _makeImageClient();
  try {
    for (var entry in cprFiles.entries) {
      final serverFile = entry.value['server']!;
      final localFile = entry.value['local']!;
      final url = '$baseUrl$serverFile';

      try {
        final response = await client
            .get(Uri.parse(url))
            .timeout(const Duration(seconds: 30));

        if (response.statusCode != 200) {
          print('Skip $serverFile — status ${response.statusCode}');
          continue;
        }

        final file = File(AppStorage.cprImagePath(localFile));
        if (await file.exists()) await file.delete();
        await file.writeAsBytes(response.bodyBytes, flush: true);
        print('Saved $localFile');
      } catch (e) {
        print('Error downloading $serverFile: $e');
      }
    }
  } finally {
    client.close();
  }
}

Future<void> download_lp_Image(int imageName, String requestId) async {
  const baseUrl =
      'https://cattarlac.synology.me:8182/web_images/sugar_production/cane_points/';

  final lpFiles = {
    'ap': {'server': '$imageName-ap.jpg', 'local': 'ap_$requestId.jpg'},
    'lp': {'server': '$imageName-lp.jpg', 'local': 'lp_$requestId.jpg'},
  };

  final client = _makeImageClient();
  try {
    for (var entry in lpFiles.entries) {
      final serverFile = entry.value['server']!;
      final localFile = entry.value['local']!;
      final url = '$baseUrl$serverFile';

      try {
        final response = await client
            .get(Uri.parse(url))
            .timeout(const Duration(seconds: 30));

        if (response.statusCode != 200) {
          print('Skip $serverFile — status ${response.statusCode}');
          continue;
        }

        final file = File(AppStorage.lotPicturePath(localFile));
        if (await file.exists()) await file.delete();
        await file.writeAsBytes(response.bodyBytes, flush: true);
        print('Saved $localFile');
      } catch (e) {
        print('Error downloading $serverFile: $e');
      }
    }
  } finally {
    client.close();
  }
}

class SyncService {
  // Progress callback
  Function(double progress, String status)? onProgress;

  final List<String> failedCprRefs = [];

  String _friendlyError(Object e) {
    if (e is SocketException) {
      return 'Cannot connect to server. If you are far from the local server, use Internet Sync.';
    }

    if (e is TimeoutException) {
      return 'Connection timed out. Please check your internet connection and try again.';
    }

    if (e is HandshakeException) {
      return 'Secure connection failed. Please try Internet Sync.';
    }

    if (e is HttpException) {
      return 'Server connection failed. Please try again later.';
    }

    if (e is FormatException) {
      return 'Server returned invalid data. Please contact administrator.';
    }

    final msg = e.toString().toLowerCase();

    if (msg.contains('connection refused') ||
        msg.contains('failed host lookup') ||
        msg.contains('socketexception')) {
      return 'Cannot reach local server. If you are outside the office/network, use Internet Sync.';
    }

    if (msg.contains('timed out')) {
      return 'Connection timed out. Please try again.';
    }

    if (msg.contains('401') || msg.contains('unauthorized')) {
      return 'Session expired. Please login again.';
    }

    if (msg.contains('404')) {
      return 'Sync server not found. Please contact administrator.';
    }

    if (msg.contains('500')) {
      return 'Server encountered an error. Please try again later.';
    }

    return 'Sync failed. Please check your connection and try again.';
  }

  void _updateProgress(double progress, String status) {
    if (onProgress != null) {
      onProgress!(progress, status);
    }
  }

  /// Tells the server which records are not fully saved/synced.
  /// Never throws: reporting must not break the sync itself.
  Future<void> _reportUnsynced(
    String phase,
    Map<String, List<String>> unsynced,
  ) async {
    unsynced.removeWhere((_, v) => v.isEmpty);
    if (unsynced.isEmpty) return;
    print('SYNC-VERIFY unsynced ($phase): $unsynced');
    try {
      await http
          .post(
            Uri.parse('${ApiConstants.baseUrl}/${ApiConstants.syncReport}'),
            headers: {
              HttpHeaders.authorizationHeader: globals.globalhttpauth
                  .toString(),
            },
            body: {
              'usernameid': globals.globalusernameid.toString(),
              'phase': phase,
              'unsynced': jsonEncode(unsynced),
            },
          )
          .timeout(const Duration(seconds: 15));
    } catch (e) {
      print('SYNC-VERIFY report failed: $e');
    }
  }

  /// After the first (download) sync: confirm every record the server sent
  /// really exists in the local database. Returns what is missing.
  Future<Map<String, List<String>>> _verifyDownloaded(
    Database db,
    Map<String, ({String table, String idCol, List<String> ids})> expected,
  ) async {
    final missing = <String, List<String>>{};
    for (final entry in expected.entries) {
      final e = entry.value;
      if (e.ids.isEmpty) continue;
      final rows = await db.query(e.table, columns: [e.idCol]);
      final have = rows.map((r) => r[e.idCol].toString()).toSet();
      final lost = e.ids.where((id) => !have.contains(id)).toList();
      if (lost.isNotEmpty) missing[entry.key] = lost;
    }
    return missing;
  }

  /// After the update (upload) sync: anything still flagged pending locally
  /// was not fully saved on the server.
  Future<Map<String, List<String>>> _verifyUploaded(Database db) async {
    final cpr = await db.query(
      cprtable,
      columns: ['cpr_id', 'cpr_refno'],
      where: '$colcprtraflag = ? OR $colcprtraflag = ?',
      whereArgs: ['A', 'U'],
    );
    final lp = await db.query(
      lotPicturesTable,
      where: '$collptraflag = ? OR $colaptraflag = ?',
      whereArgs: ['A', 'A'],
    );
    return {
      'cpr': cpr.map((r) => (r['cpr_refno'] ?? r['cpr_id']).toString()).toList(),
      'lotpictures': lp.map((r) => 'request ${r['request_id']}').toList(),
    };
  }

  Future<void> _addImageFilePart(
    http.MultipartRequest request,
    dynamic filePath,
    String fieldName,
  ) async {
    final path = (filePath ?? '').toString();
    if (path.isEmpty) return;

    final file = File(path);
    if (!await file.exists()) return;

    request.files.add(
      await http.MultipartFile.fromPath(
        fieldName,
        path,
        filename: '$fieldName.jpg',
      ),
    );
  }

  Future<bool?> savesyncfirst(context, conntype) async {
    Planterjson planterjson = Planterjson(data: []);
    PlanterSourcejson plantersourcejson = PlanterSourcejson(data: []);
    LotCodejson lotcodejson = LotCodejson(data: []);
    Cutterjson cuttersjson = Cutterjson(data: []);
    SrcLocationjson locationsjson = SrcLocationjson(data: []);
    Varietyjson varietyjson = Varietyjson(data: []);
    Requestjson requestsjson = Requestjson(data: []);
    Coordinatorjson coordinatorjson = Coordinatorjson(data: []);
    Cprjson cprjson = Cprjson(data: []);
    CMjson cmjson = CMjson(data: []);
    PermissionsJson permissionsJson = PermissionsJson(data: []);
    int? usernameid = globals.globalusernameid;
    LotPictureJson lotpicturesjson = LotPictureJson(data: []);
    ApiConstants.conntype = conntype;
    final apiEndpoint =
        '${ApiConstants.baseUrl}/${ApiConstants.savesyncfirst}?usernameid=$usernameid';

    try {
      _updateProgress(0.05, 'Connecting to server...');

      Response response = await http
          .get(
            Uri.parse(apiEndpoint),
            headers: {
              HttpHeaders.authorizationHeader: globals.globalhttpauth
                  .toString(),
            },
          )
          .timeout(const Duration(seconds: 10));

      if (response.statusCode == 200) {
        final Map<String, dynamic> jsonData = jsonDecode(response.body);
        final db = await DBHelper.db;
        final planterjson = Planterjson.fromJson(jsonData);
        final plantersourcejson = PlanterSourcejson.fromJson(jsonData);
        final lotcodejson = LotCodejson.fromJson(jsonData);
        final requestsjson = Requestjson.fromJson(jsonData);
        final coordinatorjson = Coordinatorjson.fromJson(jsonData);
        final cuttersjson = Cutterjson.fromJson(jsonData);
        final varietyjson = Varietyjson.fromJson(jsonData);
        final locationsjson = SrcLocationjson.fromJson(jsonData);
        final cmjson = CMjson.fromJson(jsonData);
        final permissionsJson = PermissionsJson.fromJson(jsonData);
        final cprjson = Cprjson.fromJson(jsonData);
        final lotpicturesjson = LotPictureJson.fromJson(jsonData);
        // final batch = db.batch();
        await db.transaction((txn) async {
          final batch = txn.batch();

          _updateProgress(0.10, 'Processing planters...');
          // planterjson = plantersFromJson(response.body);
          for (final item in planterjson.data) {
            final plid = int.tryParse(item.plid ?? '0') ?? 0;
            final plcode = item.plcode ?? '';
            final plname = item.plname ?? '';
            final traflag = item.traflag ?? '';
            var x = Planter(plid, plcode, plname, traflag);
            // await DBHelper.insertPlanter(x.toMap());
            batch.insert(
              planterTable,
              x.toMap(),
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
          }

          _updateProgress(0.20, 'Processing planter sources...');
          // plantersourcejson = PlanterSourceFromJson(response.body);
          for (final item in plantersourcejson.data) {
            final plsourceId = int.tryParse(item.plsource_id ?? '0') ?? 0;
            final plsourceCode = item.plsource_code ?? '';
            final plsourceName = item.plsource_name ?? '';
            final traflag = item.traflag ?? '';
            var x = SourcePlanter(
              plsourceId,
              plsourceCode,
              plsourceName,
              traflag,
            );
            // await DBHelper.insertSourcePlanter(y.toMap());
            batch.insert(
              srcplanterTable,
              x.toMap(),
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
          }
          _updateProgress(0.25, 'Processing Lot Codes...');
          // lotcodejson = LotCodeFromJson(response.body);
          for (final item in lotcodejson.data) {
            final lotcodeid = int.tryParse(item.lotcodeid ?? '0') ?? 0;
            final lotcodename = item.lotcodename ?? '';
            final plantersrcId = int.tryParse(item.plantersrcId ?? '0') ?? 0;
            final traflag = item.traflag ?? '';
            var x = Lots(lotcodeid, lotcodename, plantersrcId, traflag);
            // await DBHelper.insertSourcePlanter(y.toMap());
            batch.insert(
              lotcodeTable,
              x.toMap(),
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
          }

          _updateProgress(0.30, 'Processing requests...');
          // requestsjson = RequestFromJson(response.body);
          for (final item in requestsjson.data) {
            final requestId = int.tryParse(item.request_id ?? '0') ?? 0;
            final requestNo = int.tryParse(item.request_no ?? '0') ?? 0;
            final requestDate = item.request_date ?? '';
            final plCode = item.pl_code ?? '';
            final plName = item.pl_name ?? '';
            final location = item.location ?? '';
            final area = item.area ?? '';
            final qty = (double.tryParse(item.qty ?? '0') ?? 0.0).toInt();
            final remainingQty =
                (double.tryParse(item.remaining_qty ?? '0') ?? 0.0).toInt();
            final deliveredQty =
                (double.tryParse(item.delivered_qty ?? '0') ?? 0.0).toInt();
            final plid = int.tryParse(item.plid ?? '0') ?? 0;
            final forcpr = int.tryParse(item.forcpr ?? '0') ?? 0;
            final traflag = item.traflag ?? '';
            var x = Requests(
              requestId,
              requestNo,
              requestDate,
              plCode,
              plName,
              location,
              area,
              qty,
              remainingQty,
              deliveredQty,
              plid,
              forcpr,
              traflag,
            );
            // await DBHelper.insertReq(xx.toMap());
            batch.insert(
              requestTable,
              x.toMap(),
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
          }

          _updateProgress(0.40, 'Processing coordinators...');
          // coordinatorjson = CoordinatorFromJson(response.body);
          for (final item in coordinatorjson.data) {
            final id = int.tryParse(item.fr_id ?? '0') ?? 0;
            final frCode = item.fr_code ?? '';
            final frName = item.fr_name ?? '';
            final traflag = item.traflag ?? '';
            var x = Coordinators(id, frCode, frName, traflag);
            // await DBHelper.insertCoords(yy.toMap());
            batch.insert(
              frTable,
              x.toMap(),
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
          }

          _updateProgress(0.50, 'Processing cutters...');

          for (final item in cuttersjson.data) {
            final id = int.tryParse(item.id ?? '0') ?? 0;
            final description = item.description ?? '';
            final traflag = item.traflag ?? '';

            final x = Cutters(id, description, traflag);

            batch.insert(
              cuttertable,
              x.toMap(),
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
          }

          _updateProgress(0.60, 'Processing varieties...');
          // varietyjson = VarietyFromJson(response.body);
          for (final item in varietyjson.data) {
            final id = int.tryParse(item.id ?? '0') ?? 0;
            final description = item.description ?? '';
            final traflag = item.traflag ?? '';
            var x = Variety(id, description, traflag);
            // await DBHelper.insertVariety(yy.toMap());
            batch.insert(
              varietytable,
              x.toMap(),
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
          }

          _updateProgress(0.70, 'Processing locations...');
          // locationsjson = SrcLocationFromJson(response.body);
          for (final item in locationsjson.data) {
            final id = int.tryParse(item.id ?? '0') ?? 0;
            final location = item.location ?? '';
            final code = item.code ?? '';
            final traflag = item.traflag ?? '';
            var x = Location(id, code, location, traflag);
            // await DBHelper.insertLocation(yy.toMap());
            batch.insert(
              locationtable,
              x.toMap(),
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
          }
          _updateProgress(0.85, 'Processing Cutting Mode records...');
          // cmjson = CMFromJson(response.body);
          for (final item in cmjson.data) {
            final id = int.tryParse(item.id ?? '0') ?? 0;
            String desc = item.description ?? '';
            String traflag = item.traflag ?? '';

            final x = Cutting(id, desc, traflag);
            // await DBHelper.insertCM(cm.toMap());
            batch.insert(
              cuttingmodetable,
              x.toMap(),
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
          }

          _updateProgress(0.90, 'Processing user permission...');
          // permissionsJson = PermissionsFromJson(response.body);
          for (final item in permissionsJson.data) {
            int? moduleid = int.tryParse(item.moduleid ?? '0') ?? 0;
            int? hasaccess = int.tryParse(item.hasaccess ?? '0') ?? 0;
            var x = UserPermissions(moduleid, hasaccess);
            // await DBHelper.insertUserpermission(xx.toMap());
            batch.insert(
              userpermissionstable,
              x.toMap(),
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
          }

          _updateProgress(0.95, 'Processing CPR records...');
          // cprjson = CprFromJson(response.body);
          for (final item in cprjson.data) {
            final id = int.tryParse(item.id ?? '0') ?? 0;
            final cprId = int.tryParse(item.id ?? '0') ?? 0;
            final cprRefno = item.cpr_refno ?? '';
            final requestId = int.tryParse(item.request_id ?? '0') ?? 0;
            final locationId = int.tryParse(item.location_id ?? '0') ?? 0;
            final varietyId = int.tryParse(item.variety_id ?? '0') ?? 0;
            final planterId = int.tryParse(item.planter_id ?? '0') ?? 0;
            final cutterId = int.tryParse(item.cutter_id ?? '0') ?? 0;
            final qty = int.tryParse(item.qty ?? '0') ?? 0;
            final deliveryDate = item.delivery_date ?? '';
            final deliveredById =
                int.tryParse(item.delivered_by_id ?? '0') ?? 0;
            final recievedBy = item.recieved_by ?? '';
            final series = int.tryParse(item.series ?? '0') ?? 0;
            final sourcePlanter = int.tryParse(item.source_planter ?? '0') ?? 0;
            final traflag = item.traflag ?? '';
            final printCount = int.tryParse(item.print_count ?? '0') ?? 0;
            final rcvfrId = int.tryParse(item.rcvfr_id ?? '0') ?? 0;
            final haulingPaid = (double.tryParse(item.hauling_paid ?? '0') ?? 0)
                .toInt();

            final haulingAmount =
                (double.tryParse(item.hauling_amount ?? '0') ?? 0.0).toInt();

            final cuttingmode = int.tryParse(item.cuttingmode ?? '0') ?? 0;

            final cuttingdate = item.cuttingdate ?? '';

            final cuttingPaid =
                (double.tryParse(item.cutting_paid ?? '0') ?? 0.0).toInt();

            final cuttingAmount =
                (double.tryParse(item.cutting_amount ?? '0') ?? 0.0).toInt();

            final sacksPaid = (double.tryParse(item.sacks_paid ?? '0') ?? 0.0)
                .toInt();

            final sacksAmount =
                (double.tryParse(item.sacks_amount ?? '0') ?? 0.0).toInt();

            final othersPaid = (double.tryParse(item.others_paid ?? '0') ?? 0.0)
                .toInt();

            final othersAmount =
                (double.tryParse(item.others_amount ?? '0') ?? 0.0).toInt();
            final lotCode = item.lot_code ?? '';
            // download_cpr_Image(id, cprRefno);
            var x = CPR(
              cprId,
              cprRefno,
              requestId,
              locationId,
              varietyId,
              planterId,
              cutterId,
              qty,
              deliveryDate,
              printCount,
              deliveredById,
              recievedBy,
              series,
              sourcePlanter,
              traflag,
              rcvfrId,
              haulingPaid,
              haulingAmount,
              cuttingmode,
              cuttingdate,
              cuttingPaid,
              cuttingAmount,
              sacksPaid,
              sacksAmount,
              othersPaid,
              othersAmount,
              lotCode,
            );
            // await DBHelper.insertCPR(yy.toMap());
            batch.insert(
              cprtable,
              x.toMap(),
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
          }

          _updateProgress(0.90, 'Processing Lot pics...');
          // lotpicturesjson = LotPictureFromJson(response.body);
          for (final item in lotpicturesjson.data) {
            final collpid = int.tryParse(item.collpid ?? '') ?? 0;
            final collpreqid = item.collpreqid ?? '';
            final collandprep = item.collandprep ?? '';
            final collandprepdate = item.collandprepdate ?? '';
            final collandactualdate = item.collandactualdate ?? '';
            final collandactual = item.collandactual ?? '';
            final collptraflag = item.collptraflag ?? '';
            final colaptraflag = item.colaptraflag ?? '';
            // String? collandtraflag = lotpicturesjson.data[i].collandtraflag;
            var x = LotPicture(
              collpid,
              collpreqid,
              collandprep,
              collandprepdate,
              collandactual,
              collandactualdate,
              collptraflag,
              colaptraflag,
              // collandtraflag,
            );
            // download_lp_Image(collpid, collpreqid ?? '');
            batch.insert(
              lotPicturesTable,
              x.toMap(),
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
          }
          await batch.commit(noResult: true);
        });

        _updateProgress(0.94, 'Verifying saved data...');
        final missing = await _verifyDownloaded(db, {
          'cpr': (
            table: cprtable,
            idCol: 'cpr_id',
            ids: cprjson.data.map((e) => e.id.toString()).toList(),
          ),
          'lotpictures': (
            table: lotPicturesTable,
            idCol: 'id',
            ids: lotpicturesjson.data.map((e) => e.collpid.toString()).toList(),
          ),
          'requests': (
            table: requestTable,
            idCol: 'request_id',
            ids: requestsjson.data.map((e) => e.request_id.toString()).toList(),
          ),
        });
        await _reportUnsynced('download', missing);
        if (missing.isNotEmpty) {
          failedCprRefs
            ..clear()
            ..addAll(
              missing.entries.map((e) => '${e.key}: ${e.value.join(', ')}'),
            );
        }

        final cprItems = cprjson.data;
        for (int i = 0; i < cprItems.length; i++) {
          final item = cprItems[i];
          final refno = item.cpr_refno;
          _updateProgress(
            0.95 + (i / cprItems.length) * 0.03,
            'Downloading images for CPR $refno...',
          );
          await download_cpr_Image(int.parse(item.id), refno);
        }

        final lpItems = lotpicturesjson.data;
        for (int i = 0; i < lpItems.length; i++) {
          final item = lpItems[i];
          final reqId = item.collpreqid;
          _updateProgress(
            0.98 + (i / (lpItems.isNotEmpty ? lpItems.length : 1)) * 0.01,
            'Downloading lot pictures for request $reqId...',
          );
          await download_lp_Image(int.parse(item.collpid), reqId);
        }
        _updateProgress(1.0, 'Sync completed!');
        DataNotifier.instance.notify();

        await DBHelper.updateSync(usernameid!);

        return true;
      } else if (response.statusCode == 401) {
        _updateProgress(0, 'Authentication failed');
        return false;
      } else {
        _updateProgress(0, 'Server error: ${response.statusCode}');
        return false;
      }
    } catch (e) {
      _updateProgress(0, _friendlyError(e));
      return false;
    }
  }

  Future<bool?> savesync(
    context,
    conntype,
    List<Map<String, dynamic>> cprlist,
    List<Map<String, dynamic>> lplist,
  ) async {
    ApiConstants.conntype = conntype;
    failedCprRefs.clear();
    final apiEndpoint = '${ApiConstants.baseUrl}/${ApiConstants.syncUpdate}';
    final uri = Uri.parse(apiEndpoint);
    final db = await DBHelper.db;

    // --- PRE-CHECK: FILTER UPLOADABLE RECORDS ---
    final uploadableLp = lplist
        .where(
          (row) =>
              !((row['lp_traflag'] ?? 'E') == 'S' &&
                  (row['ap_traflag'] ?? 'E') == 'S'),
        )
        .toList();

    // If nothing to upload, we can skip straight to master data or exit
    if (cprlist.isEmpty && uploadableLp.isEmpty) {
      _updateProgress(
        0.1,
        'No local records to upload. Checking for updates...',
      );
    }

    try {
      // --- PHASE 1: SYNC CPR RECORDS (Individual Uploads) ---
      for (int i = 0; i < cprlist.length; i++) {
        var row = cprlist[i];
        final cprId = (row['cpr_id'] ?? '').toString();

        _updateProgress(
          0.10 + (i / cprlist.length * 0.40),
          'Uploading CPR $cprId...',
        );

        try {
          final request = http.MultipartRequest('POST', uri);
          request.headers[HttpHeaders.authorizationHeader] = globals
              .globalhttpauth
              .toString();
          request.fields['usernameid'] = globals.globalusernameid.toString();

          // Mapping logic with null-safety
          String cleanDate = (row['delivery_date'] ?? '')
              .toString()
              .replaceFirst('T', ' ')
              .split('.')[0];
          request.fields['cprinfo'] = jsonEncode([
            {
              'id': row['cpr_id'] ?? 0,
              'ref_no': row['cpr_refno'] ?? 0,
              'request_id': row['request_id'] ?? 0,
              'lo_id_source': row['location_id'] ?? 0,
              'variety_id': row['variety_id'] ?? 0,
              'pl_id': row['planter_id'],
              'cutter_id': row['cutter_id'] ?? 0,
              'qty': row['qty'],
              'delivery_date': cleanDate,
              'fr_id': row['rcvfr_id'] ?? 0,
              'printcount': row['print_count'] ?? 0,
              'pl_id_source': row['source_planter'] ?? 0,
              'received_by': row['recieved_by'],
              'series': row['series'],
              'traflag': row['traflag'],
              'hauling_paid': row['hauling_paid'] ?? 0,
              'hauling_amount': row['hauling_amount'] ?? 0,
              'cutting_paid': row['cutting_paid'] ?? 0,
              'cutting_amount': row['cutting_amount'] ?? 0,
              'sacks_paid': row['sacks_paid'] ?? 0,
              'sacks_amount': row['sacks_amount'] ?? 0,
              'others_paid': row['others_paid'] ?? 0,
              'others_amount': row['others_amount'] ?? 0,
              'lot_code': row['lot_code'] ?? 0,
              'cuttingmode': row['cuttingmode'] ?? 0,
              'cuttingdate': (row['cuttingdate'] ?? '')
                  .toString()
                  .replaceFirst('T', ' ')
                  .split('.')[0],
            },
          ]);

          final String cprNo = (row['cpr_refno'] ?? '').toString();

          final String sigFileName = 'sig_$cprNo.jpg';
          final String picFileName = 'pic_$cprNo.jpg';
          final String spdFileName = 'spd_$cprNo.jpg';

          final String sigPath = AppStorage.cprImagePath(sigFileName);
          final String picPath = AppStorage.cprImagePath(picFileName);
          final String spdPath = AppStorage.cprImagePath(spdFileName);

          await _addImageFilePart(request, sigPath, 'sig_$cprId');
          await _addImageFilePart(request, picPath, 'pic_$cprId');
          await _addImageFilePart(request, spdPath, 'spd_$cprId');

          print('CPR payload for $cprId: ${request.fields['cprinfo']}');
          print(apiEndpoint);
          final response = await http.Response.fromStream(
            await request.send().timeout(const Duration(minutes: 2)),
          );
          print(
            'CPR response [$cprId] ${response.statusCode}: ${response.body}',
          );

          if (response.statusCode == 200) {
            await db.update(
              cprtable,
              {colcprtraflag: 'S'},
              where: 'cpr_id = ?',
              whereArgs: [row['cpr_id']],
            );
            DataNotifier.instance.notify();
          } else {
            final cprRefno = (row['cpr_refno'] ?? cprId).toString();
            failedCprRefs.add(cprRefno);
            _updateProgress(
              0.10 + (i / cprlist.length * 0.40),
              'Failed to upload CPR $cprRefno (${response.statusCode})',
            );
            print(
              'CPR upload failed [${response.statusCode}] for $cprId: ${response.body}',
            );
          }
        } catch (e) {
          // One failing CPR must not block the remaining uploads (lot pictures).
          final cprRefno = (row['cpr_refno'] ?? cprId).toString();
          failedCprRefs.add(cprRefno);
          print('CPR upload error for $cprId: $e');
        }
      }

      final List<String> failedLp = [];
      for (int i = 0; i < uploadableLp.length; i++) {
        final row = uploadableLp[i];
        final lpId = (row['id'] ?? '').toString();
        final requestid = (row['request_id'] ?? '').toString();
        _updateProgress(
          0.50 + (i / uploadableLp.length * 0.20),
          'Uploading Lot Pic for request $requestid...',
        );

        try {
          final bool lpPending = row['lp_traflag'] == 'A';
          final bool apPending = row['ap_traflag'] == 'A';

          final String lpPath = AppStorage.lotPicturePath('lp_$requestid.jpg');
          final String apPath = AppStorage.lotPicturePath('ap_$requestid.jpg');

          // Never send a pending record without its image file.
          if ((lpPending && !await File(lpPath).exists()) ||
              (apPending && !await File(apPath).exists())) {
            throw 'Image file missing for request $requestid '
                '(lp: $lpPath, ap: $apPath)';
          }

          final request = http.MultipartRequest('POST', uri);
          request.headers[HttpHeaders.authorizationHeader] = globals
              .globalhttpauth
              .toString();
          request.fields['usernameid'] = globals.globalusernameid.toString();

          String fmt(dynamic v) =>
              (v ?? '').toString().replaceFirst('T', ' ').split('.')[0];

          request.fields['splotpictures'] = jsonEncode([
            {
              'id': row['id'] ?? 0,
              'request_id': row['request_id'] ?? 0,
              'landprep_date': row['lp_traflag'] != 'E'
                  ? fmt(row['landprep_date'])
                  : '',
              'actualplanted_date': row['ap_traflag'] != 'E'
                  ? fmt(row['actualplanted_date'])
                  : '',
              'ap_traflag': apPending ? 'S' : row['ap_traflag'],
              'lp_traflag': lpPending ? 'S' : row['lp_traflag'],
            },
          ]);

          if (lpPending)
            await _addImageFilePart(request, lpPath, 'lp_$requestid');
          if (apPending)
            await _addImageFilePart(request, apPath, 'ap_$requestid');

          print('LP payload for $lpId: ${request.fields['splotpictures']}');
          final response = await http.Response.fromStream(
            await request.send().timeout(const Duration(minutes: 2)),
          );
          print('LP response [$lpId] ${response.statusCode}: ${response.body}');

          if (response.statusCode != 200) {
            throw 'Server returned status ${response.statusCode}';
          }

          // If the server answers with JSON that reports an error, don't mark synced.
          try {
            final decoded = jsonDecode(response.body);
            if (decoded is Map) {
              final st = decoded['status']?.toString().toLowerCase();
              final ok = decoded['success'];
              if (ok == false ||
                  ok?.toString() == '0' ||
                  st == 'error' ||
                  st == 'fail' ||
                  st == 'failed' ||
                  decoded['error'] != null) {
                throw 'Server rejected record: ${response.body}';
              }
            }
          } on FormatException {
            // Non-JSON body: rely on HTTP status.
          }

          // Only mark the sides that were actually uploaded.
          final updates = <String, Object?>{};
          if (lpPending) updates[collptraflag] = 'S';
          if (apPending) updates[colaptraflag] = 'S';
          await db.update(
            lotPicturesTable,
            updates,
            where: 'id = ?',
            whereArgs: [row['id']],
          );
          DataNotifier.instance.notify();
        } catch (e) {
          failedLp.add(requestid);
          failedCprRefs.add('Lot Picture (request $requestid)');
          print('LP upload failed for request $requestid: $e');
          _updateProgress(
            0.50 + (i / uploadableLp.length * 0.20),
            'Failed to upload Lot Pic for request $requestid',
          );
        }
      }

      // --- VERIFY: anything still pending locally was not saved on server ---
      _updateProgress(0.75, 'Verifying uploaded records...');
      await _reportUnsynced('upload', await _verifyUploaded(db));

      // --- PHASE 3: MASTER DATA DOWNLOAD ---
      _updateProgress(0.80, 'Downloading updated master data...');

      final finalReq = await http
          .post(
            uri,
            body: {'usernameid': globals.globalusernameid.toString()},
            headers: {
              HttpHeaders.authorizationHeader: globals.globalhttpauth
                  .toString(),
            },
          )
          .timeout(const Duration(minutes: 1));
      print(finalReq.body);

      if (finalReq.statusCode == 200) {
        final batch = db.batch();
        final Map<String, dynamic> decodedData = jsonDecode(finalReq.body);
        print(
          'SYNC-DEBUG keys=${decodedData.keys.toList()} '
          'planters=${(decodedData['planters'] as List?)?.length} '
          'sprequest=${(decodedData['sprequest'] as List?)?.length}',
        );

        _updateProgress(0.85, 'Processing Master Data...');

        // 1. Planters - Passing only the 'planters' section
        if (decodedData.containsKey('planters')) {
          for (var p in decodedData['planters']) {
            batch.insert(
              planterTable,
              Planter(
                int.tryParse(p['plid'].toString()) ?? 0,
                p['plcode'],
                p['plname'],
                p['traflag'],
              ).toMap(),
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
          }
        }

        if (decodedData.containsKey('plantersource')) {
          for (var p in decodedData['plantersource']) {
            batch.insert(
              srcplanterTable,
              SourcePlanter(
                int.tryParse(p['plid'].toString()) ?? 0,
                p['plcode'],
                p['plname'],
                p['traflag'],
              ).toMap(),
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
          }
        }

        if (decodedData.containsKey('lotcodes')) {
          for (var p in decodedData['lotcodes']) {
            batch.insert(
              lotcodeTable,
              Lots(
                int.tryParse(p['id'].toString()) ?? 0,
                p['description'],
                int.tryParse(p['pl_id'].toString()) ?? 0,
                p['traflag'],
              ).toMap(),
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
          }
        }

        // 2. Requests - Passing only the 'sprequest' section
        if (decodedData.containsKey('sprequest')) {
          for (var r in decodedData['sprequest']) {
            batch.insert(
              requestTable,
              Requests(
                int.tryParse('${r['request_id']}') ?? 0,
                int.tryParse('${r['request_no']}') ?? 0,
                (r['request_date'] ?? '').toString(),
                (r['pl_code'] ?? '').toString(),
                (r['pl_name'] ?? '').toString(),
                (r['location'] ?? '').toString(),
                (r['area'] ?? '').toString(),
                double.tryParse('${r['qty']}')?.toInt() ?? 0,
                double.tryParse('${r['remaining_qty']}')?.toInt() ?? 0,
                double.tryParse('${r['delivered_qty']}')?.toInt() ?? 0,
                int.tryParse('${r['plid']}') ?? 0,
                int.tryParse('${r['forcpr']}') ?? 0,
                (r['traflag'] ?? '').toString(),
              ).toMap(),
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
          }
        }

        // 3. Coordinators - Passing only the 'coordinator' section
        if (decodedData.containsKey('coordinator')) {
          for (var c in decodedData['coordinator']) {
            batch.insert(
              frTable,
              Coordinators(
                int.tryParse(c['fr_id'].toString()) ?? 0,
                c['fr_code'],
                c['fr_name'],
                c['traflag'],
              ).toMap(),
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
          }
        }

        // 4. Varieties - Passing only the 'variety' section
        if (decodedData.containsKey('cutters')) {
          for (var v in decodedData['cutters']) {
            batch.insert(
              cuttertable,
              Cutters(
                int.tryParse(v['id'].toString()) ?? 0,
                v['description'],
                v['traflag'],
              ).toMap(),
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
          }
        }

        if (decodedData.containsKey('cuttingmode')) {
          for (var v in decodedData['cuttingmode']) {
            batch.insert(
              cuttingmodetable,
              Cutting(
                int.tryParse(v['id'].toString()) ?? 0,
                v['description'],
                v['traflag'],
              ).toMap(),
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
          }
        }

        if (decodedData.containsKey('variety')) {
          for (var v in decodedData['variety']) {
            batch.insert(
              varietytable,
              Variety(
                int.tryParse(v['id'].toString()) ?? 0,
                v['description'],
                v['traflag'],
              ).toMap(),
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
          }
        }

        if (decodedData.containsKey('locationsource')) {
          for (var v in decodedData['locationsource']) {
            batch.insert(
              locationtable,
              Location(
                int.tryParse(v['loid'].toString()) ?? 0,
                v['locode'],
                v['location'],
                v['traflag'],
              ).toMap(),
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
          }
        }

        // 5. Permissions - Passing only the 'permission' section
        if (decodedData.containsKey('permission')) {
          for (var p in decodedData['permission']) {
            batch.insert(
              userpermissionstable,
              UserPermissions(
                int.tryParse(p['moduleid'].toString()) ?? 0,
                int.tryParse(p['hasaccess'].toString()) ?? 0,
              ).toMap(),
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
          }
        }

        await batch.commit(noResult: true);
        DataNotifier.instance.notify();
        _updateProgress(1.0, 'Sync Completed');
        return true;
      } else {
        _updateProgress(
          1.0,
          'Uploads finished, but Master Data refresh failed.',
        );
        return true;
      }
    } catch (e, st) {
      print('SYNC-DEBUG savesync error: $e\n$st');
      _updateProgress(0, _friendlyError(e));
      return false;
    }
  }

  Future<bool> savesyncupdate(context, conntype) async {
    final db = await DBHelper.db;
    final List<Map<String, dynamic>> cprlist = await db.query(
      cprtable,
      where: '$colcprtraflag = ? OR $colcprtraflag = ?',
      whereArgs: ['A', 'U'],
    );

    final List<Map<String, dynamic>> lpids = await db.query(
      lotPicturesTable,
      columns: [collpid],
    );

    final List<Map<String, dynamic>> lplist = await db.query(
      lotPicturesTable,
      where: '$collptraflag = ? OR $colaptraflag = ?',
      whereArgs: ['A', 'A'],
    );
    try {} catch (e) {
      print("Connection Error: $e");
    }
    print(conntype);
    print(context);
    return await savesync(context, conntype, cprlist, lplist) ?? false;
    // print('')
    // return true;
  }

  Future<bool> checkiffirst(context, conntype) async {
    final id = globals.globalusernameid;

    final result = await DBHelper.getisSyncedByid(id!);
    final syncedvalue = result?[issynced] as int? ?? 0;

    if (syncedvalue == 0) {
      print('1st');
      return await savesyncfirst(context, conntype) ?? false;
    } else {
      print('2nd');
      return await savesyncupdate(context, conntype);
    }
  }
}
