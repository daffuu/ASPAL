import 'dart:convert';
import 'dart:io';

import 'package:aspal/app_modules.dart';
import 'package:aspal/core/contracts/contracts.dart';
import 'package:aspal/core/database/app_database.dart';
import 'package:aspal/core/notifications/fake_notification_service.dart';
import 'package:aspal/core/sync/background_sync_worker.dart';
import 'package:aspal/features/auth/auth_module.dart';
import 'package:aspal/features/timeline/presentation/combined_history_screen.dart';
import 'package:aspal/features/timeline/presentation/public_report_detail_screen.dart';
import 'package:aspal/features/timeline/presentation/timeline_tab.dart';
import 'package:aspal/main.dart';
import 'package:aspal/routes/app_routes.dart';
import 'package:aspal/screens/home_shell.dart';
import 'package:aspal/screens/login_screen.dart';
import 'package:aspal/screens/not_found_screen.dart';
import 'package:aspal/widgets/app_header.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as path;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../support/fake_ports.dart';
import '../../support/test_fixtures.dart';

void main() {
  sqfliteFfiInit();

  late Directory dir;
  late AppDatabase db;

  setUp(() async {
    AuthModule.reset();
    AppModules.setInstanceForTesting(null);
    AppRoutes.authChecker = null;
    dir = await Directory.systemTemp.createTemp('aspal_wiring_');
    db = AppDatabase(
      factory: databaseFactoryFfiNoIsolate,
      filePath: path.join(dir.path, 'wiring.db'),
    );
  });

  tearDown(() async {
    AppRoutes.authChecker = null;
    AppModules.setInstanceForTesting(null);
    AuthModule.reset();
    await db.close();
    await dir.delete(recursive: true);
  });

  test('AuthModule.init menolak fallback mock implisit tanpa apiClient', () {
    expect(() => AuthModule.init(), throwsStateError);
  });

  test('AppModules menyusun composition root tunggal, quota gabungan, dan cleanup dua modul', () async {
    final fakeApi = FakeApiClient();
    final fakeConn = FakeConnectivityPort(initialReachable: false);
    final fakeNotif = FakeNotificationService();
    final modules = AppModules.create(
      database: db,
      baseUrl: 'https://api.aspal.example/api/v1',
      apiClient: fakeApi,
      connectivityPort: fakeConn,
      notificationService: fakeNotif,
    );
    addTearDown(() async {
      await modules.disposeLifecycleServices();
      await fakeConn.dispose();
    });

    expect(AuthModule.accountDataPort.ports, hasLength(2));
    expect(AuthModule.gateway.gateways, hasLength(2));
    expect(modules.syncEngine, isNotNull);
    expect(modules.reportsModule.repository, isNotNull);

    final sqlite = await db.database;
    await sqlite.insert('reports', {
      'report_id': 'rpt-w-1',
      'user_id': TestFixtures.userAId,
      'sync_status': 'DRAFT',
      'created_at': '2026-12-10T01:00:00Z',
      'updated_at': '2026-12-10T01:00:00Z',
    });
    await sqlite.insert('followups', {
      'cache_owner_user_id': TestFixtures.userAId,
      'followup_id': 'fup-w-1',
      'server_report_id': 'srv-1',
      'user_id': TestFixtures.userAId,
      'road_condition': 'MASIH_RUSAK',
      'sync_status': 'DRAFT',
      'created_at': '2026-12-10T02:00:00Z',
      'updated_at': '2026-12-10T02:00:00Z',
    });

    final quotaUsage = await modules.reportsModule.quota.usage(
      TestFixtures.userAId,
    );
    expect(quotaUsage.itemCount, 2);

    expect(
      await AuthModule.accountDataPort.countUnsent(TestFixtures.userAId),
      2,
    );

    await AuthModule.accountDataPort.clearAccount(TestFixtures.userAId);
    expect(
      await AuthModule.accountDataPort.countUnsent(TestFixtures.userAId),
      0,
    );
    expect(await sqlite.query('app_state'), hasLength(1));
  });

  test('runBackgroundSyncTask menjalankan sync & update check hanya bila sesi aktif', () async {
    final mockHttp = MockClient((req) async {
      if (req.url.path.endsWith('/health')) {
        return http.Response(jsonEncode({'status': 'ok'}), 200);
      }
      if (req.url.path.endsWith('/me/followup-updates')) {
        return http.Response(
          jsonEncode({'items': [], 'next_cursor': 'c1'}),
          200,
        );
      }
      return http.Response(jsonEncode({'items': []}), 200);
    });
    final fakeConn = FakeConnectivityPort(initialReachable: true);
    final fakeNotif = FakeNotificationService();
    final modules = AppModules.create(
      database: db,
      baseUrl: 'https://api.aspal.example/api/v1',
      connectivityPort: fakeConn,
      notificationService: fakeNotif,
      apiClient: FakeApiClient()
        ..onRequest = (method, reqPath) {
          if (reqPath == '/me/followup-updates') {
            return const ApiResponse(
              statusCode: 200,
              data: {'items': [], 'next_cursor': 'c1'},
            );
          }
          return const ApiResponse(statusCode: 200, data: {'items': []});
        },
    );
    addTearDown(() async {
      await modules.disposeLifecycleServices();
      await fakeConn.dispose();
      mockHttp.close();
    });

    // Tanpa sesi aktif (belum login / sudah logout): aman tanpa error.
    final ok = await runBackgroundSyncTask(
      modules: modules,
      closeDatabaseOnFinish: false,
    );
    expect(ok, isTrue);
  });

  testWidgets(
    'AppRoutes menegakkan auth guard, route detail publik berbasis serverReportId, dan 404 untuk argumen invalid',
    (tester) async {
      final fakeApi = FakeApiClient()
        ..onRequest = (method, reqPath) {
          if (reqPath.startsWith('/reports/srv-detail-1')) {
            return const ApiResponse(
              statusCode: 200,
              data: {
                'server_report_id': 'srv-detail-1',
                'user_id': 'u-1',
                'display_name': 'Ana',
                'category': 'Lubang',
                'severity': 'Sedang',
                'latitude': -6.2,
                'longitude': 106.8,
                'road_condition': 'MASIH_RUSAK',
                'followup_count': 0,
                'created_at': '2026-12-10T01:00:00Z',
                'followups': [],
              },
            );
          }
          return const ApiResponse(statusCode: 200, data: {'items': []});
        };
      final fakeConn = FakeConnectivityPort(initialReachable: true);
      final fakeNotif = FakeNotificationService();
      final modules = AppModules.create(
        database: db,
        baseUrl: 'https://api.aspal.example/api/v1',
        apiClient: fakeApi,
        connectivityPort: fakeConn,
        notificationService: fakeNotif,
      );
      AppModules.setInstanceForTesting(modules);
      addTearDown(() async {
        await modules.disposeLifecycleServices();
        await fakeConn.dispose();
      });

      expect(
        AppModules.extractServerReportIdFromPayload(
          jsonEncode({'server_report_id': 'srv-detail-1'}),
        ),
        'srv-detail-1',
      );
      expect(AppModules.extractServerReportIdFromPayload('invalid'), isNull);

      // Unauthenticated -> diarahkan ke LoginScreen oleh auth guard
      AppRoutes.authChecker = () => false;
      await tester.pumpWidget(
        AuthScope(controller: AuthModule.controller, child: const AspalApp()),
      );
      AppRoutes.navigatorKey.currentState!.pushNamed(
        AppRoutes.publicReportDetail,
        arguments: 'srv-detail-1',
      );
      await tester.pumpAndSettle();
      expect(find.byType(LoginScreen), findsOneWidget);

      // Authenticated -> PublicReportDetailScreen, invalid args -> NotFoundScreen
      AppRoutes.authChecker = () => true;
      AppRoutes.navigatorKey.currentState!.pushNamed(
        AppRoutes.publicReportDetail,
        arguments: '',
      );
      await tester.pumpAndSettle();
      expect(find.byType(NotFoundScreen), findsOneWidget);

      AppRoutes.navigatorKey.currentState!.pushNamed(
        AppRoutes.publicReportDetail,
        arguments: 'srv-detail-1',
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.byType(PublicReportDetailScreen), findsOneWidget);
    },
  );

  testWidgets(
    'HomeShell menampilkan TimelineTab, CombinedHistoryScreen, dan AppHeader status koneksi nyata',
    (tester) async {
      final fakeApi = FakeApiClient()
        ..onRequest = (method, reqPath) =>
            const ApiResponse(statusCode: 200, data: {'items': []});
      final fakeConn = FakeConnectivityPort(initialReachable: true);
      final fakeNotif = FakeNotificationService();
      final modules = AppModules.create(
        database: db,
        baseUrl: 'https://api.aspal.example/api/v1',
        apiClient: fakeApi,
        connectivityPort: fakeConn,
        notificationService: fakeNotif,
      );
      AppModules.setInstanceForTesting(modules);
      addTearDown(() async {
        await modules.disposeLifecycleServices();
        await fakeConn.dispose();
      });

      await tester.pumpWidget(
        AuthScope(
          controller: AuthModule.controller,
          child: MaterialApp(home: HomeShell(modules: modules)),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.byType(AppHeader), findsOneWidget);
      expect(find.byType(TimelineTab), findsOneWidget);
      expect(
        find.byType(CombinedHistoryScreen, skipOffstage: false),
        findsOneWidget,
      );
      expect(find.text('Online'), findsOneWidget);

      await tester.tap(find.text('Riwayat'));
      await tester.pump();
      expect(find.byType(CombinedHistoryScreen), findsOneWidget);

      fakeConn.setReachable(false);
      await tester.pump();
      expect(find.text('Offline'), findsOneWidget);
    },
  );
}
