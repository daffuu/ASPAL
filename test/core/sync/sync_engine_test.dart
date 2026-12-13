import 'dart:async';
import 'dart:convert';

import 'package:aspal/core/contracts/contracts.dart';
import 'package:aspal/core/sync/sync_engine.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/fake_ports.dart';
import '../../support/test_fixtures.dart';

void main() {
  test('SyncEngine memproses report dan followup sukses dengan format multipart data JSON dan receipt akurat', () async {
    final clock = FakeClock(TestFixtures.baseTime);
    final session = FakeSessionPort(
      initialSession: TestFixtures.sessionUserA(),
    );
    final api = FakeApiClient();
    final uploaded = <String, Map<String, String>>{};
    api.onUpload = (path, fields) {
      uploaded[path] = fields;
      final body = jsonDecode(fields['data']!) as Map<String, dynamic>;
      if (path == '/reports') {
        expect(body['report_id'], TestFixtures.reportPendingUuid);
        return const ApiResponse(
          statusCode: 201,
          data: {
            'server_report_id': 'srv-rpt-100',
            'synced_at': '2026-12-11T12:05:00Z',
            'road_condition': 'MASIH_RUSAK',
          },
        );
      }
      expect(path, '/reports/srv-rpt-001/followups');
      expect(body['followup_id'], TestFixtures.followupUuid);
      return const ApiResponse(
        statusCode: 201,
        data: {
          'server_report_id': 'srv-rpt-001',
          'server_followup_id': 'srv-fup-200',
          'synced_at': '2026-12-11T12:06:00Z',
          'road_condition': 'SEDANG_DIPERBAIKI',
        },
      );
    };
    final conn = FakeConnectivityPort(initialReachable: true);
    final reportAdapter = FakeQueueAdapter(
      SyncKind.report,
      initialItems: [TestFixtures.validReportQueueItem()],
    );
    final followupAdapter = FakeQueueAdapter(
      SyncKind.followup,
      initialItems: [
        TestFixtures.validFollowupQueueItem(userId: TestFixtures.userAId),
      ],
    );

    final engine = SyncEngine(
      sessionPort: session,
      apiClient: api,
      connectivityPort: conn,
      adapters: [reportAdapter, followupAdapter],
      scheduleForegroundRetries: false,
      clock: clock.now,
    );

    await engine.trigger(TestFixtures.userAId);

    expect(
      reportAdapter.get(TestFixtures.reportPendingUuid)?.syncStatus,
      SyncStatus.terkirim,
    );
    expect(
      reportAdapter.receipts[TestFixtures.reportPendingUuid]?.serverId,
      'srv-rpt-100',
    );
    expect(
      followupAdapter.get(TestFixtures.followupUuid)?.syncStatus,
      SyncStatus.terkirim,
    );
    expect(
      followupAdapter.receipts[TestFixtures.followupUuid]?.serverId,
      'srv-fup-200',
    );
    expect(
      followupAdapter.receipts[TestFixtures.followupUuid]?.syncedAt,
      DateTime.utc(2026, 12, 11, 12, 6, 0),
    );
    expect(
      uploaded.keys,
      containsAll(['/reports', '/reports/srv-rpt-001/followups']),
    );

    await engine.dispose();
    await conn.dispose();
    await session.dispose();
  });

  test('SyncEngine retry 3 kali dengan backoff 30s dan 60s lalu GAGAL_TERKIRIM, dan retry manual memulihkan item', () async {
    final clock = FakeClock(TestFixtures.baseTime);
    final session = FakeSessionPort(
      initialSession: TestFixtures.sessionUserA(),
    );
    final api = FakeApiClient();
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
      scheduleForegroundRetries: false,
      clock: clock.now,
    );

    // Percobaan 1 gagal sementara -> backoff 30 detik
    api.nextError = TestFixtures.serverUnavailable503;
    await engine.trigger(TestFixtures.userAId);
    var item = adapter.get(TestFixtures.reportPendingUuid)!;
    expect(item.syncStatus, SyncStatus.menungguSinyal);
    expect(item.retryCount, 1);
    expect(
      item.nextRetryAt,
      TestFixtures.baseTime.add(const Duration(seconds: 30)),
    );

    // Percobaan 2 gagal sementara -> backoff 60 detik
    clock.advance(const Duration(seconds: 30));
    api.nextError = TestFixtures.networkTimeout;
    await engine.trigger(TestFixtures.userAId);
    item = adapter.get(TestFixtures.reportPendingUuid)!;
    expect(item.syncStatus, SyncStatus.menungguSinyal);
    expect(item.retryCount, 2);
    expect(
      item.nextRetryAt,
      TestFixtures.baseTime.add(const Duration(seconds: 90)),
    );

    // Percobaan 3 gagal sementara -> GAGAL_TERKIRIM
    clock.advance(const Duration(seconds: 60));
    api.nextError = TestFixtures.serverUnavailable503;
    await engine.trigger(TestFixtures.userAId);
    item = adapter.get(TestFixtures.reportPendingUuid)!;
    expect(item.syncStatus, SyncStatus.gagalTerkirim);
    expect(item.retryCount, 3);

    // Manual retry -> reset ke MENUNGGU_SINYAL dan kirim sukses
    api.onUpload = (_, _) => const ApiResponse(
      statusCode: 201,
      data: {'server_report_id': 'srv-rpt-retry'},
    );
    await engine.retry(SyncKind.report, TestFixtures.reportPendingUuid);
    item = adapter.get(TestFixtures.reportPendingUuid)!;
    expect(item.syncStatus, SyncStatus.terkirim);

    await engine.dispose();
    await conn.dispose();
    await session.dispose();
  });

  test('SyncEngine permanent error langsung gagal; sessionExpired release tanpa kurangi retry', () async {
    final clock = FakeClock(TestFixtures.baseTime);
    final session = FakeSessionPort(
      initialSession: TestFixtures.sessionUserA(),
    );
    final api = FakeApiClient();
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
      scheduleForegroundRetries: false,
      clock: clock.now,
    );

    api.nextError = TestFixtures.unauthorized401;
    await engine.trigger(TestFixtures.userAId);
    var item = adapter.get(TestFixtures.reportPendingUuid)!;
    expect(item.syncStatus, SyncStatus.menungguSinyal);
    expect(item.retryCount, 0);

    api.nextError = TestFixtures.conflict409;
    await engine.trigger(TestFixtures.userAId);
    item = adapter.get(TestFixtures.reportPendingUuid)!;
    expect(item.syncStatus, SyncStatus.gagalTerkirim);
    expect(item.retryCount, 1);

    await engine.dispose();
    await conn.dispose();
    await session.dispose();
  });

  test('P1-10: concurrent trigger() saat upload in-flight menjadwalkan pass ulang untuk item baru', () async {
    final clock = FakeClock(TestFixtures.baseTime);
    final session = FakeSessionPort(
      initialSession: TestFixtures.sessionUserA(),
    );
    final firstUploadCompleter = Completer<ApiResponse>();
    var uploadCalls = 0;

    final api = _CompleterUploadApiClient(
      onUploadAsync: (path, fields) async {
        uploadCalls++;
        final body = jsonDecode(fields['data']!) as Map<String, dynamic>;
        if (uploadCalls == 1) {
          return firstUploadCompleter.future;
        }
        return ApiResponse(
          statusCode: 201,
          data: {
            'server_report_id': 'srv-${body['report_id']}',
            'synced_at': '2026-12-11T12:05:00Z',
          },
        );
      },
    );
    final conn = FakeConnectivityPort(initialReachable: true);
    QueueItem reportItem(String uuid) {
      final base = TestFixtures.validReportQueueItem();
      return QueueItem(
        kind: base.kind,
        clientUuid: uuid,
        userId: base.userId,
        syncStatus: base.syncStatus,
        payload: {...base.payload, 'report_id': uuid},
      );
    }

    final item1 = reportItem('rpt-concurrent-1');
    final item2 = reportItem('rpt-concurrent-2');
    final adapter = FakeQueueAdapter(SyncKind.report, initialItems: [item1]);

    final engine = SyncEngine(
      sessionPort: session,
      apiClient: api,
      connectivityPort: conn,
      adapters: [adapter],
      scheduleForegroundRetries: false,
      clock: clock.now,
    );

    final firstRun = engine.trigger(TestFixtures.userAId);
    await Future<void>.delayed(Duration.zero);
    expect(uploadCalls, 1);

    // Item kedua masuk saat item pertama sedang diunggah, lalu trigger() dipanggil bersamaan.
    adapter.put(item2);
    final secondRun = engine.trigger(TestFixtures.userAId);

    firstUploadCompleter.complete(
      const ApiResponse(
        statusCode: 201,
        data: {
          'server_report_id': 'srv-rpt-concurrent-1',
          'synced_at': '2026-12-11T12:05:00Z',
        },
      ),
    );
    await Future.wait([firstRun, secondRun]);

    expect(uploadCalls, 2);
    expect(adapter.get('rpt-concurrent-1')?.syncStatus, SyncStatus.terkirim);
    expect(adapter.get('rpt-concurrent-2')?.syncStatus, SyncStatus.terkirim);

    await engine.dispose();
    await conn.dispose();
    await session.dispose();
  });

  test('P1-10: item pending dengan next_retry_at persisten memicu timer recovery foreground', () async {
    final clock = FakeClock(TestFixtures.baseTime);
    final session = FakeSessionPort(
      initialSession: TestFixtures.sessionUserA(),
    );
    final api = FakeApiClient()
      ..onUpload = (_, _) => const ApiResponse(
        statusCode: 201,
        data: {'server_report_id': 'srv-rpt-recovered'},
      );
    final conn = FakeConnectivityPort(initialReachable: true);
    final base = TestFixtures.validReportQueueItem();
    final delayedItem = QueueItem(
      kind: base.kind,
      clientUuid: 'rpt-persisted-backoff',
      userId: base.userId,
      syncStatus: SyncStatus.menungguSinyal,
      payload: {...base.payload, 'report_id': 'rpt-persisted-backoff'},
      retryCount: 1,
      nextRetryAt: TestFixtures.baseTime.add(const Duration(seconds: 20)),
    );
    final adapter = FakeQueueAdapter(
      SyncKind.report,
      initialItems: [delayedItem],
    );

    final engine = SyncEngine(
      sessionPort: session,
      apiClient: api,
      connectivityPort: conn,
      adapters: [adapter],
      scheduleForegroundRetries: true,
      foregroundRecoveryInterval: const Duration(milliseconds: 25),
      clock: clock.now,
    );

    // Pass awal tidak dapat mengklaim item karena next_retry_at belum jatuh tempo,
    // tetapi harus menjadwalkan timer recovery foreground.
    await engine.trigger(TestFixtures.userAId);
    expect(
      adapter.get('rpt-persisted-backoff')?.syncStatus,
      SyncStatus.menungguSinyal,
    );

    // Majukan clock melewati next_retry_at dan tunggu timer recovery berjalan otomatis.
    clock.advance(const Duration(seconds: 25));
    await Future<void>.delayed(const Duration(milliseconds: 80));

    expect(
      adapter.get('rpt-persisted-backoff')?.syncStatus,
      SyncStatus.terkirim,
    );

    await engine.dispose();
    await conn.dispose();
    await session.dispose();
  });

  test('P2-13: recoverExpiredClaims berjalan di semua adapter sebelum loop upload', () async {
    final clock = FakeClock(TestFixtures.baseTime);
    final session = FakeSessionPort(
      initialSession: TestFixtures.sessionUserA(),
    );
    final api = FakeApiClient()
      ..onUpload = (path, _) {
        if (path == '/reports') {
          return const ApiResponse(
            statusCode: 201,
            data: {'server_report_id': 'srv-r1'},
          );
        }
        return const ApiResponse(
          statusCode: 201,
          data: {'server_followup_id': 'srv-f1'},
        );
      };
    final conn = FakeConnectivityPort(initialReachable: true);
    final reportAdapter = FakeQueueAdapter(
      SyncKind.report,
      initialItems: [TestFixtures.validReportQueueItem()],
    );
    final followupAdapter = FakeQueueAdapter(
      SyncKind.followup,
      initialItems: [
        TestFixtures.validFollowupQueueItem(userId: TestFixtures.userAId),
      ],
    );

    // Simulasikan followup sedang dalam lease MENGIRIM yang sudah kedaluwarsa.
    await followupAdapter.claimNextDue(
      TestFixtures.userAId,
      clock.now(),
      const Duration(minutes: 2),
      1,
    );
    clock.advance(const Duration(minutes: 3));

    final engine = SyncEngine(
      sessionPort: session,
      apiClient: api,
      connectivityPort: conn,
      adapters: [reportAdapter, followupAdapter],
      scheduleForegroundRetries: false,
      clock: clock.now,
    );

    final states = <QueueState>[];
    final sub = engine.queueStateChanges.listen(states.add);

    await engine.trigger(TestFixtures.userAId);
    await Future<void>.delayed(Duration.zero);
    await sub.cancel();

    // Tidak boleh ada state pending=0 & sending=0 saat baru 1 item terkirim (tengah batch).
    final prematureZero = states.where(
      (s) => s.pendingCount == 0 && s.sendingCount == 0 && s.batchSentCount < 2,
    );
    expect(prematureZero, isEmpty);
    expect(states.last.batchSentCount, 2);

    await engine.dispose();
    await conn.dispose();
    await session.dispose();
  });
}

class _CompleterUploadApiClient extends FakeApiClient {
  _CompleterUploadApiClient({required this.onUploadAsync});

  final Future<ApiResponse> Function(String path, Map<String, String> fields)
  onUploadAsync;

  @override
  Future<ApiResponse> upload(
    String path, {
    required Map<String, String> fields,
    String? fileFieldName,
    String? filePath,
    bool auth = true,
  }) async {
    calls.add('UPLOAD $path');
    return onUploadAsync(path, fields);
  }
}
