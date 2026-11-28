# sugar_production

Flutter mobile app (Android primary; iOS built in CI) for sugar-cane field operations: CPR (cane point receipt) delivery with photos and signatures, lot pictures per planter request, history, statistics, printing, and sync with a PHP/JSON backend. Works offline on a local SQLite DB and syncs on demand. Version in `pubspec.yaml` (2.4.0+1 at time of writing).

General engineering, security, risk, testing and Git rules live in `~/.claude/CLAUDE.md`. This file covers only this project.

## Stack (verified)
- Dart SDK ^3.9.2, Flutter stable.
- Local DB: `sqflite` (no encryption). Schema and helpers in `lib/core/db.dart`.
- HTTP: `http` (+ `IOClient`), `dio` (only `lib/core/services/dio_service.dart`, unused), `web_socket_channel`.
- Background: `flutter_background_service`, `flutter_local_notifications` (polling, not push).
- Device: `image_picker`, `sunmi_printer_plus`, `permission_handler`, `shared_preferences`, `connectivity_plus`.
- No Firebase/FCM code or dependency in `lib/` or `pubspec.lock`.

## Structure
- `lib/core/` — `constants/` (`api_constants.dart`, `globals.dart`), `services/` (`sync_service.dart`, `auth_service.dart`, `background_service.dart`, `app_storage.dart`, `data.dart`, `dio_service.dart`), `db.dart`, `navigation/`, `theme/`.
- `lib/features/<name>/{controllers,screens,widgets}` — auth, camera, cprdelivery, cprhistory, homepage, lotpictures, notifications, profile, signature, statistics, sync.
- `lib/models/` — DB row models (`mod*.dart`) and server JSON models (`modsynctoserver.dart`).
- Platform folders: `android/`, `ios/`, `web/`, `windows/`, `linux/`, `macos/` (only Android and iOS are built in CI).

## Backend and sync
- Server: PHP JSON endpoints. `ApiConstants.baseUrl` picks by `conntype`: 1 = `http://172.16.0.252/caterp/jsonapi/sugar_production` (local, plain HTTP), otherwise `https://cattarlac.com/caterp/jsonapi/sugar_production`. Endpoints: `datausersget.php`, `datasynctoserverfirst.php`, `datasynctoserverupdate.php`, `datasyncreport.php`, `announcement.php`, `datanotif.php`.
- Images downloaded from `https://cattarlac.synology.me:8182/web_images/sugar_production/cane_points/`.
- First sync (user row `is_synced == 0`): `savesyncfirst` downloads everything in one transaction. Later syncs: `savesync` uploads pending rows (traflag `A`/`U`, lot pictures `lp/ap_traflag = A`), then pulls master data.
- Server code, DB schema and server-side authorization are **not in this repo: unknown**.
- Auth: header `Authorization: <globals.globalhttpauth>` (shared constant) plus `usernameid`. Login checks locally, else fetches the user from the API.

## Commands
```
flutter pub get
flutter analyze
flutter test
flutter build apk --release      # output: build/app/outputs/flutter-apk/app-release.apk
flutter build ios --no-codesign  # macOS only
```
CI (`.github/workflows/main.yml`): `flutter analyze --no-fatal-infos --no-fatal-warnings`, `flutter test`, then iOS and Android builds. Only test today is a placeholder in `test/widget_test.dart`. No linting beyond `flutter_lints`. Deployment process: **unknown** (APK is installed manually; no store pipeline in repo).

## Project rules
- Never run `git stash`, `reset` or `clean`; this tree often holds uncommitted work. Sync files are the active work area.
- Do not add or change production/server endpoints, headers or credentials without explicit approval.
- Changes to `sync_service.dart` and `db.dart`: keep upload (traflag) semantics intact; never overwrite rows with pending traflag `A`/`U`. Add a diagnostic or test before changing sync behavior.
- Don't weaken TLS checks, add cleartext hosts, or log passwords/tokens. Use `print` sparingly and never print credentials.
- Android release must be built with `flutter build apk --release`; there is no release signing config yet (see below).
- Use `AppStorage` helpers for image paths; don't hardcode device paths.

## Known security findings (open, tracked separately)
- High: `badCertificateCallback => true` in `sync_service.dart`, `background_service.dart`, `dio_service.dart`. Both HTTPS hosts have valid Let's Encrypt certificates, so the bypass is unnecessary.
- High: shared API secret `globalhttpauth` hardcoded in `globals.dart` and shipped in the APK.
- High: release build signed with the debug key; `applicationId` is `com.example.firstapp`.
- High (open): plaintext passwords in SQLite `users` table and `SharedPreferences` (`session_password`, cleared on logout); the server returns plaintext passwords and the client compares them. Needs a backend token flow.
- Fixed (uncommitted): username-equals-password login bypass, hardcoded default user seeding, offline login without server verification, logout leaving password/background user. Login is now server-first; offline login only for users the server verified on this device (`verified_users` pref). Tests: `test/auth_service_test.dart`.
- Medium: `usesCleartextTraffic="true"` app-wide; `google-services.json` tracked and the google-services Gradle plugin still applied although no Firebase code exists.
- Low: placeholder tests only; CI analyzer warnings do not fail the build.

## Known limitations
- Second sync (`savesync`) not reliably pulling server data into the device; diagnostic summary added to its final status text, root cause not yet confirmed.
- `dio_service.dart` `createDio()` calls itself recursively and is unused.
