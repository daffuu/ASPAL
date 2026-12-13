import 'dart:io';

import 'package:aspal/app_modules.dart';
import 'package:aspal/core/contracts/contracts.dart';
import 'package:aspal/core/database/app_database.dart';
import 'package:aspal/core/database/migrations/migration_v1.dart';
import 'package:aspal/core/database/migrations/migration_v2.dart';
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
  Future<void> cancelAll() async {}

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

  group('SQLite migration v4 & NotificationDedupStore', () {
    test('upgrades from v3 to v4 preserving v3 data', () async {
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
      await v3Db.close();

      final upgraded = await appDb.database;
      expect(await upgraded.getVersion(), AppDatabase.allocatedVersionNotifV4);
      final accountRows = await upgraded.query(
        'account_state',
        where: 'user_id = ?',
        whereArgs: [TestFixtures.userAId],
      );
      expect(accountRows.single['followup_update_cursor'], 'ev-001');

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
  });

  group('DeviceRegistrationService', () {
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
        'report:83c418a4-a189-4453-8530-0a1453933559',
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
  });
}
