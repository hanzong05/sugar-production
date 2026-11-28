import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sugar_production/models/moduser.dart';
import 'package:sugar_production/core/constants/globals.dart' as globals;
import 'package:sugar_production/core/constants/api_constants.dart';
import 'package:flutter_background_service/flutter_background_service.dart';
import 'package:sugar_production/core/db.dart';

/// Outcome of asking the server about a user.
enum ServerUserStatus {
  /// Server answered with a well-formed user record.
  found,

  /// Server answered and the user does not exist.
  notFound,

  /// Server answered but refused, or the answer was malformed. Never grants
  /// access and never falls back to offline login.
  rejected,

  /// Server could not be reached (network error, timeout, 5xx). Offline
  /// login is considered.
  unavailable,

  /// HTTP 402: `p_flutter_sugar_production_users_get` hands a user out once
  /// (it clears `isget_sp`) and answers 402 afterwards. The server will not
  /// resend the record, so only a user it already verified on this device
  /// may log in, with the password stored from that verification.
  notReissued,
}

class ServerUserResult {
  const ServerUserResult(
    this.status, {
    this.usernameid,
    this.username,
    this.fullname,
    this.password,
  });

  final ServerUserStatus status;
  final int? usernameid;
  final String? username;
  final String? fullname;
  final String? password;
}

/// Parses the `datausersget.php` response. Anything that is not a complete,
/// well-formed record for [username] is `rejected` (fail closed).
@visibleForTesting
ServerUserResult parseUserResponse(
  int statusCode,
  String body,
  String username,
) {
  if (statusCode >= 500) {
    return const ServerUserResult(ServerUserStatus.unavailable);
  }
  if (statusCode == 402) {
    return const ServerUserResult(ServerUserStatus.notReissued);
  }
  if (statusCode != 200) {
    return const ServerUserResult(ServerUserStatus.rejected);
  }
  try {
    final decoded = jsonDecode(body);
    if (decoded is! Map) {
      return const ServerUserResult(ServerUserStatus.rejected);
    }
    final data = decoded['data'];
    if (data is! List) {
      return const ServerUserResult(ServerUserStatus.rejected);
    }
    if (data.isEmpty) {
      return const ServerUserResult(ServerUserStatus.notFound);
    }
    final row = data.first;
    if (row is! Map) {
      return const ServerUserResult(ServerUserStatus.rejected);
    }
    final id = int.tryParse('${row['usernameid']}');
    final name = row['username'];
    final password = row['password'];
    if (id == null || id <= 0) {
      return const ServerUserResult(ServerUserStatus.rejected);
    }
    if (name is! String || name != username) {
      return const ServerUserResult(ServerUserStatus.rejected);
    }
    if (password is! String || password.isEmpty) {
      return const ServerUserResult(ServerUserStatus.rejected);
    }
    return ServerUserResult(
      ServerUserStatus.found,
      usernameid: id,
      username: name,
      fullname: (row['fullname'] ?? '').toString(),
      password: password,
    );
  } catch (_) {
    return const ServerUserResult(ServerUserStatus.rejected);
  }
}

typedef UserFetcher = Future<ServerUserResult> Function(String username);

/// Local user records (SQLite in production, a fake in tests).
abstract class AuthUserStore {
  Future<Map<String, dynamic>?> getUser(String username);
  Future<void> saveUser(Map<String, dynamic> user);
}

class _DbUserStore implements AuthUserStore {
  @override
  Future<Map<String, dynamic>?> getUser(String username) =>
      DBHelper.getUserByUsername(username);

  @override
  Future<void> saveUser(Map<String, dynamic> user) async {
    await DBHelper.insertUser(user);
  }
}

class AuthService {
  static final AuthService _instance = AuthService._internal();

  factory AuthService() => _instance;

  AuthService._internal()
    : _fetchOverride = null,
      _usersOverride = null,
      _backgroundOverride = null,
      _clock = DateTime.now;

  /// Test constructor: inject the server, local store, background-service
  /// notifier and clock.
  @visibleForTesting
  AuthService.forTesting({
    required UserFetcher fetchUser,
    required AuthUserStore users,
    required Future<void> Function(int? userId) notifyBackground,
    DateTime Function()? clock,
  }) : _fetchOverride = fetchUser,
       _usersOverride = users,
       _backgroundOverride = notifyBackground,
       _clock = clock ?? DateTime.now;

