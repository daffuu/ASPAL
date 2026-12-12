import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:aspal/features/auth/auth_module.dart';
import 'package:aspal/routes/app_routes.dart';
import 'package:aspal/screens/settings_tab.dart';

import '../../support/fake_ports.dart';
import '../../support/test_fixtures.dart';

class _OrderedSyncPort extends FakeSyncPort {
  _OrderedSyncPort(this.events);

  final List<String> events;

  @override
  Future<void> pauseAndDrain(String userId) async {
    events.add('sync.pauseAndDrain:$userId');
    await super.pauseAndDrain(userId);
  }
}

class _OrderedAccountDataPort extends FakeAccountDataPort {
  _OrderedAccountDataPort(this.name, this.events);

  final String name;
  final List<String> events;

  @override
  Future<void> clearAccount(String userId) async {
    events.add('$name.clearAccount:$userId');
    await super.clearAccount(userId);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('M1-C Logout Gabungan & Keamanan Akun (FR-03, NFR-08)', () {
    late List<String> callOrder;
    late _OrderedSyncPort syncPort;
    late _OrderedAccountDataPort reportsDataPort;
    late _OrderedAccountDataPort followupsDataPort;
    late CompositeAccountDataPort compositeDataPort;
    late MockAuthRemoteDataSource remote;
    late SecureStorageService secureStorage;
    late ProfileCacheService profileCache;
    late AuthLocalDataSourceImpl local;
    late AuthRepositoryImpl repository;
    late AuthController controller;

    setUp(() {
      callOrder = [];
      FlutterSecureStorage.setMockInitialValues({
        'device_id': 'dev-uuid-persistent-001',
      });
      SharedPreferences.setMockInitialValues({
        'device_id': 'dev-uuid-persistent-001',
      });
      AuthModule.reset();

      syncPort = _OrderedSyncPort(callOrder);
      reportsDataPort = _OrderedAccountDataPort('reports', callOrder);
      followupsDataPort = _OrderedAccountDataPort('followups', callOrder);
      compositeDataPort = CompositeAccountDataPort([
        reportsDataPort,
        followupsDataPort,
      ]);

      remote = MockAuthRemoteDataSource(networkDelay: Duration.zero);
      secureStorage = SecureStorageService();
      profileCache = ProfileCacheService();
      local = AuthLocalDataSourceImpl(
        secureStorageService: secureStorage,
        profileCacheService: profileCache,
      );
      repository = AuthRepositoryImpl(
        localDataSource: local,
        remoteDataSource: remote,
      );
      controller = AuthController(
        authRepository: repository,
        accountDataPort: compositeDataPort,
        syncPort: syncPort,
      );
    });

    tearDown(() async {
      controller.dispose();
      await repository.dispose();
      await syncPort.dispose();
      AuthModule.reset();
    });

    Widget buildSettingsApp() {
      return MaterialApp(
        initialRoute: AppRoutes.home,
        routes: {
          AppRoutes.home: (_) =>
              Scaffold(body: SettingsTab(controller: controller)),
          AppRoutes.login: (_) =>
              const Scaffold(body: Text('Login Screen Returned')),
        },
      );
    }

    testWidgets(
      'Menghitung gabungan 2 AccountDataPort (reports + followups), membatalkan logout tidak memicu cleanup',
      (tester) async {
        await controller.login('zaki@aspal.id', 'password123');
        final userId = controller.currentUser!.userId;

        reportsDataPort.unsentByUser[userId] = 3;
        followupsDataPort.unsentByUser[userId] = 2;

        expect(await controller.getUnsentItemCount(), 5);

        await tester.pumpWidget(buildSettingsApp());
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('settings-logout-btn')));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('logout-warning-dialog')), findsOneWidget);
        expect(
          find.textContaining('Terdapat 5 laporan / tindak lanjut'),
          findsOneWidget,
        );

        // Batal logout
        await tester.tap(find.byKey(const Key('cancel-logout-btn')));
        await tester.pumpAndSettle();

        expect(callOrder, isEmpty);
        expect(controller.isAuthenticated, isTrue);
        expect(await controller.getUnsentItemCount(), 5);
      },
    );

    testWidgets(
      'Konfirmasi logout menjalankan pauseAndDrain SEBELUM clearAccount kedua port, dan Device_ID tetap utuh',
      (tester) async {
        await controller.login('zaki@aspal.id', 'password123');
        final userId = controller.currentUser!.userId;

        reportsDataPort.unsentByUser[userId] = 2;
        followupsDataPort.unsentByUser[userId] = 1;
        reportsDataPort.unsentByUser[TestFixtures.userBId] = 6;
        followupsDataPort.unsentByUser[TestFixtures.userBId] = 4;

        await tester.pumpWidget(buildSettingsApp());
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('settings-logout-btn')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('confirm-logout-btn')));
        await tester.pumpAndSettle();

        expect(find.text('Login Screen Returned'), findsOneWidget);
        expect(controller.isAuthenticated, isFalse);

        // Urutan ketat: pauseAndDrain HARUS terjadi sebelum cleanup reports & followups
        expect(callOrder, [
          'sync.pauseAndDrain:$userId',
          'reports.clearAccount:$userId',
          'followups.clearAccount:$userId',
        ]);

        // Token & cache akun aktif dihapus
        expect(await secureStorage.readAuthSession(), isNull);
        expect(await profileCache.getProfile(), isNull);

        // Data akun lain (User B) tetap aman di kedua port
        expect(await reportsDataPort.countUnsent(TestFixtures.userBId), 6);
        expect(await followupsDataPort.countUnsent(TestFixtures.userBId), 4);

        // Device_ID di secure storage & SharedPreferences TIDAK ikut terhapus
        const rawSecure = FlutterSecureStorage();
        expect(
          await rawSecure.read(key: 'device_id'),
          'dev-uuid-persistent-001',
        );
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getString('device_id'), 'dev-uuid-persistent-001');
      },
    );

    test('Logout saat offline membersihkan seluruh data lokal akun & token tanpa error', () async {
      await controller.login('zaki@aspal.id', 'password123');
      final userId = controller.currentUser!.userId;
      reportsDataPort.unsentByUser[userId] = 1;
      followupsDataPort.unsentByUser[userId] = 2;

      remote.simulateNetworkError = true;
      final result = await controller.logout();

      expect(result.isLocalCleared, isTrue);
      expect(result.isServerNotified, isFalse);
      expect(result.hasUnconfirmedServerRevocation, isTrue);
      expect(syncPort.pausedUsers, contains(userId));
      expect(reportsDataPort.clearedUsers, contains(userId));
      expect(followupsDataPort.clearedUsers, contains(userId));
      expect(await local.getSession(), isNull);
    });

    test('Pergantian akun: Akun A logout -> Akun B login tidak membocorkan sesi atau profil Akun A', () async {
      // Daftar & login Akun A
      await controller.register(
        name: 'Akun Pertama',
        email: 'pertama@aspal.id',
        password: 'password123',
      );
      final userAId = controller.currentUser!.userId;
      reportsDataPort.unsentByUser[userAId] = 2;

      // Logout Akun A
      await controller.logout();
      expect(await profileCache.getProfile(), isNull);
      expect(await local.getSession(), isNull);

      // Daftar & login Akun B
      await controller.register(
        name: 'Akun Kedua',
        email: 'kedua@aspal.id',
        password: 'password456',
      );
      final userBId = controller.currentUser!.userId;

      expect(userBId, isNot(equals(userAId)));
      expect(controller.currentUser?.displayName, 'Akun Kedua');
      expect((await profileCache.getProfile())?.userId, userBId);
      expect(await controller.getUnsentItemCount(), 0);
    });

    test('AuthModule.accountDataPort menggabungkan legacy gateway dan AccountDataPort P0 tanpa duplikasi', () async {
      final legacyGateway = MockAccountLocalDataGateway(
        initialUnsentCounts: {TestFixtures.userAId: 2},
      );
      final followupPort = FakeAccountDataPort();
      followupPort.unsentByUser[TestFixtures.userAId] = 3;

      AuthModule.init(
        customGateway: legacyGateway,
        syncPort: syncPort,
        useMockRemote: true,
      );
      AuthModule.accountDataPort.registerPort(followupPort);

      expect(
        await AuthModule.accountDataPort.countUnsent(TestFixtures.userAId),
        5,
      );

      await AuthModule.accountDataPort.clearAccount(TestFixtures.userAId);
      expect(legacyGateway.clearedUsers, contains(TestFixtures.userAId));
      expect(followupPort.clearedUsers, contains(TestFixtures.userAId));
    });
  });
}
