import 'dart:convert';

import 'package:aspal/core/contracts/contracts.dart';
import 'package:aspal/core/sync/sync_engine.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/fake_ports.dart';
import '../../support/test_fixtures.dart';

void main() {
  test(
    'SyncEngine memproses report dan followup sukses dengan format multipart data JSON dan receipt akurat',
    () async {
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
      expect(uploaded.keys, containsAll(['/reports', '/reports/srv-rpt-001/followups']));

      await engine.dispose();
      await conn.dispose();
      await session.dispose();
    },
  );

  test(
    'SyncEngine retry 3 kali dengan backoff 30s dan 60s lalu GAGAL_TERKIRIM, dan retry manual memulihkan item',
    () async {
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
    },
  );

  test(
    'SyncEngine permanent error langsung gagal; sessionExpired release tanpa kurangi retry',
    () async {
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
    },
  );
}
