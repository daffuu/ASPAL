import 'package:flutter_test/flutter_test.dart';

import 'package:aspal/core/contracts/contracts.dart';
import 'package:aspal/features/auth/data/datasources/api_auth_remote_data_source.dart';
import 'package:aspal/features/auth/data/datasources/auth_remote_data_source.dart';

import '../../support/fake_ports.dart';
import '../../support/test_fixtures.dart';

void main() {
  group('ApiAuthRemoteDataSource (M1-A)', () {
    late FakeApiClient fakeApiClient;
    late ApiAuthRemoteDataSource dataSource;

    Map<String, dynamic> authPayload({
      String userId = TestFixtures.userAId,
      String email = 'zaki@aspal.id',
      String displayName = 'Zaki Alfurqani',
      String accessToken = 'jwt-access-001',
      String refreshToken = 'refresh-token-001',
    }) {
      return {
        'user': {
          'user_id': userId,
          'display_name': displayName,
          'email': email,
          'created_at': '2026-12-11T10:00:00Z',
          'updated_at': '2026-12-11T10:00:00Z',
        },
        'access_token': accessToken,
        'refresh_token': refreshToken,
        'token_expires_at': '2026-12-11T10:15:00Z',
        'offline_session_expires_at': '2027-01-10T10:00:00Z',
      };
    }

    setUp(() {
      fakeApiClient = FakeApiClient();
      dataSource = ApiAuthRemoteDataSource(apiClient: fakeApiClient);
    });

    test(
      'register memanggil POST /auth/register dan memetakan AuthRemoteResponse',
      () async {
        fakeApiClient.onRequest = (method, path) {
          expect(method, 'POST');
          expect(path, '/auth/register');
          return ApiResponse(statusCode: 201, data: authPayload());
        };

        final res = await dataSource.register(
          name: 'Zaki Alfurqani',
          email: 'Zaki@Aspal.ID',
          password: 'Password123!',
        );

        expect(res.user.userId, TestFixtures.userAId);
        expect(res.user.email, 'zaki@aspal.id');
        expect(res.accessToken, 'jwt-access-001');
        expect(res.refreshToken, 'refresh-token-001');
        expect(fakeApiClient.calls, ['POST /auth/register']);
      },
    );

    test('register 409 dipetakan ke DuplicateEmailException', () async {
      fakeApiClient.nextError = const ApiFailure(
        code: 'DUPLICATE_EMAIL',
        message: 'Email sudah terdaftar.',
        kind: ApiFailureKind.permanent,
        httpStatus: 409,
      );

      await expectLater(
        dataSource.register(
          name: 'Zaki',
          email: 'zaki@aspal.id',
          password: 'Password123!',
        ),
        throwsA(isA<DuplicateEmailException>()),
      );
    });

    test('login 401 dipetakan ke InvalidCredentialsException', () async {
      fakeApiClient.nextError = const ApiFailure(
        code: 'INVALID_CREDENTIALS',
        message: 'Email atau kata sandi tidak sesuai.',
        kind: ApiFailureKind.permanent,
        httpStatus: 401,
      );

      await expectLater(
        dataSource.login(email: 'zaki@aspal.id', password: 'salah'),
        throwsA(isA<InvalidCredentialsException>()),
      );
    });

    test('refreshToken, getProfile, updateProfile, updatePassword, logout mengikuti path OpenAPI v1', () async {
      fakeApiClient.onRequest = (method, path) {
        if (method == 'POST' && path == '/auth/refresh') {
          return ApiResponse(
            statusCode: 200,
            data: authPayload(
              accessToken: 'jwt-access-002',
              refreshToken: 'refresh-token-002',
            ),
          );
        }
        if ((method == 'GET' || method == 'PATCH') && path == '/auth/me') {
          return ApiResponse(
            statusCode: 200,
            data: {
              'user_id': TestFixtures.userAId,
              'display_name': method == 'PATCH' ? 'Zaki Baru' : 'Zaki',
              'email': 'zaki@aspal.id',
              'created_at': '2026-12-11T10:00:00Z',
              'updated_at': '2026-12-11T10:05:00Z',
            },
          );
        }
        return const ApiResponse(statusCode: 200, data: {'status': 'ok'});
      };

      final refreshed = await dataSource.refreshToken(
        refreshToken: 'refresh-token-001',
      );
      expect(refreshed.accessToken, 'jwt-access-002');

      final profile = await dataSource.getProfile(
        accessToken: 'jwt-access-002',
      );
      expect(profile.userId, TestFixtures.userAId);

      final updated = await dataSource.updateProfile(
        accessToken: 'jwt-access-002',
        displayName: 'Zaki Baru',
      );
      expect(updated.displayName, 'Zaki Baru');

      await dataSource.updatePassword(
        accessToken: 'jwt-access-002',
        currentPassword: 'Password123!',
        newPassword: 'PasswordBaru123!',
      );
      await dataSource.logout(accessToken: 'jwt-access-002');

      expect(fakeApiClient.calls, [
        'POST /auth/refresh',
        'GET /auth/me',
        'PATCH /auth/me',
        'PATCH /auth/password',
        'POST /auth/logout',
      ]);
    });

    test('error jaringan, 503, dan 401 refresh dipetakan ke exception domain yang tepat', () async {
      fakeApiClient.nextError = TestFixtures.offlineError;
      await expectLater(
        dataSource.login(email: 'zaki@aspal.id', password: 'Password123!'),
        throwsA(isA<NetworkException>()),
      );

      fakeApiClient.nextError = TestFixtures.serverUnavailable503;
      await expectLater(
        dataSource.refreshToken(refreshToken: 'r-1'),
        throwsA(isA<ServerException>()),
      );

      fakeApiClient.nextError = TestFixtures.unauthorized401;
      await expectLater(
        dataSource.refreshToken(refreshToken: 'r-1'),
        throwsA(isA<InvalidTokenException>()),
      );

      fakeApiClient.nextError = const ApiFailure(
        code: 'INVALID_CURRENT_PASSWORD',
        message: 'Kata sandi lama tidak sesuai.',
        kind: ApiFailureKind.permanent,
        httpStatus: 400,
      );
      await expectLater(
        dataSource.updatePassword(
          accessToken: 't',
          currentPassword: 'old',
          newPassword: 'newpassword123',
        ),
        throwsA(isA<InvalidCurrentPasswordException>()),
      );
    });
  });
}
