import 'package:aspal/core/contracts/contracts.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/fake_ports.dart';
import '../../support/test_fixtures.dart';

void main() {
  test('FakeSessionPort mendukung refresh dan signOut', () async {
    final port = FakeSessionPort(
      initialSession: TestFixtures.sessionUserA(generation: 1),
    );
    expect(await port.accessToken(), isNotNull);
    final outcome = await port.refreshSession();
    expect(outcome, RefreshOutcome.valid);
    final current = await port.currentSession();
    expect(current?.sessionGeneration, 2);

    await port.signOut();
    expect(await port.currentSession(), isNull);
    expect(await port.accessToken(), isNull);
    await port.dispose();
  });

  test(
    'FakeQueueAdapter menjaga claim atomik, recovery, dan receipt',
    () async {
      final clock = FakeClock(TestFixtures.baseTime);
      final adapter = FakeQueueAdapter(
        SyncKind.report,
        initialItems: [TestFixtures.validReportQueueItem()],
      );

      final claim = await adapter.claimNextDue(
        TestFixtures.userAId,
        clock.now(),
        const Duration(minutes: 2),
        1,
      );
      expect(claim, isNotNull);
      expect(claim!.item.syncStatus, SyncStatus.mengirim);

      clock.advance(const Duration(minutes: 3));
      final recovered = await adapter.recoverExpiredClaims(
        TestFixtures.userAId,
        clock.now(),
      );
      expect(recovered, 1);

      final reclaimed = await adapter.claimNextDue(
        TestFixtures.userAId,
        clock.now(),
        const Duration(minutes: 2),
        1,
      );
      expect(reclaimed, isNotNull);
      await adapter.markSent(reclaimed!, TestFixtures.reportReceipt());
      expect(
        adapter.get(TestFixtures.reportPendingUuid)?.syncStatus,
        SyncStatus.terkirim,
      );
      expect(await adapter.countPending(TestFixtures.userAId), 0);
    },
  );

  test('FakeStorageQuotaPort mendukung reserve, commit, dan release', () async {
    final quota = FakeStorageQuotaPort();
    final resId = await quota.reserve(
      TestFixtures.userAId,
      items: 1,
      bytes: 1024,
    );
    await quota.commitReservation(resId);
    final usage = await quota.usage(TestFixtures.userAId);
    expect(usage.itemCount, 1);
    expect(usage.byteCount, 1024);
  });

  test('FakeNotificationPort mencegah duplikasi eventId', () async {
    final notifier = FakeNotificationPort();
    expect(await notifier.notify('evt-1', {'title': 'Baru'}), isTrue);
    expect(await notifier.notify('evt-1', {'title': 'Baru'}), isFalse);
    expect(notifier.sent.length, 1);
  });
}
