import 'dart:io';

import 'package:aspal/core/contracts/contracts.dart';
import 'package:aspal/core/database/app_database.dart';
import 'package:aspal/core/database/migrations/migration_v1.dart';
import 'package:aspal/core/database/migrations/migration_v2.dart';
import 'package:aspal/features/reports/data/report_queue_adapter.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../support/fake_ports.dart';

void main() {
  test('upgrade v1, claim bersamaan, recovery dan receipt per akun', () async {
    sqfliteFfiInit();
    final dir = await Directory.systemTemp.createTemp('report_queue');
    AppDatabase open(List<DatabaseMigration> versions) => AppDatabase(
      factory: databaseFactoryFfi,
      filePath: '${dir.path}/test.db',
      migrations: versions,
    );
    var store = open([migrateV1]);
    addTearDown(() async {
      await store.close();
      await dir.delete(recursive: true);
    });
    var now = DateTime.utc(2026, 12, 11);
    final v1 = await store.database;
    for (final (id, user, status) in [
      ('draft', 'a', 'DRAFT'),
      ('queued', 'a', 'MENUNGGU_SINYAL'),
      ('other', 'b', 'MENUNGGU_SINYAL'),
    ]) {
      await v1.insert('reports', {
        'report_id': id,
        'user_id': user,
        'sync_status': status,
        'description': 'isi lama',
        'created_at': now.toIso8601String(),
        'updated_at': now.toIso8601String(),
      });
    }
    final draft = (await v1.query(
      'reports',
      where: "report_id='draft'",
    )).single;
    await store.close();
    store = open([migrateV1, migrateV2]);
    final db = await store.database;
    expect(
      (await db.query('reports', where: "report_id='draft'")).single,
      containsPair('description', draft['description']),
    );
    final device = (await db.query('app_state')).single['device_id'];
    final sessions = FakeSessionPort();
    void login(int generation) => sessions.emitSession(
      SessionSnapshot(
        userId: 'a',
        accessTokenExpiresAt: now.add(const Duration(hours: 1)),
        offlineSessionExpiresAt: now.add(const Duration(days: 1)),
        sessionGeneration: generation,
      ),
    );
    login(1);
    final queue = ReportQueueAdapter(store, sessions, clock: () => now);
    Future<QueueClaim?> claim(int generation) =>
        queue.claimNextDue('a', now, const Duration(seconds: 10), generation);
    final claims = await Future.wait([claim(1), claim(1)]);
    final old = claims.whereType<QueueClaim>().single;
    expect(await queue.countPending('b'), 1);
    login(2);
    await queue.releaseClaim(old);
    expect(await queue.countPending('a'), 0);
    now = now.add(const Duration(seconds: 10));
    expect(await queue.recoverExpiredClaims('a', now), 1);
    final retry = (await claim(2))!;
    const error = ApiFailure(
      code: 'TIMEOUT',
      message: 'uji',
      kind: ApiFailureKind.transient,
    );
    final due = now.add(const Duration(seconds: 30));
    await queue.markRetry(retry, error, due);
    expect(await claim(2), isNull);
    now = due;
    final finalClaim = (await claim(2))!;
    await queue.markFailed(retry, error);
    final receipt = SyncReceipt(
      clientUuid: 'queued',
      serverId: 'server-1',
      syncedAt: now,
    );
    await queue.markSent(finalClaim, receipt);
    await queue.markSent(finalClaim, receipt);
    final sent = (await db.query(
      'reports',
      where: "report_id='queued'",
    )).single;
    expect(sent['server_report_id'], 'server-1');
    expect(sent['sync_status'], 'TERKIRIM');
    expect(sent['retry_count'], 1);
    expect((await db.query('sync_attempts')).length, 2);
    expect((await db.query('account_state')).single['user_id'], 'a');
    await store.close();
    expect(
      (await (await store.database).query('app_state')).single['device_id'],
      device,
    );
  });
}
