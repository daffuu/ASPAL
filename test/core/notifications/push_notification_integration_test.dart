import 'dart:io';

import 'package:aspal/app_modules.dart';
import 'package:aspal/core/contracts/contracts.dart';
import 'package:aspal/core/database/app_database.dart';
import 'package:aspal/core/database/migrations/migration_v1.dart';
import 'package:aspal/core/database/migrations/migration_v2.dart';
import 'package:aspal/core/database/migrations/migration_v4.dart';
import 'package:aspal/core/notifications/device_registration_service.dart';
import 'package:aspal/core/notifications/fake_notification_service.dart';
import 'package:aspal/core/notifications/fcm_notification_service.dart';
import 'package:aspal/core/notifications/local_notification_gateway.dart';
import 'package:aspal/core/notifications/local_notification_port_adapter.dart';
import 'package:aspal/core/notifications/local_notification_service.dart';
import 'package:aspal/core/notifications/notification_dedup_store.dart';
import 'package:aspal/core/sync/sync_orchestrator.dart';
import 'package:aspal/features/auth/auth_module.dart';
import 'package:aspal/features/timeline/timeline_module.dart';
import 'package:aspal/routes/app_routes.dart';
import 'package:aspal/routes/report_notification_router.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../support/fake_ports.dart';
import '../../support/test_fixtures.dart';

class _LaunchStubGateway implements LocalNotificationGateway {
  _LaunchStubGateway({this.launchPayload});

  String? launchPayload;
  final List<NotificationMessage> shown = [];
  int cancelAllCount = 0;

  @override
  Future<bool> initialize({
    required String defaultAndroidIcon,
    NotificationTapCallback? onNotificationTap,
  }) async => true;

  @override
  Future<void> createAndroidChannel({
    required String id,
    required String name,
    String? description,
  }) async {}

  @override
  Future<bool?> areAndroidNotificationsEnabled() async => true;

  @override
  Future<bool?> requestAndroidNotificationsPermission() async => true;

  @override
  Future<void> showNotification(NotificationMessage message) async {
    shown.add(message);
  }

  @override
  Future<void> cancel(int id) async {}

  @override
  Future<void> cancelAll() async {
    cancelAllCount++;
  }

  @override
  Future<String?> getLaunchNotificationPayload() async => launchPayload;
}

class _CapturingApiClient extends FakeApiClient {
  final List<(String method, String path, Object? body)> requests = [];

  @override
  Future<ApiResponse> request(
    String method,
    String path, {
    Map<String, String>? query,
    Object? body,
    Map<String, String>? headers,
    bool auth = true,
  }) async {
    requests.add((method, path, body));
    return super.request(
      method,
      path,
      query: query,
      body: body,
      headers: headers,
      auth: auth,
    );
  }
}

