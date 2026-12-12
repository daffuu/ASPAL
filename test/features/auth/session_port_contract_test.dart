import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:aspal/core/contracts/contracts.dart';
import 'package:aspal/features/auth/auth_module.dart';

import '../../support/fake_ports.dart';
import '../../support/test_fixtures.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('AuthSessionPortAdapter & AuthModule M1-A Contract Tests', () {
    late FakeApiClient fakeApiClient;
    late AuthRepositoryImpl repository;
    late SessionPort sessionPort;
    late FakeClock clock;
    var tokenSeq = 0;

    Map<String, dynamic> buildTokens({
      String userId = TestFixtures.userAId,
      String email = 'zaki@aspal.id',
      String name = 'Zaki',
    }) {
      tokenSeq++;
      final now = clock.now();
      return {
        'user': {
          'user_id': userId,
          'display_name': name,
          'email': email,
          'created_at': now.toIso8601String(),
          'updated_at': now.toIso8601String(),
        },
        'access_token': 'access-$tokenSeq',
        'refresh_token': 'refresh-$tokenSeq',
        'token_expires_at': now
            .add(const Duration(minutes: 15))
            .toIso8601String(),
        'offline_session_expires_at': now
            .add(const Duration(days: 30))
            .toIso8601String(),
      };
    }

    setUp(() {
      tokenSeq = 0;
      clock = FakeClock(TestFixtures.baseTime);
      FlutterSecureStorage.setMockInitialValues({});
      SharedPreferences.setMockInitialValues({});
      AuthModule.reset();

      fakeApiClient = FakeApiClient();
      fakeApiClient.onRequest = (method, path) {
        if (path == '/auth/login' ||
            path == '/auth/register' ||
            path == '/auth/refresh') {
          return ApiResponse(statusCode: 200, data: buildTokens());
        }
        return const ApiResponse(statusCode: 200, data: {'status': 'ok'});
      };

      final local = AuthLocalDataSourceImpl(
        secureStorageService: SecureStorageService(),
        profileCacheService: ProfileCacheService(),
      );
      repository = AuthRepositoryImpl(
        localDataSource: local,
        remoteDataSource: ApiAuthRemoteDataSource(apiClient: fakeApiClient),
        nowFn: clock.now,
      );
      sessionPort = AuthSessionPortAdapter(repository);
    });

    tearDown(() async {
      await repository.dispose();
      AuthModule.reset();
    });

    test('AuthModule.init dengan apiClient menghubungkan ApiAuthRemoteDataSource dan SessionPort', () async {
      AuthModule.init(apiClient: fakeApiClient);
      final session = await AuthModule.repository.login(
        email: 'zaki@aspal.id',
        password: 'Password123!',
      );
      expect(session.userId, TestFixtures.userAId);
      expect(fakeApiClient.calls, contains('POST /auth/login'));

      final snapshot = await AuthModule.sessionPort.currentSession();
      expect(snapshot, isNotNull);
      expect(snapshot!.userId, TestFixtures.userAId);
      expect(snapshot.sessionGeneration, greaterThanOrEqualTo(1));
    });

    test('SessionPort memancarkan sessionChanges, menaikkan sessionGeneration saat refresh, dan signOut membersihkan sesi', () async {
      final emitted = <SessionSnapshot?>[];
      final sub = sessionPort.sessionChanges.listen(emitted.add);

      await repository.login(email: 'zaki@aspal.id', password: 'Password123!');
      final snap1 = await sessionPort.currentSession();
      expect(snap1, isNotNull);
      expect(snap1!.sessionGeneration, 1);
      expect(await sessionPort.accessToken(), 'access-1');

      final outcome = await sessionPort.refreshSession();
      expect(outcome, RefreshOutcome.valid);

      final snap2 = await sessionPort.currentSession();
      expect(snap2, isNotNull);
      expect(snap2!.sessionGeneration, 2);
      expect(await sessionPort.accessToken(), 'access-2');

      await sessionPort.signOut();
      expect(await sessionPort.currentSession(), isNull);
      expect(await sessionPort.accessToken(), isNull);

      await Future<void>.delayed(Duration.zero);
      await sub.cancel();

      expect(emitted.length, greaterThanOrEqualTo(3));
      expect(emitted.first?.sessionGeneration, 1);
      expect(emitted[1]?.sessionGeneration, 2);
      expect(emitted.last, isNull);
    });

    test('Sesi offline bertahan selama <30 hari walau jaringan gagal refresh, dan berakhir >30 hari', () async {
      await repository.login(email: 'zaki@aspal.id', password: 'Password123!');

      // Maju 20 hari, jaringan offline saat refresh -> transientError, sesi offline tetap valid
      clock.advance(const Duration(days: 20));
      fakeApiClient.nextError = TestFixtures.offlineError;
      expect(await sessionPort.refreshSession(), RefreshOutcome.transientError);

      // Masih offline saat aplikasi dibuka ulang
      fakeApiClient.nextError = TestFixtures.offlineError;
      final restoredOffline = await repository.restoreSession();
      expect(restoredOffline, isNotNull);
      expect(restoredOffline!.userId, TestFixtures.userAId);

      // Maju melewati batas 30 hari -> sesi berakhir
      clock.advance(const Duration(days: 11));
      expect(await sessionPort.refreshSession(), RefreshOutcome.expired);
      expect(await sessionPort.currentSession(), isNull);
    });
  });
}
