import 'package:aspal/core/contracts/contracts.dart';
import 'package:aspal/core/network/http_api_client.dart';
import 'package:aspal/core/network/server_connectivity_service.dart';
import 'package:aspal/core/sync/sync_orchestrator.dart';
import 'package:aspal/features/auth/data/datasources/api_auth_remote_data_source.dart';
import 'package:aspal/features/auth/data/datasources/auth_local_data_source.dart';
import 'package:aspal/features/auth/data/repositories/auth_repository_impl.dart';
import 'package:aspal/features/auth/data/services/profile_cache_service.dart';
import 'package:aspal/features/auth/data/services/secure_storage_service.dart';
import 'package:aspal/features/auth/domain/models/auth_session.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../support/fake_ports.dart';

class _StableNetwork extends Fake implements Connectivity {
  @override
  Future<List<ConnectivityResult>> checkConnectivity() async => [
    ConnectivityResult.wifi,
  ];
  @override
  Stream<List<ConnectivityResult>> get onConnectivityChanged =>
      const Stream.empty();
}

class _NoopNotificationService extends Fake implements NotificationService {
  @override
  Future<bool> showSyncBatchNotification({
    required String title,
    required String body,
    String? payload,
  }) async => true;
}

void main() {
  test(
    'server recovery reaches both listeners without a network event',
    () async {
      final api = FakeApiClient();
      var status = 503;
      api.onRequest = (_, _) => ApiResponse(statusCode: status);
      final service = ServerConnectivityService(
        apiClient: api,
        connectivity: _StableNetwork(),
        recheckInterval: const Duration(milliseconds: 30),
      );
      final ui = <bool>[];
      final sync = <bool>[];
      final first = service.reachabilityChanges.listen(ui.add);
      final second = service.reachabilityChanges.listen(sync.add);
      await service.reachabilityChanges.firstWhere((online) => !online);
      status = 200;
      await service.reachabilityChanges
          .firstWhere((online) => online)
          .timeout(const Duration(seconds: 3));
      expect(ui, [false, true]);
      expect(sync, ui);
      expect(api.calls.length, greaterThanOrEqualTo(2));
      await first.cancel();
      await second.cancel();
      final calls = api.calls.length;
      await Future<void>.delayed(const Duration(milliseconds: 75));
      expect(api.calls.length, calls);
    },
  );

  test('logout sends captured bearer while session port is guarded', () async {
    var requests = 0;
    final client = HttpApiClient(
      baseUrl: 'http://localhost:8000/api/v1',
      sessionPort: FakeSessionPort(),
      httpClient: MockClient((request) async {
        expect(request.headers['Authorization'], 'Bearer test-session');
        expect(request.url.path, '/api/v1/auth/logout');
        requests++;
        return http.Response('{}', 200);
      }),
    );
    await ApiAuthRemoteDataSource(apiClient: client)
        .logout(accessToken: 'test-session');
    expect(requests, 1);
  });

  test('offline recheck interval detects server recovery faster and triggers SyncOrchestrator', () async {
    final api = FakeApiClient();
    var reachable = false;
    api.onRequest = (_, _) => ApiResponse(statusCode: reachable ? 200 : 503);
    final service = ServerConnectivityService(
      apiClient: api,
      connectivity: _StableNetwork(),
      recheckInterval: const Duration(seconds: 30),
      offlineRecheckInterval: const Duration(milliseconds: 25),
    );
    final syncPort = FakeSyncPort();
    final sessionPort = FakeSessionPort(
      initialSession: SessionSnapshot(
        userId: 'user-1',
        accessTokenExpiresAt: DateTime.now().toUtc().add(
          const Duration(minutes: 10),
        ),
        offlineSessionExpiresAt: DateTime.now().toUtc().add(
          const Duration(days: 30),
        ),
        sessionGeneration: 1,
      ),
    );
    final orchestrator = SyncOrchestrator(
      syncPort: syncPort,
      connectivityPort: service,
      sessionPort: sessionPort,
      notificationService: _NoopNotificationService(),
      debounceDuration: const Duration(milliseconds: 10),
    );
    orchestrator.start();
    await service.reachabilityChanges.firstWhere((online) => !online);
    reachable = true;
    await service.reachabilityChanges
        .firstWhere((online) => online)
        .timeout(const Duration(seconds: 2));
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(syncPort.triggeredUsers, contains('user-1'));
    await orchestrator.dispose();
    await sessionPort.dispose();
  });

  test('logout refreshes expired access token before calling /auth/logout', () async {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    final local = AuthLocalDataSourceImpl(
      secureStorageService: SecureStorageService(),
      profileCacheService: ProfileCacheService(),
    );
    final now = DateTime.now().toUtc();
    await local.saveSession(
      AuthSession(
        userId: 'user-1',
        displayName: 'User One',
        email: 'user1@aspal.id',
        accessToken: 'expired-access',
        refreshToken: 'valid-refresh',
        tokenExpiresAt: now.subtract(const Duration(minutes: 5)),
        loggedInAt: now.subtract(const Duration(minutes: 20)),
        offlineSessionExpiresAt: now.add(const Duration(days: 29)),
      ),
    );

    final calls = <String>[];
    final client = HttpApiClient(
      baseUrl: 'http://localhost:8000/api/v1',
      sessionPort: FakeSessionPort(),
      httpClient: MockClient((request) async {
        calls.add('${request.method} ${request.url.path}');
        if (request.url.path == '/api/v1/auth/refresh') {
          return http.Response(
            '{"user":{"user_id":"user-1","display_name":"User One","email":"user1@aspal.id"},"access_token":"fresh-access","refresh_token":"rotated-refresh","token_expires_at":"${now.add(const Duration(minutes: 15)).toIso8601String()}","offline_session_expires_at":"${now.add(const Duration(days: 30)).toIso8601String()}"}',
            200,
          );
        }
        if (request.url.path == '/api/v1/auth/logout') {
          expect(request.headers['Authorization'], 'Bearer fresh-access');
          return http.Response('{"message":"Logout berhasil."}', 200);
        }
        return http.Response('{}', 404);
      }),
    );

    final repo = AuthRepositoryImpl(
      localDataSource: local,
      remoteDataSource: ApiAuthRemoteDataSource(apiClient: client),
    );

    final result = await repo.logout();
    expect(result.isLocalCleared, isTrue);
    expect(result.isServerNotified, isTrue);
    expect(await local.getSession(), isNull);
    expect(calls, ['POST /api/v1/auth/refresh', 'POST /api/v1/auth/logout']);
  });
}
