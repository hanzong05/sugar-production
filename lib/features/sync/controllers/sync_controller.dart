import 'package:flutter/material.dart';
import 'package:sugar_production/core/services/sync_service.dart';

class SyncController extends ChangeNotifier {
  final _syncService = SyncService();

  bool isSyncing = false;
  double progress = 0.0;
  String statusText = '';

  List<String> get failedCprRefs => _syncService.failedCprRefs;

  Future<bool> sync(BuildContext context, int conntype) async {
    isSyncing = true;
    progress = 0.0;
    statusText = 'Connecting...';
    notifyListeners();

    _syncService.onProgress = (p, s) {
      progress = p;
      statusText = s;
      notifyListeners();
    };

    try {
      return await _syncService.checkiffirst(context, conntype);
    } catch (e) {
      rethrow;
    } finally {
      isSyncing = false;
      _syncService.onProgress = null;
      notifyListeners();
    }
  }
}