  final UserFetcher? _fetchOverride;
  final AuthUserStore? _usersOverride;
  final Future<void> Function(int? userId)? _backgroundOverride;
  final DateTime Function() _clock;

  AuthUserStore get _users => _usersOverride ?? _DbUserStore();

  User? _currentUser;
  User? get currentUser => _currentUser;
  bool get isLoggedIn => _currentUser != null;

  static const _keyUsernameId = 'session_usernameid';
  static const _keyUsername = 'session_username';
  static const _keyFullname = 'session_fullname';
  static const _keyPassword = 'session_password';
  static const _keyLastActive = 'session_last_active';

  /// Usernames whose credentials were confirmed by the server on this device.
  /// Offline login is only possible for these users. Survives logout.
  static const _keyVerifiedUsers = 'verified_users';
  static const _sessionTimeout = Duration(hours: 8);

  static const _msgInvalid = 'Invalid username or password';
  static const _msgOfflineDenied =
      'Cannot verify your credentials without a server connection. '
      'Connect to the server and log in once.';
  static const _msgNotReissued =
      'This account is not yet verified on this device. '
      'Ask the administrator to enable it for download, then log in again.';
  static const _msgUnverifiable =
      'Unable to verify your credentials. Please try again.';

  Future<String?> login(String username, String password) async {
    username = username.trim();
    if (username.isEmpty || password.isEmpty) {
      return 'Username and password are required';
    }

    try {
      final server = await (_fetchOverride ?? _fetchUserFromApi)(username);

      switch (server.status) {
        case ServerUserStatus.found:
          if (!_safeEquals(password, server.password!)) return _msgInvalid;
          await _users.saveUser({
            'usernameid': server.usernameid,
            'username': server.username,
            'fullname': server.fullname,
            'password': server.password,
          });
          await _markVerified(username);
          await _startSession(
            User(
              server.usernameid!,
              server.username!,
              server.password!,
              server.fullname ?? '',
            ),
          );
          return null;

        case ServerUserStatus.notFound:
          // User no longer exists on the server: drop offline trust.
          await _unmarkVerified(username);
          return _msgInvalid;

        case ServerUserStatus.rejected:
          return _msgUnverifiable;

        case ServerUserStatus.unavailable:
          return _offlineLogin(username, password, _msgOfflineDenied);

        case ServerUserStatus.notReissued:
          return _offlineLogin(username, password, _msgNotReissued);
      }
    } catch (_) {
      return 'Login failed. Please try again.';
    }
  }

  /// Offline login: only for a user the server already verified on this
  /// device, and only with the password stored from that verification.
  Future<String?> _offlineLogin(
    String username,
    String password,
    String deniedMessage,
  ) async {
    if (!await _isVerified(username)) return deniedMessage;

    final local = await _users.getUser(username);
    if (local == null) return deniedMessage;

    final storedPassword = local['password'];
    final id = local['usernameid'];
    final name = local['username'];
    if (storedPassword is! String ||
        storedPassword.isEmpty ||
        id is! int ||
        name is! String ||
        name != username) {
      return deniedMessage;
    }
    if (!_safeEquals(password, storedPassword)) return _msgInvalid;

    await _startSession(
      User(id, name, storedPassword, (local['fullname'] ?? '').toString()),
    );
    return null;
  }

  Future<ServerUserResult> _fetchUserFromApi(String username) async {
    try {
      final url =
          "${ApiConstants.baseUrl}/${ApiConstants.users}"
          "?username=${Uri.encodeQueryComponent(username)}";
      final response = await http
          .get(
            Uri.parse(url),
            headers: {
              HttpHeaders.authorizationHeader: globals.globalhttpauth
                  .toString(),
            },
          )
          .timeout(const Duration(seconds: 10));

      return parseUserResponse(response.statusCode, response.body, username);
    } on SocketException {
      return const ServerUserResult(ServerUserStatus.unavailable);
    } on TimeoutException {
      return const ServerUserResult(ServerUserStatus.unavailable);
    } on http.ClientException {
      return const ServerUserResult(ServerUserStatus.unavailable);
    } catch (_) {
      return const ServerUserResult(ServerUserStatus.rejected);
    }
  }

