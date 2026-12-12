import 'package:aspal/core/sync/followup_update_scheduler.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/fake_ports.dart';
import '../../support/test_fixtures.dart';

void main() {
  test('FollowupUpdateScheduler memanggil UpdateCheckPort saat online & sesi aktif', () async {
    final checker = FakeUpdateCheckPort()..nextCount = 2;
    final session = FakeSessionPort(
      initialSession: TestFixtures.sessionUserA(),
    );
    final conn = FakeConnectivityPort(initialReachable: true);

    final scheduler = FollowupUpdateScheduler(
      updateCheckPort: checker,
      sessionPort: session,
      connectivityPort: conn,
    );

    final count = await scheduler.runCheck();
    expect(count, 2);
    expect(checker.checkedUsers, [TestFixtures.userAId]);

    await conn.dispose();
    await session.dispose();
  });

  test(
    'FollowupUpdateScheduler melewati pemeriksaan saat offline atau tanpa sesi',
    () async {
      final checker = FakeUpdateCheckPort()..nextCount = 3;
      final session = FakeSessionPort(initialSession: null);
      final conn = FakeConnectivityPort(initialReachable: false);

      final scheduler = FollowupUpdateScheduler(
        updateCheckPort: checker,
        sessionPort: session,
        connectivityPort: conn,
      );

      expect(await scheduler.runCheck(), 0);
      session.emitSession(TestFixtures.sessionUserA());
      expect(await scheduler.runCheck(), 0);
      expect(checker.checkedUsers, isEmpty);

      await conn.dispose();
      await session.dispose();
    },
  );
}