void main() {
  sqfliteFfiInit();

  late Directory tempDir;
  late String dbPath;
  late AppDatabase appDb;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    tempDir = await Directory.systemTemp.createTemp('aspal_push_test_');
    dbPath = path.join(tempDir.path, 'aspal.db');
    appDb = AppDatabase(factory: databaseFactoryFfi, filePath: dbPath);
    await appDb.database;
  });

  tearDown(() async {
    await appDb.close();
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  group('SQLite migration v5 & NotificationDedupStore', () {
    test('fresh install creates both I3-D location columns and I3-F.5 notification tables', () async {
      final db = await appDb.database;
      expect(await db.getVersion(), AppDatabase.allocatedVersionNotifV5);

      final reportCols = (await db.rawQuery('PRAGMA table_info(reports)'))
          .map((row) => row['name'])
          .toSet();
      expect(reportCols, containsAll(['photo_source', 'location_confirmed']));

      final tables = (await db.query(
        'sqlite_master',
        columns: ['name'],
        where: "type = 'table'",
      )).map((row) => row['name']).toSet();
      expect(
        tables,
        containsAll(['notification_dedup', 'device_registration_state']),
      );
    });

    test('upgrades from v3 to v5 preserving v3 data', () async {
      await appDb.close();
      final dbFile = File(dbPath);
      if (await dbFile.exists()) {
        await dbFile.delete();
      }
      final v3Db = AppDatabase(
        factory: databaseFactoryFfi,
        filePath: dbPath,
        migrations: [migrateV1, migrateV2, migrateV3],
      );
      final rawV3 = await v3Db.database;
      await rawV3.insert('account_state', {
        'user_id': TestFixtures.userAId,
        'followup_update_cursor': 'ev-001',
      });
      await rawV3.insert('reports', {
        'report_id': 'rep-v3-queued',
        'user_id': TestFixtures.userAId,
        'category': 'Lubang',
        'severity': 'Parah',
        'latitude': -0.95,
        'longitude': 100.35,
        'gps_source': 'camera',
        'sync_status': 'MENUNGGU_SINYAL',
        'created_at': '2026-12-13T01:00:00Z',
        'updated_at': '2026-12-13T01:00:00Z',
      });
      await v3Db.close();

      final upgraded = await appDb.database;
      expect(await upgraded.getVersion(), AppDatabase.allocatedVersionNotifV5);
      final accountRows = await upgraded.query(
        'account_state',
        where: 'user_id = ?',
        whereArgs: [TestFixtures.userAId],
      );
      expect(accountRows.single['followup_update_cursor'], 'ev-001');

      final reportRow = (await upgraded.query(
        'reports',
        where: 'report_id = ?',
        whereArgs: ['rep-v3-queued'],
      )).single;
      expect(reportRow['photo_source'], 'camera');
      expect(reportRow['location_confirmed'], 1);

      final dedup = NotificationDedupStore(() => appDb.database);
      expect(
        await dedup.markIfNew(
          userId: TestFixtures.userAId,
          eventId: 'ev-100',
          serverFollowupId: 'fu-100',
          source: 'fcm',
        ),
        isTrue,
      );
      // Same eventId or same serverFollowupId is rejected even across different sources.
      expect(
        await dedup.markIfNew(
          userId: TestFixtures.userAId,
          eventId: 'ev-100',
          serverFollowupId: 'fu-100',
          source: 'polling',
        ),
        isFalse,
      );
      expect(
        await dedup.markIfNew(
          userId: TestFixtures.userAId,
          eventId: 'ev-100-alias',
          serverFollowupId: 'fu-100',
          source: 'polling',
        ),
        isFalse,
      );
      // Isolated per account.
      expect(
        await dedup.markIfNew(
          userId: TestFixtures.userBId,
          eventId: 'ev-100',
          serverFollowupId: 'fu-100',
          source: 'fcm',
        ),
        isTrue,
      );

      await dedup.clearUser(TestFixtures.userAId);
      expect(
        await dedup.isSeen(userId: TestFixtures.userAId, eventId: 'ev-100'),
        isFalse,
      );
      expect(
        await dedup.isSeen(userId: TestFixtures.userBId, eventId: 'ev-100'),
        isTrue,
      );
    });

    test('upgrades from v4 (I3-D) to v5 without overwriting saved location confirmation', () async {
      await appDb.close();
      final dbFile = File(dbPath);
      if (await dbFile.exists()) {
        await dbFile.delete();
      }
      final v4LocationDb = AppDatabase(
        factory: databaseFactoryFfi,
        filePath: dbPath,
        migrations: [migrateV1, migrateV2, migrateV3, migrateV4],
      );
      final rawV4 = await v4LocationDb.database;
      await rawV4.insert('reports', {
        'report_id': 'rep-i3d-draft',
        'user_id': TestFixtures.userAId,
        'category': 'Retak',
        'severity': 'Sedang',
        'latitude': -0.94,
        'longitude': 100.36,
        'gps_source': 'exif',
        'photo_source': 'gallery',
        'location_confirmed': 1,
        'sync_status': 'DRAFT',
        'created_at': '2026-12-13T02:00:00Z',
        'updated_at': '2026-12-13T02:00:00Z',
      });
      await rawV4.insert('reports', {
        'report_id': 'rep-i3d-explicit-unconfirmed',
        'user_id': TestFixtures.userAId,
        'category': 'Lubang',
        'severity': 'Ringan',
        'latitude': -0.94,
        'longitude': 100.36,
        'gps_source': 'camera',
        'photo_source': 'camera',
        'location_confirmed': 0,
        'sync_status': 'TERKIRIM',
        'created_at': '2026-12-13T02:05:00Z',
        'updated_at': '2026-12-13T02:05:00Z',
      });
      await v4LocationDb.close();

      final upgraded = await appDb.database;
      expect(await upgraded.getVersion(), AppDatabase.allocatedVersionNotifV5);

      final draft = (await upgraded.query(
        'reports',
        where: 'report_id = ?',
        whereArgs: ['rep-i3d-draft'],
      )).single;
      expect(draft['photo_source'], 'gallery');
      expect(draft['location_confirmed'], 1);

      final explicitZero = (await upgraded.query(
        'reports',
        where: 'report_id = ?',
        whereArgs: ['rep-i3d-explicit-unconfirmed'],
      )).single;
      expect(explicitZero['location_confirmed'], 0);
    });

    test('upgrades from v4 (legacy I3-F.5) to v5 reconciling missing I3-D columns and preserving dedup/device state', () async {
      await appDb.close();
      final dbFile = File(dbPath);
      if (await dbFile.exists()) {
        await dbFile.delete();
      }

      Future<void> legacyFcmV4(Database db) async {
        await db.execute('''
          CREATE TABLE notification_dedup (
            user_id TEXT NOT NULL,
            dedup_key TEXT NOT NULL,
            server_followup_id TEXT,
            source TEXT NOT NULL,
            created_at TEXT NOT NULL,
            PRIMARY KEY (user_id, dedup_key)
          )
        ''');
        await db.execute(
          'CREATE INDEX notification_dedup_user_followup ON notification_dedup(user_id, server_followup_id)',
        );
        await db.execute('''
          CREATE TABLE device_registration_state (
            id INTEGER PRIMARY KEY CHECK(id = 1),
            last_registered_user_id TEXT,
            last_registered_fid TEXT,
            last_registered_at TEXT,
            pending_sync INTEGER NOT NULL DEFAULT 0
          )
        ''');
      }

      final v4FcmDb = AppDatabase(
        factory: databaseFactoryFfi,
        filePath: dbPath,
        migrations: [migrateV1, migrateV2, migrateV3, legacyFcmV4],
      );
      final rawFcmV4 = await v4FcmDb.database;
      await rawFcmV4.insert('notification_dedup', {
        'user_id': TestFixtures.userAId,
        'dedup_key': 'ev-existing',
        'server_followup_id': 'fu-existing',
        'source': 'fcm_background',
        'created_at': '2026-12-13T03:00:00Z',
      });
      await rawFcmV4.insert('device_registration_state', {
        'id': 1,
        'last_registered_user_id': TestFixtures.userAId,
        'last_registered_fid': 'fid-existing',
        'last_registered_at': '2026-12-13T03:00:00Z',
        'pending_sync': 0,
      });
      await rawFcmV4.insert('reports', {
        'report_id': 'rep-fcm-legacy-sent',
        'user_id': TestFixtures.userAId,
        'category': 'Amblas',
        'severity': 'Berat',
        'latitude': -0.95,
        'longitude': 100.35,
        'gps_source': 'manual',
        'sync_status': 'TERKIRIM',
        'created_at': '2026-12-13T03:05:00Z',
        'updated_at': '2026-12-13T03:05:00Z',
      });
      await v4FcmDb.close();

      final upgraded = await appDb.database;
      expect(await upgraded.getVersion(), AppDatabase.allocatedVersionNotifV5);

      final reportCols = (await upgraded.rawQuery('PRAGMA table_info(reports)'))
          .map((row) => row['name'])
          .toSet();
      expect(reportCols, containsAll(['photo_source', 'location_confirmed']));

      final sentRow = (await upgraded.query(
        'reports',
        where: 'report_id = ?',
        whereArgs: ['rep-fcm-legacy-sent'],
      )).single;
      expect(sentRow['photo_source'], 'gallery');
      expect(sentRow['location_confirmed'], 1);

      final dedup = NotificationDedupStore(() => appDb.database);
      expect(
        await dedup.isSeen(
          userId: TestFixtures.userAId,
          eventId: 'ev-existing',
        ),
        isTrue,
      );

      final devRows = await upgraded.query('device_registration_state');
      expect(devRows.single['last_registered_fid'], 'fid-existing');
    });
  });

  group('DeviceRegistrationService', () {
    test('cold start registers the SDK FID despite a previous successful registration', () async {
      final db = await appDb.database;
      final user = TestFixtures.sessionUserA();
      await db.insert('device_registration_state', {
        'id': 1,
        'last_registered_user_id': user.userId,
        'last_registered_fid': 'old-project-fid',
        'pending_sync': 0,
      });
      final api = _CapturingApiClient();
      final session = FakeSessionPort(initialSession: user);
      final connectivity = FakeConnectivityPort(initialReachable: true);
      final fid = ValueNotifier<String?>(null);
      final service = DeviceRegistrationService(
        apiClient: api,
        sessionPort: session,
        connectivityPort: connectivity,
        deviceIdProvider: () async => 'same-device',
        installationIdListenable: fid,
        openDatabase: () async => db,
      );
      expect(await service.syncCurrentDevice(), isFalse);
      expect(api.requests, isEmpty);
      fid.value = 'current-project-fid';
      expect(await service.syncCurrentDevice(), isTrue);
      expect((api.requests.single.$3 as Map)['firebase_installation_id'], fid.value);
      final state = (await db.query('device_registration_state')).single;
      expect(state['last_registered_fid'], fid.value);
      expect(state['pending_sync'], 0);
      await service.dispose();
      await connectivity.dispose();
      await session.dispose();
      fid.dispose();
    });

    test('registers on login/FID, retries after offline failure, switches account, and deactivates on logout', () async {
      final api = _CapturingApiClient();
      final session = FakeSessionPort(
        initialSession: TestFixtures.sessionUserA(),
      );
      final connectivity = FakeConnectivityPort(initialReachable: false);
      final fidNotifier = ValueNotifier<String?>(null);

      final service = DeviceRegistrationService(
        apiClient: api,
        sessionPort: session,
        connectivityPort: connectivity,
        deviceIdProvider: () async => 'device-uuid-1',
        installationIdListenable: fidNotifier,
        openDatabase: () => appDb.database,
      );

      service.start();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(api.requests, isEmpty); // No FID yet.

      // FID arrives while offline -> PUT fails and marks pending_sync.
      api.nextError = const ApiFailure(
        code: 'NO_NETWORK',
        message: 'offline',
        kind: ApiFailureKind.transient,
      );
      fidNotifier.value = 'fid-1';
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(api.requests.length, 1);

      // Connectivity returns -> automatically retries PUT /me/devices.
      connectivity.setReachable(true);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(api.requests.length, 2);
      expect(api.requests.last.$1, 'PUT');
      expect(api.requests.last.$2, '/me/devices');
      expect(api.requests.last.$3, {
        'device_id': 'device-uuid-1',
        'firebase_installation_id': 'fid-1',
        'platform': 'android',
      });

      // FID updates -> sends updated FID.
      fidNotifier.value = 'fid-2';
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(api.requests.length, 3);
      expect(
        (api.requests.last.$3 as Map)['firebase_installation_id'],
        'fid-2',
      );

      // Logout offline does not throw even when DELETE fails.
      api.nextError = const ApiFailure(
        code: 'NO_NETWORK',
        message: 'offline',
        kind: ApiFailureKind.transient,
      );
      await service.deactivateOnLogout(accessToken: 'tok-a');
      expect(api.requests.last.$1, 'DELETE');
      expect(api.requests.last.$2, '/me/devices/device-uuid-1');

      // Account switch to User B -> registers device for User B.
      session.emitSession(TestFixtures.sessionUserB());
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(api.requests.last.$1, 'PUT');
      expect(api.requests.last.$2, '/me/devices');

      await service.dispose();
      await connectivity.dispose();
      await session.dispose();
    });

    test('P1-06: offline start -> foreground reconnect invokes onRequestFid once and registers device', () async {
      final api = _CapturingApiClient();
      final session = FakeSessionPort(
        initialSession: TestFixtures.sessionUserA(),
      );
      final connectivity = FakeConnectivityPort(initialReachable: false);
      final fidNotifier = ValueNotifier<String?>(null);
      var fidRequestCalls = 0;
      var networkOnline = false;

      final service = DeviceRegistrationService(
        apiClient: api,
        sessionPort: session,
        connectivityPort: connectivity,
        deviceIdProvider: () async => 'device-uuid-p106',
        installationIdListenable: fidNotifier,
        openDatabase: () => appDb.database,
        onRequestFid: () async {
          fidRequestCalls++;
          if (networkOnline) {
            fidNotifier.value = 'fid-recovered-online';
          }
        },
      );

      service.start();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(fidRequestCalls, 1);
      expect(api.requests, isEmpty);

      // Foreground reconnect without leaving app -> retries FID request & registers device.
      networkOnline = true;
      connectivity.setReachable(true);
      await Future<void>.delayed(const Duration(milliseconds: 80));

      expect(fidRequestCalls, 2);
      expect(api.requests, hasLength(1));
      expect(api.requests.single.$1, 'PUT');
      expect(api.requests.single.$2, '/me/devices');
      expect(
        (api.requests.single.$3 as Map)['firebase_installation_id'],
        'fid-recovered-online',
      );

      await service.dispose();
      await connectivity.dispose();
      await session.dispose();
    });
  });

  group('FCM + Polling deduplication & offline logout privacy', () {
    test('background data-only FCM notifies once and prevents duplicate polling notification', () async {
      final dedup = NotificationDedupStore(() => appDb.database);
      final gateway = _LaunchStubGateway();
      final localNotifications = LocalNotificationService(
        gateway: gateway,
        isAndroidPlatform: () => true,
      );
      final portAdapter = LocalNotificationPortAdapter(
        localNotifications,
        dedupStore: dedup,
        userIdProvider: () => TestFixtures.userAId,
      );

      final feed = FeedLocalDataSource(() => appDb.database);
      final watermarks = TimelineWatermarkStore(() => appDb.database);
      await watermarks.saveFollowupCursor(
        TestFixtures.userAId,
        cursor: '000',
        checkedAt: DateTime.utc(2026, 12, 13, 8, 0),
      );

      final api = FakeApiClient()
        ..onRequest = (method, reqPath) {
          expect(reqPath, '/me/followup-updates');
          return ApiResponse(
            statusCode: 200,
            data: {
              'items': [
                {
                  'event_id': 'ev-200',
                  'report_owner_user_id': TestFixtures.userAId,
                  'actor_user_id': TestFixtures.userBId,
                  'display_name': 'Budi',
                  'followup_id': 'cli-fu-200',
                  'server_followup_id': 'srv-fu-200',
                  'server_report_id': '83c418a4-a189-4453-8530-0a1453933559',
                  'road_condition': 'SEDANG_DIPERBAIKI',
                  'followup_count': 1,
                  'created_at': '2026-12-13T08:01:00Z',
                },
              ],
              'next_cursor': 'ev-200',
            },
          );
        };

      final checker = FollowupUpdateChecker(
        api: api,
        feed: feed,
        notifier: portAdapter,
        watermarks: watermarks,
      );

      final activeSession = AuthSession(
        userId: TestFixtures.userAId,
        displayName: 'User A',
        email: 'a@aspal.test',
        accessToken: 'tok',
        refreshToken: 'ref',
        tokenExpiresAt: DateTime.now().toUtc().add(const Duration(hours: 1)),
        loggedInAt: DateTime.now().toUtc(),
        offlineSessionExpiresAt: DateTime.now().toUtc().add(
          const Duration(days: 30),
        ),
      );

      final message = RemoteMessage(
        messageId: 'fcm-1',
        data: {
          'type': 'report_update',
          'server_report_id': '83c418a4-a189-4453-8530-0a1453933559',
          'server_followup_id': 'srv-fu-200',
          'event_id': 'ev-200',
          'title': 'Tindak Lanjut Baru',
          'body': 'Ada pembaruan kondisi jalan (Sedang Diperbaiki) pada laporan Anda.',
          'target_user_id': TestFixtures.userAId,
        },
      );

      // 1. Background FCM arrives first -> displays once.
      final shown = await handleBackgroundRemoteMessage(
        message,
        readSession: () async => activeSession,
        dedupStore: dedup,
        notificationService: localNotifications,
      );
      expect(shown, isTrue);
      expect(gateway.shown, hasLength(1));
      expect(
        gateway.shown.single.payload,
        'report:83c418a4-a189-4453-8530-0a1453933559|${TestFixtures.userAId}',
      );

      // 2. Subsequent polling refreshes cache but does NOT notify again.
      final polledCount = await checker.checkUpdates(TestFixtures.userAId);
      expect(polledCount, 0);
      expect(gateway.shown, hasLength(1));
    });

    test('suppresses background notification after offline logout or account mismatch and avoids double display for console notification', () async {
      final dedup = NotificationDedupStore(() => appDb.database);
      final gateway = _LaunchStubGateway();
      final localNotifications = LocalNotificationService(
        gateway: gateway,
        isAndroidPlatform: () => true,
      );

      final msgForA = RemoteMessage(
        data: {
          'type': 'report_update',
          'server_report_id': '83c418a4-a189-4453-8530-0a1453933559',
          'server_followup_id': 'srv-fu-300',
          'event_id': 'ev-300',
          'target_user_id': TestFixtures.userAId,
        },
      );

      // Logged out offline -> session is null -> suppressed.
      expect(
        await handleBackgroundRemoteMessage(
          msgForA,
          readSession: () async => null,
          dedupStore: dedup,
          notificationService: localNotifications,
        ),
        isFalse,
      );
      expect(gateway.shown, isEmpty);

      // Account switched to User B -> suppressed.
      final sessionB = AuthSession(
        userId: TestFixtures.userBId,
        displayName: 'User B',
        email: 'b@aspal.test',
        accessToken: 'tok-b',
        refreshToken: 'ref-b',
        tokenExpiresAt: DateTime.now().toUtc().add(const Duration(hours: 1)),
        loggedInAt: DateTime.now().toUtc(),
        offlineSessionExpiresAt: DateTime.now().toUtc().add(
          const Duration(days: 30),
        ),
      );
      expect(
        await handleBackgroundRemoteMessage(
          msgForA,
          readSession: () async => sessionB,
          dedupStore: dedup,
          notificationService: localNotifications,
        ),
        isFalse,
      );
      expect(gateway.shown, isEmpty);

      // Manual Firebase Console notification message -> Android handles display, Dart records dedup only.
      final consoleMsg = RemoteMessage(
        notification: const RemoteNotification(
          title: 'Uji Console',
          body: 'Manual',
        ),
        data: {
          'type': 'report_update',
          'server_report_id': '83c418a4-a189-4453-8530-0a1453933559',
          'server_followup_id': 'srv-fu-console',
          'event_id': 'ev-console',
          'target_user_id': TestFixtures.userBId,
        },
      );
      expect(
        await handleBackgroundRemoteMessage(
          consoleMsg,
          readSession: () async => sessionB,
          dedupStore: dedup,
          notificationService: localNotifications,
        ),
        isFalse,
      );
      expect(gateway.shown, isEmpty);
      expect(
        await dedup.isSeen(userId: TestFixtures.userBId, eventId: 'ev-console'),
        isTrue,
      );
    });
  });

  group('Terminated launch tap & navigation + FR-16 compatibility', () {
    test('LocalNotificationService dispatches terminated launch payload to ReportNotificationRouter', () async {
      const reportUuid = '83c418a4-a189-4453-8530-0a1453933559';
      final gateway = _LaunchStubGateway(launchPayload: 'report:$reportUuid');
      final service = LocalNotificationService(
        gateway: gateway,
        isAndroidPlatform: () => true,
      );
      String? receivedPayload;
      await service.initialize(
        onNotificationTap: (payload) => receivedPayload = payload,
      );
      expect(receivedPayload, 'report:$reportUuid');
    });

    test('FR-16 sync batch notification ID never collides with followup update notification IDs', () async {
      final fakeNotifier = FakeNotificationService();
      final syncPort = FakeSyncPort();
      final conn = FakeConnectivityPort(initialReachable: true);
      final session = FakeSessionPort(
        initialSession: TestFixtures.sessionUserA(),
      );
      final orchestrator = SyncOrchestrator(
        syncPort: syncPort,
        connectivityPort: conn,
        sessionPort: session,
        notificationService: fakeNotifier,
      );
      orchestrator.start();
      syncPort.emitState(const QueueState(pendingCount: 1));
      syncPort.emitState(const QueueState(pendingCount: 0, batchSentCount: 1));
      await Future<void>.delayed(const Duration(milliseconds: 20));

      await fakeNotifier.showFollowupUpdateNotification(
        serverFollowupId: 'srv-fu-999',
        title: 'Tindak Lanjut Baru',
        body: 'Kondisi jalan diperbarui.',
      );

      expect(fakeNotifier.shownNotifications, hasLength(2));
      expect(fakeNotifier.shownNotifications[0].id, NotificationIds.syncBatch);
      expect(
        fakeNotifier.shownNotifications[0].channelId,
        NotificationChannels.syncBatchId,
      );
      expect(
        fakeNotifier.shownNotifications[1].id,
        isNot(NotificationIds.syncBatch),
      );
      expect(
        fakeNotifier.shownNotifications[1].channelId,
        NotificationChannels.followupUpdateId,
      );

      await orchestrator.dispose();
      await syncPort.dispose();
      await conn.dispose();
      await session.dispose();
    });

    testWidgets(
      'ReportNotificationRouter navigates to PublicReportDetailScreen on notification tap',
      (tester) async {
        const reportUuid = '83c418a4-a189-4453-8530-0a1453933559';
        FlutterSecureStorage.setMockInitialValues({});
        final repo = AuthRepositoryImpl(
          localDataSource: AuthLocalDataSourceImpl(
            secureStorageService: SecureStorageService(),
            profileCacheService: ProfileCacheService(),
          ),
          remoteDataSource: MockAuthRemoteDataSource(
            networkDelay: Duration.zero,
          ),
        );
        final controller = AuthController(authRepository: repo);
        await tester.runAsync(() async {
          await appDb.database;
          await controller.login('zaki@aspal.id', 'password123');
        });
        AuthModule.init(customRepository: repo, customController: controller);
        addTearDown(AuthModule.reset);

        final detailApi = FakeApiClient()
          ..onRequest = (method, reqPath) {
            return const ApiResponse(
              statusCode: 200,
              data: {
                'server_report_id': reportUuid,
                'report_id': reportUuid,
                'user_id': 'usr-default-001',
                'display_name': 'Zaki Alfurqani',
                'category': 'Lubang',
                'severity': 'Parah',
                'description': 'Jalan berlubang',
                'region_name': null,
                'latitude': -0.9471,
                'longitude': 100.3543,
                'gps_source': 'camera',
                'gps_accuracy': 3.0,
                'photo_url': null,
                'thumbnail_url': null,
                'road_condition': 'SEDANG_DIPERBAIKI',
                'followup_count': 0,
                'created_at': '2026-12-13T08:00:00Z',
                'followups': <Object>[],
              },
            );
          };
        AppModules.timeline = TimelineModule(
          database: appDb,
          api: detailApi,
          session: AuthModule.sessionPort,
          quota: FakeStorageQuotaPort(),
          sync: FakeSyncPort(),
          notifier: FakeNotificationPort(),
        );

        final dedup = NotificationDedupStore(() => appDb.database);
        final router = ReportNotificationRouter(
          dedupStore: dedup,
          currentUserIdProvider: () =>
              AuthModule.controller.currentUser?.userId,
          isAuthenticatedProvider: () => AuthModule.controller.isAuthenticated,
        );

        await tester.pumpWidget(
          MaterialApp(
            navigatorObservers: [router],
            initialRoute: AppRoutes.splash,
            routes: {
              AppRoutes.splash: (ctx) => Scaffold(
                body: TextButton(
                  onPressed: () =>
                      Navigator.pushReplacementNamed(ctx, AppRoutes.home),
                  child: const Text('GoHome'),
                ),
              ),
              AppRoutes.home: (_) => const Scaffold(body: Text('Home')),
            },
          ),
        );
        await tester.tap(find.text('GoHome'));
        await tester.pumpAndSettle();

        await tester.runAsync(() async {
          router.opened(
            const RemoteMessage(
              messageId: 'msg-nav-1',
              data: {
                'type': 'report_update',
                'server_report_id': reportUuid,
                'server_followup_id': 'srv-fu-nav',
                'event_id': 'ev-nav',
              },
            ),
          );
          await Future<void>.delayed(const Duration(milliseconds: 200));
        });
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        expect(detailApi.calls, contains('GET /reports/$reportUuid'));
        expect(find.byType(PublicReportDetailScreen), findsOneWidget);
        final seen = await tester.runAsync(
          () => dedup.isSeen(userId: 'usr-default-001', eventId: 'ev-nav'),
        );
        expect(seen, isTrue);
      },
    );

    testWidgets(
      'P1-02: cold-start FCM tap before Splash restores auth is queued and opens after reaching Home',
      (tester) async {
        const reportUuid = '83c418a4-a189-4453-8530-0a1453933559';
        FlutterSecureStorage.setMockInitialValues({});
        final repo = AuthRepositoryImpl(
          localDataSource: AuthLocalDataSourceImpl(
            secureStorageService: SecureStorageService(),
            profileCacheService: ProfileCacheService(),
          ),
          remoteDataSource: MockAuthRemoteDataSource(
            networkDelay: Duration.zero,
          ),
        );
        // Persisted session on disk, but AuthController has NOT initialized yet (cold start).
        await tester.runAsync(() async {
          await appDb.database;
          await repo.login(email: 'zaki@aspal.id', password: 'password123');
        });
        final controller = AuthController(authRepository: repo);
        expect(controller.isAuthenticated, isFalse);
        expect(controller.isInitializingAuth, isTrue);

        AuthModule.init(customRepository: repo, customController: controller);
        addTearDown(() async {
          controller.dispose();
          await repo.dispose();
          AuthModule.reset();
        });

        final detailApi = FakeApiClient()
          ..onRequest = (method, reqPath) {
            return const ApiResponse(
              statusCode: 200,
              data: {
                'server_report_id': reportUuid,
                'report_id': reportUuid,
                'user_id': 'usr-default-001',
                'display_name': 'Zaki Alfurqani',
                'category': 'Lubang',
                'severity': 'Parah',
                'description': 'Cold start report',
                'region_name': null,
                'latitude': -0.9471,
                'longitude': 100.3543,
                'gps_source': 'camera',
                'gps_accuracy': 3.0,
                'photo_url': null,
                'thumbnail_url': null,
                'road_condition': 'MASIH_RUSAK',
                'followup_count': 0,
                'created_at': '2026-12-13T08:00:00Z',
                'followups': <Object>[],
              },
            );
          };
        AppModules.timeline = TimelineModule(
          database: appDb,
          api: detailApi,
          session: AuthModule.sessionPort,
          quota: FakeStorageQuotaPort(),
          sync: FakeSyncPort(),
          notifier: FakeNotificationPort(),
        );

        final dedup = NotificationDedupStore(() => appDb.database);
        final router = ReportNotificationRouter(
          dedupStore: dedup,
          currentUserIdProvider: () =>
              AuthModule.controller.currentUser?.userId,
          isAuthenticatedProvider: () => AuthModule.controller.isAuthenticated,
          isAuthInitializingProvider: () =>
              AuthModule.controller.isInitializingAuth,
        );

        await tester.pumpWidget(
          MaterialApp(
            navigatorObservers: [router],
            initialRoute: AppRoutes.splash,
            routes: {
              AppRoutes.splash: (ctx) => Scaffold(
                body: TextButton(
                  onPressed: () =>
                      Navigator.pushReplacementNamed(ctx, AppRoutes.home),
                  child: const Text('FinishSplash'),
                ),
              ),
              AppRoutes.home: (_) => const Scaffold(body: Text('Home')),
            },
          ),
        );

        // Cold-start tap arrives BEFORE Splash finishes auth initialization.
        router.opened(
          const RemoteMessage(
            messageId: 'msg-cold-start',
            data: {
              'type': 'report_update',
              'server_report_id': reportUuid,
              'server_followup_id': 'srv-fu-cold',
              'event_id': 'ev-cold-start',
              'target_user_id': 'usr-default-001',
            },
          ),
        );
        await tester.pump();
        expect(find.byType(PublicReportDetailScreen), findsNothing);

        // Splash restores session and navigates to Home.
        await tester.runAsync(() => controller.initialize());
        await tester.tap(find.text('FinishSplash'));
        // Pump frame so NavigatorObserver.didChangeTop post-frame callback triggers flush().
        await tester.pump();
        for (
          var i = 0;
          i < 8 && find.byType(PublicReportDetailScreen).evaluate().isEmpty;
          i++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 100));
        }

        expect(detailApi.calls, contains('GET /reports/$reportUuid'));
        expect(find.byType(PublicReportDetailScreen), findsOneWidget);
        final seen = await tester.runAsync(
          () =>
              dedup.isSeen(userId: 'usr-default-001', eventId: 'ev-cold-start'),
        );
        expect(seen, isTrue);
      },
    );

    testWidgets(
      'P1-03: sequential notification tap while detail screen is already open navigates to second report',
      (tester) async {
        const reportUuid1 = '83c418a4-a189-4453-8530-0a1453933559';
        const reportUuid2 = '94d529b5-b290-4564-9641-1b2564044660';
        FlutterSecureStorage.setMockInitialValues({});
        final repo = AuthRepositoryImpl(
          localDataSource: AuthLocalDataSourceImpl(
            secureStorageService: SecureStorageService(),
            profileCacheService: ProfileCacheService(),
          ),
          remoteDataSource: MockAuthRemoteDataSource(
            networkDelay: Duration.zero,
          ),
        );
        final controller = AuthController(authRepository: repo);
        await tester.runAsync(() async {
          await appDb.database;
          await controller.login('zaki@aspal.id', 'password123');
        });
        AuthModule.init(customRepository: repo, customController: controller);
        addTearDown(() async {
          controller.dispose();
          await repo.dispose();
          AuthModule.reset();
        });

        final detailApi = FakeApiClient()
          ..onRequest = (method, reqPath) {
            final id = reqPath.endsWith(reportUuid2)
                ? reportUuid2
                : reportUuid1;
            return ApiResponse(
              statusCode: 200,
              data: {
                'server_report_id': id,
                'report_id': id,
                'user_id': 'usr-default-001',
                'display_name': 'Zaki Alfurqani',
                'category': 'Lubang',
                'severity': 'Parah',
                'description': id == reportUuid2
                    ? 'Laporan Kedua'
                    : 'Laporan Pertama',
                'region_name': null,
                'latitude': -0.9471,
                'longitude': 100.3543,
                'gps_source': 'camera',
                'gps_accuracy': 3.0,
                'photo_url': null,
                'thumbnail_url': null,
                'road_condition': 'SEDANG_DIPERBAIKI',
                'followup_count': 0,
                'created_at': '2026-12-13T08:00:00Z',
                'followups': <Object>[],
              },
            );
          };
        AppModules.timeline = TimelineModule(
          database: appDb,
          api: detailApi,
          session: AuthModule.sessionPort,
          quota: FakeStorageQuotaPort(),
          sync: FakeSyncPort(),
          notifier: FakeNotificationPort(),
        );

        final router = ReportNotificationRouter(
          currentUserIdProvider: () =>
              AuthModule.controller.currentUser?.userId,
          isAuthenticatedProvider: () => AuthModule.controller.isAuthenticated,
          isAuthInitializingProvider: () =>
              AuthModule.controller.isInitializingAuth,
        );

        await tester.pumpWidget(
          MaterialApp(
            navigatorObservers: [router],
            initialRoute: AppRoutes.splash,
            routes: {
              AppRoutes.splash: (ctx) => Scaffold(
                body: TextButton(
                  onPressed: () =>
                      Navigator.pushReplacementNamed(ctx, AppRoutes.home),
                  child: const Text('GoHome'),
                ),
              ),
              AppRoutes.home: (_) => const Scaffold(body: Text('Home')),
            },
          ),
        );
        await tester.tap(find.text('GoHome'));
        await tester.pumpAndSettle();

        // Tap 1 opens report 1.
        await tester.runAsync(() async {
          router.local('report:$reportUuid1|usr-default-001');
          await Future<void>.delayed(const Duration(milliseconds: 150));
        });
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(detailApi.calls, contains('GET /reports/$reportUuid1'));
        expect(
          find.byWidgetPredicate(
            (w) =>
                w is PublicReportDetailScreen &&
                w.serverReportId == reportUuid1,
          ),
          findsOneWidget,
        );

        // Tap 2 arrives while report 1 is STILL open -> must NOT be blocked by _opening!
        await tester.runAsync(() async {
          router.local('report:$reportUuid2|usr-default-001');
          await Future<void>.delayed(const Duration(milliseconds: 150));
        });
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(detailApi.calls, contains('GET /reports/$reportUuid2'));
        expect(
          find.byWidgetPredicate(
            (w) =>
                w is PublicReportDetailScreen &&
                w.serverReportId == reportUuid2,
          ),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'P1-07: local payload encodes targetUserId, blocks cross-account tap, and logout cancels notifications',
      (tester) async {
        const reportUuid = '83c418a4-a189-4453-8530-0a1453933559';
        final gateway = _LaunchStubGateway();
        final localNotifications = LocalNotificationService(
          gateway: gateway,
          isAndroidPlatform: () => true,
        );
        await localNotifications.initialize();
        final portAdapter = LocalNotificationPortAdapter(
          localNotifications,
          userIdProvider: () => TestFixtures.userAId,
        );

        final notified = await portAdapter.notify('ev-p107', {
          'server_followup_id': 'srv-fu-p107',
          'server_report_id': reportUuid,
          'title': 'Tindak Lanjut Baru',
          'body': 'Pembaruan laporan',
        });
        expect(notified, isTrue);
        expect(
          gateway.shown.single.payload,
          'report:$reportUuid|${TestFixtures.userAId}',
        );

        // Cancel all notifications on logout.
        await localNotifications.cancelAll();
        expect(gateway.cancelAllCount, 1);

        // Login as Account B (zaki@aspal.id -> usr-default-001 != TestFixtures.userAId).
        FlutterSecureStorage.setMockInitialValues({});
        final repo = AuthRepositoryImpl(
          localDataSource: AuthLocalDataSourceImpl(
            secureStorageService: SecureStorageService(),
            profileCacheService: ProfileCacheService(),
          ),
          remoteDataSource: MockAuthRemoteDataSource(
            networkDelay: Duration.zero,
          ),
        );
        final controller = AuthController(authRepository: repo);
        await tester.runAsync(() async {
          await appDb.database;
          await controller.login('zaki@aspal.id', 'password123');
        });
        AuthModule.init(customRepository: repo, customController: controller);
        addTearDown(() async {
          controller.dispose();
          await repo.dispose();
          AuthModule.reset();
        });

        final detailApi = FakeApiClient();
        AppModules.timeline = TimelineModule(
          database: appDb,
          api: detailApi,
          session: AuthModule.sessionPort,
          quota: FakeStorageQuotaPort(),
          sync: FakeSyncPort(),
          notifier: FakeNotificationPort(),
        );

        final router = ReportNotificationRouter(
          currentUserIdProvider: () =>
              AuthModule.controller.currentUser?.userId,
          isAuthenticatedProvider: () => AuthModule.controller.isAuthenticated,
          isAuthInitializingProvider: () =>
              AuthModule.controller.isInitializingAuth,
        );

        await tester.pumpWidget(
          MaterialApp(
            navigatorObservers: [router],
            initialRoute: AppRoutes.splash,
            routes: {
              AppRoutes.splash: (ctx) => Scaffold(
                body: TextButton(
                  onPressed: () =>
                      Navigator.pushReplacementNamed(ctx, AppRoutes.home),
                  child: const Text('GoHome'),
                ),
              ),
              AppRoutes.home: (_) => const Scaffold(body: Text('Home')),
            },
          ),
        );
        await tester.tap(find.text('GoHome'));
        await tester.pumpAndSettle();

        // Tap Account A's payload while Account B is logged in -> MUST be ignored!
        await tester.runAsync(() async {
          router.local(gateway.shown.single.payload);
          await Future<void>.delayed(const Duration(milliseconds: 100));
        });
        await tester.pumpAndSettle();
        expect(detailApi.calls, isEmpty);
        expect(find.byType(PublicReportDetailScreen), findsNothing);
      },
    );
  });
}
