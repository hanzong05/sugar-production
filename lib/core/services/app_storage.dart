import 'dart:io';
import 'package:path_provider/path_provider.dart';

class AppStorage {
  static late String _base;
  static late String _downloads;

  static Future<void> init() async {
    _base = (await getApplicationDocumentsDirectory()).path;
    await Directory('$_base/CPR_IMAGES').create(recursive: true);
    await Directory('$_base/LOT_PICTURES').create(recursive: true);

    final downloadsDir = await getDownloadsDirectory();
    _downloads = downloadsDir?.path ?? _base;
    await Directory('$_downloads/CPR_BACKUPS').create(recursive: true);
    await Directory('$_downloads/LOT_PICTURES_BACKUPS').create(recursive: true);
  }

  static String get cprImagesPath => '$_base/CPR_IMAGES';
  static String get lotPicturesPath => '$_base/LOT_PICTURES';
  static String get cprBackupsPath => '$_downloads/CPR_BACKUPS';
  static String get lotPicturesBackupsPath => '$_downloads/LOT_PICTURES_BACKUPS';

  static String cprImagePath(String fileName) => '$_base/CPR_IMAGES/$fileName';
  static String lotPicturePath(String fileName) =>
      '$_base/LOT_PICTURES/$fileName';

  static String cprBackupPath(String cprRef, String fileName) =>
      '$_downloads/CPR_BACKUPS/$fileName';

  static String lotPictureBackupPath(String fileName) =>
      '$_downloads/LOT_PICTURES_BACKUPS/$fileName';

  static Future<void> ensureBackupDir(String cprRef) async {
    await Directory('$_downloads/CPR_BACKUPS').create(recursive: true);
  }

  static Future<void> ensureLotPictureBackupDir() async {
    await Directory('$_downloads/LOT_PICTURES_BACKUPS').create(recursive: true);
  }
}
