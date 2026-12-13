import 'package:aspal/core/contracts/contracts.dart';
import 'package:aspal/core/notifications/fake_notification_service.dart';
import 'package:aspal/core/sync/sync_orchestrator.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/fake_ports.dart';
import '../../support/test_fixtures.dart';

void main() {
  test(
    'SyncOrchestrator melakukan debounce trigger saat koneksi pulih',
    () async {
      final syncPort = FakeSyncPort();
      final conn = FakeConnectivityPort(initialReachable: false);
      final session = FakeSessionPort(
        initialSession: TestFixtures.sessionUserA(),
      );
      final notifier = FakeNotificationPort();
      // Gunakan FakeNotificationService untuk NotificationService
      final notifService = FakeNotificationService();

      final orchestrator = SyncOrchestrator(
        syncPort: syncPort,
        connectivityPort: conn,
        sessionPort: session,
        notificationService: notifService,
        debounceDuration: const Duration(milliseconds: 20),
      );
      orchestrator.start();

      conn.setReachable(true);
      conn.setReachable(true);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(syncPort.triggeredUsers, [TestFixtures.userAId]);
      expect(notifier.sent, isEmpty);

      await orchestrator.dispose();
      await syncPort.dispose();
      await conn.dispose();
      await session.dispose();
    },
  );

  test(
    'SyncOrchestrator mengirim notifikasi batch sekali saat antrean selesai',
    () async {
      final syncPort = FakeSyncPort();
      final conn = FakeConnectivityPort();
      final session = FakeSessionPort(
        initialSession: TestFixtures.sessionUserA(),
      );
      final notifService = FakeNotificationService();

      final orchestrator = SyncOrchestrator(
        syncPort: syncPort,
        connectivityPort: conn,
        sessionPort: session,
        notificationService: notifService,
      );
      orchestrator.start();

      syncPort.emitState(const QueueState(pendingCount: 2, sendingCount: 1));
      await Future<void>.delayed(Duration.zero);
      syncPort.emitState(const QueueState(pendingCount: 0, sendingCount: 0));
      await Future<void>.delayed(Duration.zero);

      expect(notifService.shownNotifications.length, 1);
      expect(
        notifService.shownNotifications.single.title,
        'Sinkronisasi ASPAL',
      );

      await orchestrator.pauseOnLogoutOrExpired(TestFixtures.userAId);
      expect(syncPort.pausedUsers, contains(TestFixtures.userAId));

      await orchestrator.dispose();
      await syncPort.dispose();
      await conn.dispose();
      await session.dispose();
    },
  );

  test('P2-13: SyncOrchestrator memakai batchFailedCount, bukan failedCount historis saat batch sukses', () async {
    final syncPort = FakeSyncPort();
    final conn = FakeConnectivityPort();
    final session = FakeSessionPort(
      initialSession: TestFixtures.sessionUserA(),
    );
    final notifService = FakeNotificationService();

    final orchestrator = SyncOrchestrator(
      syncPort: syncPort,
      connectivityPort: conn,
      sessionPort: session,
      notificationService: notifService,
    );
    orchestrator.start();

    // Terdapat 2 item gagal historis, namun batch kali ini mengirim 1 item baru dengan 0 gagal.
    syncPort.emitState(
      const QueueState(pendingCount: 1, sendingCount: 1, failedCount: 2),
    );
    await Future<void>.delayed(Duration.zero);
    syncPort.emitState(
      const QueueState(
        pendingCount: 0,
        sendingCount: 0,
        failedCount: 2,
        batchSentCount: 1,
        batchFailedCount: 0,
      ),
    );
    await Future<void>.delayed(Duration.zero);

    expect(notifService.shownNotifications, hasLength(1));
    expect(
      notifService.shownNotifications.single.body,
      '1 item berhasil disinkronkan.',
    );

    await orchestrator.dispose();
    await syncPort.dispose();
    await conn.dispose();
    await session.dispose();
  });

  test('P1-08: SyncOrchestrator mode background (enableTriggers: false) tetap mengirim & drain notifikasi FR-16', () async {
    final syncPort = FakeSyncPort();
    final conn = FakeConnectivityPort(initialReachable: false);
    final session = FakeSessionPort(
      initialSession: TestFixtures.sessionUserA(),
    );
    final notifService = FakeNotificationService();

    final orchestrator = SyncOrchestrator(
      syncPort: syncPort,
      connectivityPort: conn,
      sessionPort: session,
      notificationService: notifService,
      debounceDuration: const Duration(milliseconds: 10),
    );
    orchestrator.start(enableTriggers: false);

    // Perubahan konektivitas tidak memicu trigger tambahan di mode background.
    conn.setReachable(true);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(syncPort.triggeredUsers, isEmpty);

    // Batch selesai tetap menghasilkan notifikasi FR-16 yang bisa di-drain sebelum isolate tutup.
    syncPort.emitState(const QueueState(pendingCount: 0, sendingCount: 1));
    syncPort.emitState(
      const QueueState(
        pendingCount: 0,
        sendingCount: 0,
        batchSentCount: 2,
        batchFailedCount: 0,
      ),
    );
    await orchestrator.drainNotifications();

    expect(notifService.shownNotifications, hasLength(1));
    expect(
      notifService.shownNotifications.single.body,
      '2 item berhasil disinkronkan.',
    );

    await orchestrator.dispose();
    await syncPort.dispose();
    await conn.dispose();
    await session.dispose();
  });
}
