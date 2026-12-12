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
}
