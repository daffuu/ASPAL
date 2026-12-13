import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:aspal/core/contracts/ports.dart';
import 'package:aspal/features/auth/data/datasources/auth_local_data_source.dart';
import 'package:aspal/features/auth/data/datasources/auth_remote_data_source.dart';
import 'package:aspal/features/auth/data/datasources/mock_auth_remote_data_source.dart';
import 'package:aspal/features/auth/data/repositories/auth_repository_impl.dart';
import 'package:aspal/features/auth/data/services/profile_cache_service.dart';
import 'package:aspal/features/auth/data/services/secure_storage_service.dart';
import 'package:aspal/features/auth/domain/models/user.dart';
import 'package:aspal/features/auth/domain/repositories/auth_repository.dart';
import 'package:aspal/features/auth/presentation/controllers/auth_controller.dart';

import '../../support/fake_ports.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('AuthController Test', () {
    late AuthController authController;
    late AuthRepository authRepository;
    late AuthLocalDataSource localDataSource;
    late MockAuthRemoteDataSource remoteDataSource;

    setUp(() {
      FlutterSecureStorage.setMockInitialValues({});
      SharedPreferences.setMockInitialValues({});

      final secureStorage = SecureStorageService();
      final profileCache = ProfileCacheService();

      localDataSource = AuthLocalDataSourceImpl(
        secureStorageService: secureStorage,
        profileCacheService: profileCache,
      );

      remoteDataSource = MockAuthRemoteDataSource(networkDelay: Duration.zero);

      authRepository = AuthRepositoryImpl(
        localDataSource: localDataSource,
        remoteDataSource: remoteDataSource,
      );

      authController = AuthController(authRepository: authRepository);
    });

    test(
      'Inisialisasi awal saat belum ada sesi: status unauthenticated',
      () async {
        expect(authController.status, equals(AuthStatus.initial));

        await authController.initialize();

        expect(authController.status, equals(AuthStatus.unauthenticated));
        expect(authController.isAuthenticated, isFalse);
        expect(authController.currentUser, isNull);
      },
    );

    test(
      'Inisialisasi awal saat ada sesi aktif: status authenticated',
      () async {
        await authRepository.login(
          email: 'zaki@aspal.id',
          password: 'password123',
        );

        // Buat controller baru (seperti simulasi restart aplikasi)
        final newController = AuthController(authRepository: authRepository);
        await newController.initialize();

        expect(newController.status, equals(AuthStatus.authenticated));
        expect(newController.isAuthenticated, isTrue);
        expect(newController.isOffline, isFalse);
        expect(newController.currentUser, isNotNull);
        expect(newController.currentUser!.email, equals('zaki@aspal.id'));
      },
    );

    test('Inisialisasi awal saat offline dengan token expired: status offlineAuthenticated', () async {
      final session = await authRepository.login(
        email: 'zaki@aspal.id',
        password: 'password123',
      );

      // Access token expired, tapi offline 30 hari masih berlaku
      final now = DateTime.now();
      final expiredAccessSession = session.copyWith(
        tokenExpiresAt: now.subtract(const Duration(minutes: 10)),
        offlineSessionExpiresAt: now.add(const Duration(days: 20)),
      );
      await localDataSource.saveSession(expiredAccessSession);

      // Simulasikan offline
      remoteDataSource.simulateNetworkError = true;

      final offlineController = AuthController(authRepository: authRepository);
      await offlineController.initialize();

      expect(offlineController.status, equals(AuthStatus.offlineAuthenticated));
      expect(offlineController.isAuthenticated, isTrue);
      expect(offlineController.isOffline, isTrue);
    });

    test('Alur login berhasil dan gagal', () async {
      // Login gagal kredensial salah
      final fail = await authController.login('zaki@aspal.id', 'salah');
      expect(fail, isFalse);
      expect(authController.status, equals(AuthStatus.unauthenticated));
      expect(authController.errorMessage, isNotNull);

      // Login berhasil
      final success = await authController.login(
        'zaki@aspal.id',
        'password123',
      );
      expect(success, isTrue);
      expect(authController.status, equals(AuthStatus.authenticated));
      expect(authController.currentUser?.email, equals('zaki@aspal.id'));
      expect(authController.errorMessage, isNull);
    });

    test('Alur registrasi berhasil dan gagal', () async {
      // Registrasi berhasil
      final success = await authController.register(
        name: 'Member Baru',
        email: 'member@aspal.id',
        password: 'password123',
      );
      expect(success, isTrue);
      expect(authController.status, equals(AuthStatus.authenticated));
      expect(authController.currentUser?.displayName, equals('Member Baru'));

      // Registrasi gagal email duplikat
      final duplicate = await authController.register(
        name: 'Member Lain',
        email: 'member@aspal.id',
        password: 'password123',
      );
      expect(duplicate, isFalse);
      expect(authController.status, equals(AuthStatus.unauthenticated));
      expect(authController.errorMessage, contains('sudah terdaftar'));
    });

    test('Logout membersihkan status dan sesi', () async {
      await authController.login('zaki@aspal.id', 'password123');
      expect(authController.isAuthenticated, isTrue);

      await authController.logout();
      expect(authController.status, equals(AuthStatus.unauthenticated));
      expect(authController.isAuthenticated, isFalse);
      expect(authController.currentUser, isNull);
      expect(authController.currentSession, isNull);
    });

    test('Update profil dan password melalui controller', () async {
      await authController.login('zaki@aspal.id', 'password123');

      final updatedProfile = await authController.updateProfile('Zaki Mod');
      expect(updatedProfile, isTrue);
      expect(authController.currentUser?.displayName, equals('Zaki Mod'));

      final updatedPass = await authController.updatePassword(
        currentPassword: 'password123',
        newPassword: 'newpass12345',
      );
      expect(updatedPass, isTrue);
    });

    test('P1-01 & P2-16: refresh token memperbarui currentSession & melepas status isOffline, dan logout >15m memakai token segar', () async {
      final remote = _TrackingAuthRemoteDataSource();
      final repo = AuthRepositoryImpl(
        localDataSource: localDataSource,
        remoteDataSource: remote,
      );
      String? deactivateToken;
      final controller = AuthController(
        authRepository: repo,
        onBeforeRemoteLogout: (_, token) async {
          deactivateToken = token;
        },
      );

      // Login lalu simpan sesi dengan access token kedaluwarsa untuk simulasi offline startup.
      final initial = await repo.login(
        email: 'zaki@aspal.id',
        password: 'password123',
      );
      final now = DateTime.now();
      await localDataSource.saveSession(
        initial.copyWith(
          tokenExpiresAt: now.subtract(const Duration(minutes: 20)),
          offlineSessionExpiresAt: now.add(const Duration(days: 20)),
        ),
      );
      remote.failRefreshWithNetwork = true;
      await controller.initialize();
      expect(controller.status, AuthStatus.offlineAuthenticated);
      expect(controller.isOffline, isTrue);

      // Jaringan kembali -> refreshSession() memperbarui controller & mempromosikan ke authenticated.
      remote.failRefreshWithNetwork = false;
      final refreshed = await repo.refreshSession();
      await Future<void>.delayed(Duration.zero);
      expect(controller.currentSession?.accessToken, refreshed.accessToken);
      expect(controller.status, AuthStatus.authenticated);
      expect(controller.isOffline, isFalse);

      // Simulasikan sesi idle >15 menit lagi lalu logout online -> logout harus refresh token dulu!
      await localDataSource.saveSession(
        refreshed.copyWith(
          tokenExpiresAt: now.subtract(const Duration(minutes: 16)),
        ),
      );
      final result = await controller.logout();

      expect(result.isLocalCleared, isTrue);
      expect(result.isServerNotified, isTrue);
      expect(deactivateToken, isNotNull);
      expect(deactivateToken, isNot(equals(refreshed.accessToken)));
      expect(remote.lastLogoutToken, equals(deactivateToken));

      controller.dispose();
      await repo.dispose();
    });

    test('P2-16: kegagalan clearAccount saat logout me-resume syncPort agar sinkronisasi tidak terjeda permanen', () async {
      final syncPort = FakeSyncPort();
      final controller = AuthController(
        authRepository: authRepository,
        accountDataPort: _ThrowingAccountDataPort(),
        syncPort: syncPort,
      );
      await controller.login('zaki@aspal.id', 'password123');
      final userId = controller.currentUser!.userId;

      await expectLater(controller.logout(), throwsA(isA<StateError>()));
      expect(syncPort.pausedUsers, isNot(contains(userId)));
      expect(controller.isAuthenticated, isTrue);

      controller.dispose();
      await syncPort.dispose();
    });

    test('P2-16: updateProfile dan updatePassword menangani InvalidTokenException dengan transisi sessionExpired', () async {
      final remote = _TrackingAuthRemoteDataSource();
      final repo = AuthRepositoryImpl(
        localDataSource: localDataSource,
        remoteDataSource: remote,
      );
      final syncPort = FakeSyncPort();
      final controller = AuthController(
        authRepository: repo,
        syncPort: syncPort,
      );

      await controller.login('zaki@aspal.id', 'password123');
      remote.failUpdateWithInvalidToken = true;
      remote.failRefreshWithUnauthorized = true;

      final okProfile = await controller.updateProfile('Nama Baru');
      expect(okProfile, isFalse);
      expect(controller.status, AuthStatus.sessionExpired);
      expect(syncPort.pausedUsers, contains('usr-track-001'));

      // Login ulang dan uji updatePassword dengan InvalidTokenException.
      remote.failRefreshWithUnauthorized = false;
      await controller.login('zaki@aspal.id', 'password123');
      remote.failUpdateWithInvalidToken = true;
      remote.failRefreshWithUnauthorized = true;

      final okPass = await controller.updatePassword(
        currentPassword: 'password123',
        newPassword: 'newpassword123',
      );
      expect(okPass, isFalse);
      expect(controller.status, AuthStatus.sessionExpired);

      controller.dispose();
      await repo.dispose();
      await syncPort.dispose();
    });

    test('P1-09: verifySessionOnResume mendeteksi sesi yang dihapus isolate background WorkManager', () async {
      final syncPort = FakeSyncPort();
      final controller = AuthController(
        authRepository: authRepository,
        syncPort: syncPort,
      );
      await controller.login('zaki@aspal.id', 'password123');
      final userId = controller.currentUser!.userId;
      expect(controller.isAuthenticated, isTrue);

      // Simulasikan isolate WorkManager membersihkan sesi di secure storage akibat 401/30 hari.
      await localDataSource.clearSession();

      await controller.verifySessionOnResume();
      expect(controller.status, AuthStatus.sessionExpired);
      expect(controller.requiresReauth, isTrue);
      expect(controller.expiredUserId, userId);
      expect(syncPort.pausedUsers, contains(userId));

      controller.dispose();
      await syncPort.dispose();
    });
  });
}

