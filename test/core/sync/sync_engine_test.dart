import 'package:aspal/core/contracts/contracts.dart';
import 'package:aspal/core/sync/sync_engine.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/fake_ports.dart';
import '../../support/test_fixtures.dart';

void main() {
  test(
    'SyncEngine memproses report dan followup sukses dengan receipt',
    () async {
      final clock = FakeClock(TestFixtures.baseTime);
      final session = FakeSessionPort(
        initialSession: TestFixtures.sessionUserA(),
      );
      final api = FakeApiClient();
      api.onUpload = (path, fields) {
        if (path == '/reports') {
          return const ApiResponse(
            statusCode: 201,
            data: {
              'server_report_id': 'srv-rpt-100',
              'road_condition': 'MASIH_RUSAK',
            },
          );
        }
        return const ApiResponse(
          statusCode: 201,
          data: {'server_followup_id': 'srv-fup-200'},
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

      await engine.dispose();
      await conn.dispose();
      await session.dispose();
    },
  );

  test(
    'SyncEngine retry 3 kali dengan backoff 30s dan 60s lalu GAGAL_TERKIRIM',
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

      await engine.dispose();
      await conn.dispose();
      await session.dispose();
    },
  );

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
}
