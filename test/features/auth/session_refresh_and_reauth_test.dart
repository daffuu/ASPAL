import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:aspal/core/contracts/contracts.dart';
import 'package:aspal/features/auth/auth_module.dart';
import 'package:aspal/routes/app_routes.dart';
import 'package:aspal/screens/login_screen.dart';

import '../../support/fake_ports.dart';
import '../../support/test_fixtures.dart';

/// Remote datasource dengan kontrol async Completer untuk uji race condition & single-flight.
class _ControlledAuthRemoteDataSource implements AuthRemoteDataSource {
  int refreshCalls = 0;
  int getProfileCalls = 0;
  Completer<AuthRemoteResponse>? refreshCompleter;
  bool failNextProfileWithUnauthorized = false;
  bool failRefreshWithNetwork = false;
  bool failRefreshWithUnauthorized = false;
  int _seq = 0;

  AuthRemoteResponse _makeTokens({
    required String userId,
    required String email,
    required String displayName,
    DateTime? now,
  }) {
    _seq++;
    final base = now ?? TestFixtures.baseTime;
    return AuthRemoteResponse(
      user: User(
        userId: userId,
        displayName: displayName,
        email: email,
        createdAt: base,
        updatedAt: base,
      ),
      accessToken: 'access-$userId-$_seq',
      refreshToken: 'refresh-$userId-$_seq',
      tokenExpiresAt: base.add(const Duration(minutes: 15)),
      offlineSessionExpiresAt: base.add(const Duration(days: 30)),
    );
  }

  @override
  Future<AuthRemoteResponse> login({
    required String email,
    required String password,
  }) async {
    if (email == 'b@aspal.id') {
      return _makeTokens(
        userId: TestFixtures.userBId,
        email: email,
        displayName: 'Daffa',
      );
    }
    return _makeTokens(
      userId: TestFixtures.userAId,
      email: email,
      displayName: 'Hasyfi',
    );
  }

  @override
  Future<AuthRemoteResponse> register({
    required String name,
    required String email,
    required String password,
  }) async {
    return _makeTokens(
      userId: TestFixtures.userAId,
      email: email,
      displayName: name,
    );
  }

  @override
  Future<AuthRemoteResponse> refreshToken({
    required String refreshToken,
  }) async {
    refreshCalls++;
    if (refreshCompleter != null) {
      return refreshCompleter!.future;
    }
    if (failRefreshWithNetwork) {
      throw const NetworkException('Offline saat refresh');
    }
    if (failRefreshWithUnauthorized) {
      throw const InvalidTokenException('Refresh token dicabut');
    }
    return _makeTokens(
      userId: TestFixtures.userAId,
      email: 'a@aspal.id',
      displayName: 'Hasyfi',
    );
  }

  @override
  Future<User> getProfile({required String accessToken}) async {
    getProfileCalls++;
    if (failNextProfileWithUnauthorized) {
      failNextProfileWithUnauthorized = false;
      throw const InvalidTokenException('Access token 401');
    }
    return const User(
      userId: TestFixtures.userAId,
      displayName: 'Hasyfi Updated',
      email: 'a@aspal.id',
    );
  }

  @override
  Future<User> updateProfile({
    required String accessToken,
    required String displayName,
  }) async {
    return User(
      userId: TestFixtures.userAId,
      displayName: displayName,
      email: 'a@aspal.id',
    );
  }

  @override
  Future<void> updatePassword({
    required String accessToken,
    required String currentPassword,
    required String newPassword,
  }) async {}

