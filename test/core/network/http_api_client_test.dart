import 'dart:async';
import 'dart:convert';

import 'package:aspal/core/contracts/contracts.dart';
import 'package:aspal/core/network/http_api_client.dart';
import 'package:aspal/core/network/server_connectivity_service.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import '../../support/fake_ports.dart';
import '../../support/test_fixtures.dart';

class _FakeConnectivity implements Connectivity {
  _FakeConnectivity(this.results);
  List<ConnectivityResult> results;
  final _controller = StreamController<List<ConnectivityResult>>.broadcast();

  @override
  Future<List<ConnectivityResult>> checkConnectivity() async => results;

  @override
  Stream<List<ConnectivityResult>> get onConnectivityChanged =>
      _controller.stream;

  void emit(List<ConnectivityResult> next) {
    results = next;
    _controller.add(next);
  }

  Future<void> dispose() => _controller.close();
}

void main() {
  test(
    'HttpApiClient menyertakan Bearer token dan memetakan JSON sukses',
    () async {
      final session = FakeSessionPort(
        initialSession: TestFixtures.sessionUserA(),
        tokenValue: 'tok-abc',
      );
      final mockHttp = MockClient((req) async {
        expect(req.headers['Authorization'], 'Bearer tok-abc');
        return http.Response(jsonEncode({'status': 'ok'}), 200);
      });

      final client = HttpApiClient(
        baseUrl: 'https://api.example.test/api/v1',
        sessionPort: session,
        httpClient: mockHttp,
      );
      final res = await client.request('GET', '/health');
      expect(res.statusCode, 200);
      expect(res.data?['status'], 'ok');
      await session.dispose();
    },
  );

  test(
    'HttpApiClient melakukan refresh 401 sekali dan mengulang request',
    () async {
      final session = FakeSessionPort(
        initialSession: TestFixtures.sessionUserA(),
        tokenValue: 'expired-tok',
        refreshOutcome: RefreshOutcome.valid,
      );
      var calls = 0;
      final mockHttp = MockClient((req) async {
        calls++;
        if (calls == 1) {
          return http.Response(jsonEncode({'code': 'AUTH_EXPIRED'}), 401);
        }
        expect(req.headers['Authorization'], 'Bearer expired-tok');
        return http.Response(jsonEncode({'ok': true}), 200);
      });

      final client = HttpApiClient(
        baseUrl: 'https://api.example.test/api/v1',
        sessionPort: session,
        httpClient: mockHttp,
      );
      final res = await client.request('GET', '/reports/mine');
      expect(res.statusCode, 200);
      expect(calls, 2);
      expect((await session.currentSession())?.sessionGeneration, 2);
      await session.dispose();
    },
  );

  test(
    'HttpApiClient memetakan 401 refresh expired, 409 permanent, 503 transient',
    () async {
      final session = FakeSessionPort(
        initialSession: TestFixtures.sessionUserA(),
        refreshOutcome: RefreshOutcome.expired,
      );
      final mockHttp = MockClient((req) async {
        if (req.url.path.endsWith('/401')) {
          return http.Response('', 401);
        }
        if (req.url.path.endsWith('/409')) {
          return http.Response(
            jsonEncode({'code': 'DUPLICATE_CONFLICT', 'message': 'Konflik'}),
            409,
          );
        }
        return http.Response(
          jsonEncode({'code': 'SERVER_UNAVAILABLE', 'message': 'Sibuk'}),
          503,
        );
      });

      final client = HttpApiClient(
        baseUrl: 'https://api.example.test/api/v1',
        sessionPort: session,
        httpClient: mockHttp,
      );

      await expectLater(
        client.request('GET', '/401'),
        throwsA(
          isA<ApiFailure>().having(
            (e) => e.isSessionExpired,
            'sessionExpired',
            isTrue,
          ),
        ),
      );
      await expectLater(
        client.request('POST', '/409'),
        throwsA(
          isA<ApiFailure>().having((e) => e.isPermanent, 'permanent', isTrue),
        ),
      );
      await expectLater(
        client.request('GET', '/503'),
        throwsA(
          isA<ApiFailure>().having((e) => e.isTransient, 'transient', isTrue),
        ),
      );
      await session.dispose();
    },
  );

  test(
    'ServerConnectivityService menguji /health, bukan sekadar Wi-Fi',
    () async {
      final fakeApi = FakeApiClient();
      final fakeConn = _FakeConnectivity([ConnectivityResult.wifi]);
      final service = ServerConnectivityService(
        apiClient: fakeApi,
        connectivity: fakeConn,
      );

      expect(await service.isServerReachable(), isTrue);

      fakeApi.nextError = TestFixtures.serverUnavailable503;
      expect(await service.isServerReachable(), isFalse);

      fakeConn.results = [ConnectivityResult.none];
      expect(await service.isServerReachable(), isFalse);
      await fakeConn.dispose();
    },
  );
}
