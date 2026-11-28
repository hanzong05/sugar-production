import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sugar_production/core/constants/globals.dart' as globals;
import 'package:sugar_production/core/services/auth_service.dart';

class FakeUserStore implements AuthUserStore {
  final Map<String, Map<String, dynamic>> rows = {};

  @override
  Future<Map<String, dynamic>?> getUser(String username) async =>
      rows[username];

  @override
  Future<void> saveUser(Map<String, dynamic> user) async {
    rows[user['username'] as String] = Map.of(user);
  }
}

ServerUserResult serverUser(String username, String password, {int id = 7}) =>
    ServerUserResult(
      ServerUserStatus.found,
      usernameid: id,
      username: username,
      fullname: 'Test User',
      password: password,
    );

const notFound = ServerUserResult(ServerUserStatus.notFound);
const rejected = ServerUserResult(ServerUserStatus.rejected);
const unavailable = ServerUserResult(ServerUserStatus.unavailable);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeUserStore store;
  late List<int?> bgCalls;
  late DateTime now;
  late ServerUserResult Function(String) serverAnswer;
  late AuthService auth;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    globals.globalusernameid = null;
    store = FakeUserStore();
    bgCalls = [];
    now = DateTime(2026, 1, 1, 8);
    serverAnswer = (_) => unavailable;
    auth = AuthService.forTesting(
      fetchUser: (u) async => serverAnswer(u),
      users: store,
      notifyBackground: (id) async => bgCalls.add(id),
      clock: () => now,
    );
  });

  Future<void> loginOnlineOnce(String user, String pass) async {
    serverAnswer = (u) => serverUser(u, pass);
    expect(await auth.login(user, pass), isNull);
    await auth.logout();
    bgCalls.clear();
  }

  group('login against the server', () {
    test('correct password logs in and stores a verified local user', () async {
      serverAnswer = (u) => serverUser(u, 'secret1');
      expect(await auth.login('1001', 'secret1'), isNull);
      expect(auth.isLoggedIn, isTrue);
      expect(globals.globalusernameid, 7);
      expect(store.rows['1001'], isNotNull);
      expect(bgCalls, [7]);
    });

    test('unknown username is denied', () async {
      serverAnswer = (_) => notFound;
      expect(await auth.login('nobody', 'whatever'), isNotNull);
      expect(auth.isLoggedIn, isFalse);
      expect(store.rows, isEmpty);
    });

    test('incorrect password is denied', () async {
      serverAnswer = (u) => serverUser(u, 'secret1');
      expect(await auth.login('1001', 'wrong'), isNotNull);
      expect(auth.isLoggedIn, isFalse);
      expect(store.rows, isEmpty);
    });

    test('username used as password is denied and creates no local user',
        () async {
      // Regression: this used to be accepted and cached with password==username.
      serverAnswer = (u) => serverUser(u, 'realSecret');
      expect(await auth.login('1001', '1001'), isNotNull);
      expect(auth.isLoggedIn, isFalse);
      expect(store.rows, isEmpty);

      // Second step of the old bypass: log in again from the local cache.
      serverAnswer = (_) => unavailable;
      expect(await auth.login('1001', '1001'), isNotNull);
      expect(auth.isLoggedIn, isFalse);
    });

    test('username as password is denied when user unknown to server',
        () async {
      serverAnswer = (_) => notFound;
      expect(await auth.login('1001', '1001'), isNotNull);
      expect(auth.isLoggedIn, isFalse);
    });

    test('empty username or password is denied', () async {
      expect(await auth.login('', 'x'), isNotNull);
      expect(await auth.login('1001', ''), isNotNull);
      expect(await auth.login('   ', 'x'), isNotNull);
      expect(auth.isLoggedIn, isFalse);
    });
  });

  group('offline login', () {
    test('missing cached user while offline is denied', () async {
      serverAnswer = (_) => unavailable;
      expect(await auth.login('1001', '1001'), isNotNull);
      expect(await auth.login('1001', 'anything'), isNotNull);
      expect(auth.isLoggedIn, isFalse);
    });

    test('previously server-verified user can log in offline', () async {
      await loginOnlineOnce('1001', 'secret1');
      serverAnswer = (_) => unavailable;
      expect(await auth.login('1001', 'secret1'), isNull);
      expect(auth.isLoggedIn, isTrue);
    });

    test('offline login with wrong password is denied', () async {
      await loginOnlineOnce('1001', 'secret1');
      serverAnswer = (_) => unavailable;
      expect(await auth.login('1001', 'nope'), isNotNull);
      expect(await auth.login('1001', '1001'), isNotNull);
      expect(auth.isLoggedIn, isFalse);
    });

    test('cached user that was never server-verified is denied offline',
        () async {
      store.rows['1001'] = {
        'usernameid': 7,
        'username': '1001',
        'password': 'secret1',
        'fullname': 'Cached',
      };
      serverAnswer = (_) => unavailable;
      expect(await auth.login('1001', 'secret1'), isNotNull);
      expect(auth.isLoggedIn, isFalse);
    });

    test('verification of one user does not unlock another', () async {
      await loginOnlineOnce('1001', 'secret1');
      store.rows['1002'] = {
        'usernameid': 8,
        'username': '1002',
        'password': 'pw2',
        'fullname': 'Other',
      };
      serverAnswer = (_) => unavailable;
      expect(await auth.login('1002', 'pw2'), isNotNull);
    });

    test('user deleted on the server loses offline trust', () async {
      await loginOnlineOnce('1001', 'secret1');
      serverAnswer = (_) => notFound;
      expect(await auth.login('1001', 'secret1'), isNotNull);
      serverAnswer = (_) => unavailable;
      expect(await auth.login('1001', 'secret1'), isNotNull);
      expect(auth.isLoggedIn, isFalse);
    });
  });

  group('default seeded account', () {
    final seeded = {
      'usernameid': 821,
      'username': '9057',
      'password': '90570',
      'fullname': 'Seeded',
    };

    test('old seeded row cannot log in offline', () async {
      store.rows['9057'] = Map.of(seeded);
      serverAnswer = (_) => unavailable;
      expect(await auth.login('9057', '90570'), isNotNull);
      expect(auth.isLoggedIn, isFalse);
    });

    test('old seeded row cannot log in when server rejects it', () async {
      store.rows['9057'] = Map.of(seeded);
      serverAnswer = (_) => notFound;
      expect(await auth.login('9057', '90570'), isNotNull);
      serverAnswer = (u) => serverUser(u, 'differentRealPw', id: 821);
      expect(await auth.login('9057', '90570'), isNotNull);
      expect(auth.isLoggedIn, isFalse);
    });
  });

  group('malformed or refused server response', () {
    test('rejected response denies login', () async {
      serverAnswer = (_) => rejected;
      expect(await auth.login('1001', 'secret1'), isNotNull);
      expect(auth.isLoggedIn, isFalse);
    });

    test('rejected response never falls back to offline login', () async {
      await loginOnlineOnce('1001', 'secret1');
      serverAnswer = (_) => rejected;
      expect(await auth.login('1001', 'secret1'), isNotNull);
      expect(auth.isLoggedIn, isFalse);
    });

    // Regression: the server hands a user out once (clears isget_sp) and
    // answers 402 afterwards, which locked users out after logout.
    group('402 after the one-time download', () {
      const notReissued = ServerUserResult(ServerUserStatus.notReissued);

      test('verified user can log in again after logout', () async {
        await loginOnlineOnce('1001', 'secret1');
        await auth.logout();
        serverAnswer = (_) => notReissued;
        expect(await auth.login('1001', 'secret1'), isNull);
        expect(auth.isLoggedIn, isTrue);
      });

      test('wrong password is still refused', () async {
        await loginOnlineOnce('1001', 'secret1');
        await auth.logout();
        serverAnswer = (_) => notReissued;
        expect(await auth.login('1001', 'wrong'), isNotNull);
        expect(auth.isLoggedIn, isFalse);
      });

      test('username as password is still refused', () async {
        await loginOnlineOnce('1001', 'secret1');
        await auth.logout();
        serverAnswer = (_) => notReissued;
        expect(await auth.login('1001', '1001'), isNotNull);
        expect(auth.isLoggedIn, isFalse);
      });

      test('user never verified on this device is refused', () async {
        serverAnswer = (_) => notReissued;
        expect(await auth.login('1001', 'secret1'), isNotNull);
        expect(auth.isLoggedIn, isFalse);
      });

      test('parser maps 402 to notReissued', () {
        expect(
          parseUserResponse(402, 'Unauthorized User', '1001').status,
          ServerUserStatus.notReissued,
        );
      });
    });

    test('parser rejects malformed bodies', () {
      ServerUserStatus s(int code, String body) =>
          parseUserResponse(code, body, '1001').status;
      const bad = ServerUserStatus.rejected;

      expect(s(200, 'not json'), bad);
      expect(s(200, ''), bad);
      expect(s(200, '[]'), bad);
      expect(s(200, '{}'), bad);
      expect(s(200, '{"data": null}'), bad);
      expect(s(200, '{"data": "x"}'), bad);
      expect(s(200, '{"data": [1]}'), bad);
      expect(s(200, '{"data": [{"usernameid":"1","username":"1001"}]}'), bad);
      expect(
        s(200,
            '{"data":[{"usernameid":"1","username":"1001","password":null}]}'),
        bad,
      );
      expect(
        s(200,
            '{"data":[{"usernameid":"1","username":"1001","password":""}]}'),
        bad,
      );
      expect(
        s(200,
            '{"data":[{"usernameid":"abc","username":"1001","password":"p"}]}'),
        bad,
      );
      expect(
        s(200,
            '{"data":[{"usernameid":"0","username":"1001","password":"p"}]}'),
        bad,
      );
      // Server answered about a different user than the one requested.
      expect(
        s(200,
            '{"data":[{"usernameid":"1","username":"9999","password":"p"}]}'),
        bad,
      );
      expect(s(401, '{}'), bad);
      expect(s(403, '{}'), bad);
      expect(s(404, '{}'), bad);
    });

    test('parser classifies not-found, unavailable and valid records', () {
      expect(
        parseUserResponse(200, '{"data": []}', '1001').status,
        ServerUserStatus.notFound,
      );
      expect(
        parseUserResponse(500, 'oops', '1001').status,
        ServerUserStatus.unavailable,
      );
      expect(
        parseUserResponse(503, '', '1001').status,
        ServerUserStatus.unavailable,
      );
      final ok = parseUserResponse(
        200,
        jsonEncode({
          'data': [
            {
              'usernameid': '12',
              'username': '1001',
              'fullname': 'A B',
              'password': 'pw',
            },
          ],
        }),
        '1001',
      );
      expect(ok.status, ServerUserStatus.found);
      expect(ok.usernameid, 12);
      expect(ok.password, 'pw');
    });
  });

  group('session', () {
    test('valid session is restored', () async {
      serverAnswer = (u) => serverUser(u, 'secret1');
      await auth.login('1001', 'secret1');
      now = now.add(const Duration(hours: 7));
      await auth.restoreSession();
      expect(auth.isLoggedIn, isTrue);
    });

    test('expired session is cleared', () async {
      serverAnswer = (u) => serverUser(u, 'secret1');
      await auth.login('1001', 'secret1');
      now = now.add(const Duration(hours: 9));
      await auth.restoreSession();
      expect(auth.isLoggedIn, isFalse);
      expect(globals.globalusernameid, isNull);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getInt('session_usernameid'), isNull);
      expect(prefs.getString('session_password'), isNull);
      expect(bgCalls.last, isNull);
    });

    test('session without a timestamp is treated as expired', () async {
      SharedPreferences.setMockInitialValues({
        'session_usernameid': 7,
        'session_username': '1001',
      });
      await auth.restoreSession();
      expect(auth.isLoggedIn, isFalse);
    });

    test('stale in-memory user is cleared when no session is stored', () async {
      serverAnswer = (u) => serverUser(u, 'secret1');
      await auth.login('1001', 'secret1');
      SharedPreferences.setMockInitialValues({});
      await auth.restoreSession();
      expect(auth.isLoggedIn, isFalse);
      expect(globals.globalusernameid, isNull);
    });
  });

  group('logout', () {
    test('clears session, password copy and global user id', () async {
      serverAnswer = (u) => serverUser(u, 'secret1');
      await auth.login('1001', 'secret1');
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('session_password'), 'secret1');

      await auth.logout();

      expect(auth.isLoggedIn, isFalse);
      expect(globals.globalusernameid, isNull);
      for (final k in [
        'session_usernameid',
        'session_username',
        'session_fullname',
        'session_password',
        'session_last_active',
      ]) {
        expect(prefs.containsKey(k), isFalse, reason: k);
      }
    });

    test('tells the background service to forget the user', () async {
      serverAnswer = (u) => serverUser(u, 'secret1');
      await auth.login('1001', 'secret1');
      await auth.logout();
      expect(bgCalls, [7, null]);
    });

    test('no session after logout even if the app resumes', () async {
      serverAnswer = (u) => serverUser(u, 'secret1');
      await auth.login('1001', 'secret1');
      await auth.logout();
      await auth.restoreSession();
      expect(auth.isLoggedIn, isFalse);
      expect(globals.globalusernameid, isNull);
    });

    test('logout keeps server-verified offline trust for the user', () async {
      await loginOnlineOnce('1001', 'secret1');
      serverAnswer = (_) => unavailable;
      expect(await auth.login('1001', 'secret1'), isNull);
    });
  });
}
