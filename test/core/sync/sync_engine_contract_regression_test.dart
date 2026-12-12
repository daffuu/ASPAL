import 'dart:convert';
import 'dart:io';

import 'package:aspal/core/contracts/contracts.dart';
import 'package:aspal/core/database/app_database.dart';
import 'package:aspal/core/network/http_api_client.dart';
import 'package:aspal/core/sync/sync_engine.dart';
import 'package:aspal/features/reports/data/report_local_data_source.dart';
import 'package:aspal/features/reports/data/report_photos.dart';
import 'package:aspal/features/reports/data/report_repository_impl.dart';
import 'package:aspal/features/reports/domain/models/report.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as path;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../support/fake_ports.dart';
import '../../support/test_fixtures.dart';

class _CapturingApiClient implements ApiClient {
  final List<
    ({
      String path,
      Map<String, String> fields,
      String? fileField,
      String? filePath,
    })
  >
  uploads = [];
  ApiResponse Function(String path, Map<String, String> fields)? onUpload;
  ApiFailure? nextError;

  @override
  Future<ApiResponse> request(
    String method,
    String path, {
    Map<String, String>? query,
    Object? body,
    bool auth = true,
    String? accessTokenOverride,
  }) async => const ApiResponse(statusCode: 200);

  @override
  Future<ApiResponse> upload(
    String path, {
    required Map<String, String> fields,
    String? fileFieldName,
    String? filePath,
    bool auth = true,
  }) async {
    uploads.add((
      path: path,
      fields: fields,
      fileField: fileFieldName,
      filePath: filePath,
    ));
    final err = nextError;
    if (err != null) {
      nextError = null;
      throw err;
    }
    if (onUpload != null) return onUpload!(path, fields);
    return const ApiResponse(statusCode: 201);
  }
}

class _FakeAuth extends Fake implements TokenProvider {
  @override
  Future<String?> getUserId() async => TestFixtures.userAId;
}