  @override
  Future<void> logout({required String accessToken}) async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('M1-B Refresh Single-Flight, Sesi Kedaluwarsa, & Login Ulang', () {
    late _ControlledAuthRemoteDataSource remote;
    late AuthLocalDataSource local;
    late AuthRepositoryImpl repository;
    late AuthSessionPortAdapter sessionPort;
    late FakeSyncPort fakeSyncPort;
    late FakeAccountDataPort fakeAccountDataPort;
    late AuthController controller;
    late FakeClock clock;

    setUp(() {
      clock = FakeClock(TestFixtures.baseTime);
      FlutterSecureStorage.setMockInitialValues({});
      SharedPreferences.setMockInitialValues({});
      AuthModule.reset();

      remote = _ControlledAuthRemoteDataSource();
      local = AuthLocalDataSourceImpl(
        secureStorageService: SecureStorageService(),
        profileCacheService: ProfileCacheService(),
      );
      repository = AuthRepositoryImpl(
        localDataSource: local,
        remoteDataSource: remote,
        nowFn: clock.now,
      );
      sessionPort = AuthSessionPortAdapter(repository);
      fakeSyncPort = FakeSyncPort();
      fakeAccountDataPort = FakeAccountDataPort();
      fakeAccountDataPort.unsentByUser[TestFixtures.userAId] = 4;

      controller = AuthController(
        authRepository: repository,
        accountDataPort: fakeAccountDataPort,
        syncPort: fakeSyncPort,
      );
    });

    tearDown(() async {
      controller.dispose();
      await repository.dispose();
      await fakeSyncPort.dispose();
    });

    test('5 panggilan refresh bersamaan memicu single-flight (hanya 1 request remote)', () async {
      await controller.login('a@aspal.id', 'Password123!');

      final completer = Completer<AuthRemoteResponse>();
      remote.refreshCompleter = completer;

      final futures = List.generate(5, (_) => sessionPort.refreshSession());
      await Future<void>.delayed(Duration.zero);
      expect(remote.refreshCalls, 1);

      completer.complete(
        AuthRemoteResponse(
          user: const User(
            userId: TestFixtures.userAId,
            displayName: 'Hasyfi',
            email: 'a@aspal.id',
          ),
          accessToken: 'access-rotated',
          refreshToken: 'refresh-rotated',
          tokenExpiresAt: clock.now().add(const Duration(minutes: 15)),
          offlineSessionExpiresAt: clock.now().add(const Duration(days: 30)),
        ),
      );

      final outcomes = await Future.wait(futures);
      expect(outcomes, everyElement(RefreshOutcome.valid));
      expect(remote.refreshCalls, 1);
      expect(await sessionPort.accessToken(), 'access-rotated');
    });

    test(
      '401 memicu 1 refresh lalu mengulang request terautentikasi 1 kali',
      () async {
        await controller.login('a@aspal.id', 'Password123!');
        remote.failNextProfileWithUnauthorized = true;

        final profile = await repository.getProfile();
        expect(profile.displayName, 'Hasyfi Updated');
        expect(remote.getProfileCalls, 2);
        expect(remote.refreshCalls, 1);
      },
    );

    test('Gangguan jaringan saat refresh mengembalikan transientError tanpa menghapus sesi offline', () async {
      await controller.login('a@aspal.id', 'Password123!');
      remote.failRefreshWithNetwork = true;

      final outcome = await sessionPort.refreshSession();
      expect(outcome, RefreshOutcome.transientError);
      expect(await local.getSession(), isNotNull);
      expect(controller.isAuthenticated, isTrue);
      expect(fakeSyncPort.pausedUsers, isEmpty);
    });

    test('Sesi habis memicu pauseAndDrain tanpa menghapus draft, dan login ulang akun sama melanjutkan antrean', () async {
      await controller.login('a@aspal.id', 'Password123!');
      remote.failRefreshWithUnauthorized = true;

      final outcome = await sessionPort.refreshSession();
      await Future<void>.delayed(Duration.zero);

      expect(outcome, RefreshOutcome.expired);
      expect(controller.status, AuthStatus.sessionExpired);
      expect(controller.requiresReauth, isTrue);
      expect(controller.expiredUserId, TestFixtures.userAId);
      expect(fakeSyncPort.pausedUsers, contains(TestFixtures.userAId));
      // Draft & antrean lokal akun A TIDAK boleh dihapus saat sesi berakhir (FR-02)
      expect(fakeAccountDataPort.clearedUsers, isEmpty);
      expect(await fakeAccountDataPort.countUnsent(TestFixtures.userAId), 4);

      // Login ulang dengan akun yang sama -> resume & trigger antrean
      remote.failRefreshWithUnauthorized = false;
      final reloginOk = await controller.login('a@aspal.id', 'Password123!');
      expect(reloginOk, isTrue);
      expect(controller.status, AuthStatus.authenticated);
      expect(fakeSyncPort.pausedUsers, isNot(contains(TestFixtures.userAId)));
      expect(fakeSyncPort.triggeredUsers, contains(TestFixtures.userAId));
    });

    test('Login dengan akun berbeda setelah sesi habis tetap mengisolasi antrean akun lama', () async {
      await controller.login('a@aspal.id', 'Password123!');
      remote.failRefreshWithUnauthorized = true;

      expect(await sessionPort.refreshSession(), RefreshOutcome.expired);
      await Future<void>.delayed(Duration.zero);
      expect(fakeSyncPort.pausedUsers, contains(TestFixtures.userAId));

      // User B masuk di perangkat yang sama
      remote.failRefreshWithUnauthorized = false;
      final ok = await controller.login('b@aspal.id', 'Password123!');
      expect(ok, isTrue);
      expect(controller.currentUser?.userId, TestFixtures.userBId);
      // Akun A tetap paused (tidak di-resume atas nama akun B), hanya akun B di-trigger
      expect(fakeSyncPort.pausedUsers, contains(TestFixtures.userAId));
      expect(fakeSyncPort.triggeredUsers, [TestFixtures.userBId]);
    });

    test('Race condition: logout saat refresh in-flight membuang hasil refresh lama', () async {
      await controller.login('a@aspal.id', 'Password123!');
      final refreshCompleter = Completer<AuthRemoteResponse>();
      remote.refreshCompleter = refreshCompleter;

      final inFlightRefresh = sessionPort.refreshSession();
      await Future<void>.delayed(Duration.zero);

      // Pengguna menekan logout sebelum respons refresh tiba
      await controller.logout();
      expect(controller.status, AuthStatus.unauthenticated);
      expect(await local.getSession(), isNull);

      // Respons refresh lama baru datang belakangan
      refreshCompleter.complete(
        AuthRemoteResponse(
          user: const User(
            userId: TestFixtures.userAId,
            displayName: 'Hasyfi',
            email: 'a@aspal.id',
          ),
          accessToken: 'stale-zombie-token',
          refreshToken: 'stale-zombie-refresh',
          tokenExpiresAt: clock.now().add(const Duration(minutes: 15)),
          offlineSessionExpiresAt: clock.now().add(const Duration(days: 30)),
        ),
      );

      final outcome = await inFlightRefresh;
      expect(outcome, RefreshOutcome.expired);
      // Sesi TIDAK boleh hidup kembali
      expect(await local.getSession(), isNull);
      expect(await sessionPort.currentSession(), isNull);
      expect(controller.isAuthenticated, isFalse);
    });

    testWidgets(
      'LoginScreen menampilkan banner peringatan saat status sessionExpired',
      (tester) async {
        await controller.login('a@aspal.id', 'Password123!');
        await controller.handleSessionExpired(TestFixtures.userAId);

        await tester.pumpWidget(
          MaterialApp(
            home: LoginScreen(controller: controller),
            routes: {
              AppRoutes.home: (_) => const Scaffold(body: Text('Home')),
              AppRoutes.register: (_) => const Scaffold(body: Text('Register')),
            },
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('session-expired-banner')), findsOneWidget);
        expect(
          find.textContaining('draft dan antrean Anda tetap aman'),
          findsOneWidget,
        );
      },
    );
  });
}