class _ThrowingAccountDataPort implements AccountDataPort {
  @override
  Future<int> countUnsent(String userId) async => 0;

  @override
  Future<void> clearAccount(String userId) async {
    throw StateError('Disk cleanup gagal');
  }
}

class _TrackingAuthRemoteDataSource implements AuthRemoteDataSource {
  bool failRefreshWithNetwork = false;
  bool failRefreshWithUnauthorized = false;
  bool failUpdateWithInvalidToken = false;
  String? lastLogoutToken;
  int _seq = 0;

  AuthRemoteResponse _nextTokens() {
    _seq++;
    final now = DateTime.now();
    return AuthRemoteResponse(
      user: const User(
        userId: 'usr-track-001',
        displayName: 'Zaki Track',
        email: 'zaki@aspal.id',
      ),
      accessToken: 'tok-track-$_seq',
      refreshToken: 'ref-track-$_seq',
      tokenExpiresAt: now.add(const Duration(minutes: 15)),
      offlineSessionExpiresAt: now.add(const Duration(days: 30)),
    );
  }

  @override
  Future<AuthRemoteResponse> login({
    required String email,
    required String password,
  }) async => _nextTokens();

  @override
  Future<AuthRemoteResponse> register({
    required String name,
    required String email,
    required String password,
  }) async => _nextTokens();

  @override
  Future<AuthRemoteResponse> refreshToken({
    required String refreshToken,
  }) async {
    if (failRefreshWithNetwork) {
      throw const NetworkException('Offline');
    }
    if (failRefreshWithUnauthorized) {
      throw const InvalidTokenException('Refresh revoked');
    }
    return _nextTokens();
  }

  @override
  Future<User> getProfile({required String accessToken}) async => const User(
    userId: 'usr-track-001',
    displayName: 'Zaki Track',
    email: 'zaki@aspal.id',
  );

  @override
  Future<User> updateProfile({
    required String accessToken,
    required String displayName,
  }) async {
    if (failUpdateWithInvalidToken) {
      throw const InvalidTokenException('401 updateProfile');
    }
    return User(
      userId: 'usr-track-001',
      displayName: displayName,
      email: 'zaki@aspal.id',
    );
  }

  @override
  Future<void> updatePassword({
    required String accessToken,
    required String currentPassword,
    required String newPassword,
  }) async {
    if (failUpdateWithInvalidToken) {
      throw const InvalidTokenException('401 updatePassword');
    }
  }

  @override
  Future<void> logout({required String accessToken}) async {
    lastLogoutToken = accessToken;
  }
}