void main() {
  sqfliteFfiInit();

  test('SyncEngine mengirim multipart field data JSON ke /reports dan /reports/{id}/followups serta memetakan receipt server', () async {
    final clock = FakeClock(TestFixtures.baseTime);
    final session = FakeSessionPort(
      initialSession: TestFixtures.sessionUserA(),
    );
    final api = _CapturingApiClient();
    api.onUpload = (reqPath, fields) {
      final decoded = jsonDecode(fields['data']!) as Map<String, dynamic>;
      if (reqPath == '/reports') {
        expect(decoded['report_id'], TestFixtures.reportPendingUuid);
        expect(decoded['gps_accuracy'], 4.2);
        expect(decoded['created_at'], endsWith('Z'));
        return const ApiResponse(
          statusCode: 201,
          data: {
            'report_id': TestFixtures.reportPendingUuid,
            'server_report_id': 'srv-rpt-900',
            'synced_at': '2026-12-10T10:05:00Z',
            'photo_remote_url': '/api/v1/media/m-1',
            'thumbnail_url': '/api/v1/media/t-1',
            'road_condition': 'MASIH_RUSAK',
          },
        );
      }
      expect(reqPath, '/reports/srv-rpt-100/followups');
      expect(decoded['followup_id'], TestFixtures.followupUuid);
      expect(decoded['server_report_id'], 'srv-rpt-100');
      return const ApiResponse(
        statusCode: 201,
        data: {
          'followup_id': TestFixtures.followupUuid,
          'server_followup_id': 'srv-fup-901',
          'server_report_id': 'srv-rpt-100',
          'synced_at': '2026-12-10T10:06:00Z',
          'road_condition': 'SEDANG_DIPERBAIKI',
        },
      );
    };
    final conn = FakeConnectivityPort(initialReachable: true);

    final reportItem = QueueItem(
      kind: SyncKind.report,
      clientUuid: TestFixtures.reportPendingUuid,
      userId: TestFixtures.userAId,
      syncStatus: SyncStatus.menungguSinyal,
      photoPath: '/tmp/report.jpg',
      payload: {
        'report_id': TestFixtures.reportPendingUuid,
        'category': 'Lubang',
        'severity': 'Sedang',
        'latitude': -6.2,
        'longitude': 106.8,
        'gps_accuracy': 4.2,
        'gps_source': 'camera',
        'created_at': '2026-12-10T10:00:00.000Z',
      },
    );
    final followupNoPhoto = QueueItem(
      kind: SyncKind.followup,
      clientUuid: TestFixtures.followupUuid,
      userId: TestFixtures.userAId,
      syncStatus: SyncStatus.menungguSinyal,
      photoPath: null,
      payload: {
        'followup_id': TestFixtures.followupUuid,
        'server_report_id': 'srv-rpt-100',
        'road_condition': 'SEDANG_DIPERBAIKI',
        'created_at': '2026-12-10T10:01:00.000Z',
      },
    );

    final reportAdapter = FakeQueueAdapter(
      SyncKind.report,
      initialItems: [reportItem],
    );
    final followupAdapter = FakeQueueAdapter(
      SyncKind.followup,
      initialItems: [followupNoPhoto],
    );
    final engine = SyncEngine(
      sessionPort: session,
      apiClient: api,
      connectivityPort: conn,
      adapters: [reportAdapter, followupAdapter],
      clock: clock.now,
    );

    await engine.trigger(TestFixtures.userAId);

    expect(api.uploads, hasLength(2));
    expect(api.uploads[0].fileField, 'photo');
    expect(api.uploads[0].filePath, '/tmp/report.jpg');
    expect(api.uploads[1].fileField, isNull);
    expect(api.uploads[1].filePath, isNull);

    final rReceipt = reportAdapter.receipts[TestFixtures.reportPendingUuid]!;
    expect(rReceipt.serverId, 'srv-rpt-900');
    expect(rReceipt.photoRemoteUrl, '/api/v1/media/m-1');
    expect(rReceipt.thumbnailUrl, '/api/v1/media/t-1');
    expect(rReceipt.syncedAt, DateTime.utc(2026, 12, 10, 10, 5));

    final fReceipt = followupAdapter.receipts[TestFixtures.followupUuid]!;
    expect(fReceipt.serverId, 'srv-fup-901');
    expect(fReceipt.roadCondition, 'SEDANG_DIPERBAIKI');

    await engine.dispose();
    await conn.dispose();
    await session.dispose();
  });

  test('SyncEngine menolak receipt tanpa server ID atau UUID tidak cocok tanpa menandai TERKIRIM', () async {
    final clock = FakeClock(TestFixtures.baseTime);
    final session = FakeSessionPort(
      initialSession: TestFixtures.sessionUserA(),
    );
    final api = _CapturingApiClient()
      ..onUpload = (_, _) => const ApiResponse(
        statusCode: 201,
        data: {'report_id': TestFixtures.reportPendingUuid},
      );
    final conn = FakeConnectivityPort(initialReachable: true);
    final adapter = FakeQueueAdapter(
      SyncKind.report,
      initialItems: [TestFixtures.validReportQueueItem()],
    );
    final engine = SyncEngine(
      sessionPort: session,
      apiClient: api,
      connectivityPort: conn,
      adapters: [adapter],
      clock: clock.now,
    );

    await engine.trigger(TestFixtures.userAId);

    final item = adapter.get(TestFixtures.reportPendingUuid)!;
    expect(item.syncStatus, SyncStatus.gagalTerkirim);
    expect(adapter.receipts[TestFixtures.reportPendingUuid], isNull);

    await engine.dispose();
    await conn.dispose();
    await session.dispose();
  });

  test('HttpApiClient memetakan HTTP 408 dan Retry-After; SyncEngine menghormati Retry-After dan menjaga UUID saat retry', () async {
    final clock = FakeClock(TestFixtures.baseTime);
    final session = FakeSessionPort(
      initialSession: TestFixtures.sessionUserA(),
    );
    var callCount = 0;
    final mockHttp = MockClient((req) async {
      callCount++;
      if (callCount == 1) {
        return http.Response(
          jsonEncode({'code': 'REQUEST_TIMEOUT', 'message': 'Timeout'}),
          408,
        );
      }
      return http.Response(
        jsonEncode({'code': 'RATE_LIMITED', 'message': 'Tunggu'}),
        429,
        headers: {'retry-after': '120'},
      );
    });

    final client = HttpApiClient(
      baseUrl: 'https://api.example.test/api/v1',
      sessionPort: session,
      httpClient: mockHttp,
    );

    await expectLater(
      client.request('GET', '/reports'),
      throwsA(
        isA<ApiFailure>()
            .having((e) => e.isTransient, 'transient', isTrue)
            .having((e) => e.httpStatus, 'httpStatus', 408),
      ),
    );
    await expectLater(
      client.request('GET', '/reports'),
      throwsA(
        isA<ApiFailure>()
            .having((e) => e.isTransient, 'transient', isTrue)
            .having((e) => e.httpStatus, 'httpStatus', 429)
            .having(
              (e) => e.retryAfter,
              'retryAfter',
              const Duration(seconds: 120),
            ),
      ),
    );

    final api = _CapturingApiClient()
      ..nextError = const ApiFailure(
        code: 'RATE_LIMITED',
        message: 'Tunggu',
        kind: ApiFailureKind.transient,
        httpStatus: 429,
        retryAfter: Duration(seconds: 120),
      );
    final conn = FakeConnectivityPort(initialReachable: true);
    final adapter = FakeQueueAdapter(
      SyncKind.report,
      initialItems: [TestFixtures.validReportQueueItem()],
    );
    final engine = SyncEngine(
      sessionPort: session,
      apiClient: api,
      connectivityPort: conn,
      adapters: [adapter],
      clock: clock.now,
    );

    await engine.trigger(TestFixtures.userAId);
    final item = adapter.get(TestFixtures.reportPendingUuid)!;
    expect(item.syncStatus, SyncStatus.menungguSinyal);
    expect(item.retryCount, 1);
    expect(
      item.nextRetryAt,
      TestFixtures.baseTime.add(const Duration(seconds: 120)),
    );
    expect(
      jsonDecode(api.uploads.single.fields['data']!)['report_id'],
      TestFixtures.reportPendingUuid,
    );

    await engine.dispose();
    await conn.dispose();
    await session.dispose();
  });

  test('ReportRepositoryImpl.submitReport memicu SyncPort.trigger setelah masuk antrean', () async {
    final dir = await Directory.systemTemp.createTemp('aspal_submit_sync_');
    final db = AppDatabase(
      factory: databaseFactoryFfi,
      filePath: path.join(dir.path, 'submit.db'),
    );
    final sync = FakeSyncPort();
    final repo = ReportRepositoryImpl(
      ReportLocalDataSource(
        db,
        photos: ReportPhotos(supportDirectory: () async => dir),
      ),
      _FakeAuth(),
      sync: sync,
    );
    addTearDown(() async {
      await sync.dispose();
      await db.close();
      await dir.delete(recursive: true);
    });

    await repo.submitReport(
      const ReportContent(
        category: 'Lubang',
        latitude: -6.2,
        longitude: 106.8,
        gpsSource: 'camera',
        photoLocalPath: '/tmp/a.photo',
        photoSizeBytes: 1024,
      ),
    );

    expect(sync.triggeredUsers, [TestFixtures.userAId]);
  });
}
