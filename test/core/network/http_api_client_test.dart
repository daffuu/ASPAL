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
      final fakeApi = FakeApiClient()
        ..onRequest = (_, _) =>
            const ApiResponse(statusCode: 200, data: {'status': 'ok'});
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
      await service.dispose();
      await fakeConn.dispose();
    },
  );

  test('P2-15: ServerConnectivityService menolak captive portal 200 HTML dan JSON tanpa status ok', () async {
    final session = FakeSessionPort();
    var returnHtml = true;
    final mockHttp = MockClient((req) async {
      if (returnHtml) {
        return http.Response('<html><body>Login WiFi</body></html>', 200);
      }
      return http.Response(jsonEncode({'portal': true}), 200);
    });
    final api = HttpApiClient(
      baseUrl: 'https://api.example.test/api/v1',
      sessionPort: session,
      httpClient: mockHttp,
    );
    final fakeConn = _FakeConnectivity([ConnectivityResult.wifi]);
    final service = ServerConnectivityService(
      apiClient: api,
      connectivity: fakeConn,
    );

    expect(await service.isServerReachable(), isFalse);
    returnHtml = false;
    expect(await service.isServerReachable(), isFalse);

    await service.dispose();
    await fakeConn.dispose();
    await session.dispose();
  });

  test('P2-15: multiple subscriber reachabilityChanges berbagi 1 probe /health dan membuang hasil probe basi', () async {
    final probeCompleter = Completer<ApiResponse>();
    var probeCount = 0;
    final api = _AsyncHealthApiClient(
      onHealth: () {
        probeCount++;
        if (probeCount == 1) {
          return Future.value(
            const ApiResponse(statusCode: 200, data: {'status': 'ok'}),
          );
        }
        return probeCompleter.future;
      },
    );
    final fakeConn = _FakeConnectivity([ConnectivityResult.none]);
    final service = ServerConnectivityService(
      apiClient: api,
      connectivity: fakeConn,
    );

    final eventsA = <bool>[];
    final eventsB = <bool>[];
    final subA = service.reachabilityChanges.listen(eventsA.add);
    final subB = service.reachabilityChanges.listen(eventsB.add);

    // Satu perubahan konektivitas hanya memicu tepat 1 probe /health meski ada 2 subscriber.
    fakeConn.emit([ConnectivityResult.wifi]);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(probeCount, 1);
    expect(eventsA, [true]);
    expect(eventsB, [true]);

    // Probe ke-2 lambat lalu jaringan terputus -> hasil basi true HARUS dibuang.
    fakeConn.emit([ConnectivityResult.mobile]);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(probeCount, 2);

    fakeConn.emit([ConnectivityResult.none]);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(eventsA, [true, false]);

    probeCompleter.complete(
      const ApiResponse(statusCode: 200, data: {'status': 'ok'}),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(eventsA, [true, false]);
    expect(eventsB, [true, false]);
    expect(service.lastKnownReachable, isFalse);

    await subA.cancel();
    await subB.cancel();
    await service.dispose();
    await fakeConn.dispose();
  });

  test('P2-16: HttpApiClient me-refresh sesi sebelum mengirim saat token null dan memetakan transientError ke NO_NETWORK', () async {
    final session = _NullThenRefreshedSessionPort();
    var httpCalls = 0;
    final mockHttp = MockClient((req) async {
      httpCalls++;
      expect(req.headers['Authorization'], 'Bearer fresh-refreshed-tok');
      return http.Response(jsonEncode({'ok': true}), 200);
    });
    final client = HttpApiClient(
      baseUrl: 'https://api.example.test/api/v1',
      sessionPort: session,
      httpClient: mockHttp,
    );

    final res = await client.request('GET', '/reports/mine');
    expect(res.statusCode, 200);
    expect(session.refreshCalls, 1);
    expect(httpCalls, 1);

    // Jika token null dan refresh gagal sementara -> NO_NETWORK tanpa mengirim request tanpa auth.
    final offlineSession = _NullThenRefreshedSessionPort(
      refreshOutcome: RefreshOutcome.transientError,
    );
    var offlineHttpCalls = 0;
    final offlineClient = HttpApiClient(
      baseUrl: 'https://api.example.test/api/v1',
      sessionPort: offlineSession,
      httpClient: MockClient((_) async {
        offlineHttpCalls++;
        return http.Response('', 200);
      }),
    );
    await expectLater(
      offlineClient.request('POST', '/reports'),
      throwsA(
        isA<ApiFailure>()
            .having((e) => e.code, 'code', 'NO_NETWORK')
            .having((e) => e.isTransient, 'isTransient', isTrue),
      ),
    );
    expect(offlineHttpCalls, 0);

    await session.dispose();
    await offlineSession.dispose();
  });
}

class _AsyncHealthApiClient extends FakeApiClient {
  _AsyncHealthApiClient({required this.onHealth});

  final Future<ApiResponse> Function() onHealth;

  @override
  Future<ApiResponse> request(
    String method,
    String path, {
    Map<String, String>? query,
    Object? body,
    Map<String, String>? headers,
    bool auth = true,
  }) async {
    calls.add('$method $path');
    return onHealth();
  }
}

class _NullThenRefreshedSessionPort extends FakeSessionPort {
  _NullThenRefreshedSessionPort({super.refreshOutcome = RefreshOutcome.valid})
    : super(initialSession: TestFixtures.sessionUserA(), tokenValue: null);

  int refreshCalls = 0;

  @override
  Future<RefreshOutcome> refreshSession() async {
    refreshCalls++;
    if (refreshOutcome == RefreshOutcome.valid) {
      tokenValue = 'fresh-refreshed-tok';
    }
    return super.refreshSession();
  }
}