  Future<void> restoreSession() async {
    final prefs = await SharedPreferences.getInstance();
    final id = prefs.getInt(_keyUsernameId);
    if (id == null) {
      _currentUser = null;
      globals.globalusernameid = null;
      return;
    }

    // A session without a timestamp cannot be proven fresh: treat as expired.
    final lastActiveMs = prefs.getInt(_keyLastActive);
    final username = prefs.getString(_keyUsername) ?? '';
    final expired =
        lastActiveMs == null ||
        _clock().difference(DateTime.fromMillisecondsSinceEpoch(lastActiveMs)) >
            _sessionTimeout;
    if (expired || username.isEmpty) {
      await logout();
      return;
    }

    _currentUser = User(
      id,
      username,
      prefs.getString(_keyPassword) ?? '',
      prefs.getString(_keyFullname) ?? '',
    );

    globals.globalusernameid = id;
  }

  Future<void> updateLastActive() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_keyLastActive, _clock().millisecondsSinceEpoch);
  }

  Future<void> _startSession(User user) async {
    _currentUser = user;
    await _saveSession(user);
    await _notifyBackgroundService(user.usernameid);
  }

  Future<void> _saveSession(User user) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_keyUsernameId, user.usernameid);
    await prefs.setString(_keyUsername, user.username);
    await prefs.setString(_keyFullname, user.fullname);
    await prefs.setString(_keyPassword, user.password);
    await prefs.setInt(_keyLastActive, _clock().millisecondsSinceEpoch);

    globals.globalusernameid = user.usernameid;
  }

  Future<void> _notifyBackgroundService(int? userid) async {
    final override = _backgroundOverride;
    if (override != null) return override(userid);

    try {
      final service = FlutterBackgroundService();
      if (!await service.isRunning()) return;
      if (userid == null) {
        service.invoke('clearUser');
      } else {
        service.invoke('setUserId', {'user_id': userid.toString()});
      }
    } catch (_) {
      // Background service unavailable: nothing to notify.
    }
  }

  Future<void> logout() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_keyUsernameId);
    await prefs.remove(_keyUsername);
    await prefs.remove(_keyFullname);
    await prefs.remove(_keyPassword);
    await prefs.remove(_keyLastActive);
    _currentUser = null;
    globals.globalusernameid = null;
    await _notifyBackgroundService(null);
  }

  Future<bool> _isVerified(String username) async {
    final prefs = await SharedPreferences.getInstance();
    return (prefs.getStringList(_keyVerifiedUsers) ?? const []).contains(
      username,
    );
  }

  Future<void> _markVerified(String username) async {
    final prefs = await SharedPreferences.getInstance();
    final list = {...(prefs.getStringList(_keyVerifiedUsers) ?? const [])};
    if (list.add(username)) {
      await prefs.setStringList(_keyVerifiedUsers, list.toList());
    }
  }

  Future<void> _unmarkVerified(String username) async {
    final prefs = await SharedPreferences.getInstance();
    final list = {...(prefs.getStringList(_keyVerifiedUsers) ?? const [])};
    if (list.remove(username)) {
      await prefs.setStringList(_keyVerifiedUsers, list.toList());
    }
  }

  /// Compares without returning early on the first differing character.
  bool _safeEquals(String a, String b) {
    var diff = a.length ^ b.length;
    final n = a.length < b.length ? a.length : b.length;
    for (var i = 0; i < n; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }

  /// Refreshes the local copy of a user from the server. Does not log in and
  /// does not mark the user as verified.
  Future<String?> syncUserOnly(String username) async {
    try {
      final server = await (_fetchOverride ?? _fetchUserFromApi)(username);
      if (server.status != ServerUserStatus.found) {
        return 'Failed to sync user from server';
      }

      await _users.saveUser({
        'usernameid': server.usernameid,
        'username': server.username,
        'fullname': server.fullname,
        'password': server.password,
      });

      return null;
    } catch (_) {
      return 'User sync failed';
    }
  }
}
