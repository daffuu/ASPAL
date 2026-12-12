import 'dart:io';

import 'package:aspal/core/database/app_database.dart';
import 'package:aspal/core/database/migrations/migration_v1.dart';
import 'package:aspal/core/database/migrations/migration_v2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();

  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('aspal_db_mig_');
  });

  tearDown(() async {
    await dir.delete(recursive: true);
  });

  test('AppDatabase.defaultMigrations melakukan fresh install ke v3 dengan seluruh tabel', () async {
    final dbPath = path.join(dir.path, 'fresh.db');
    final store = AppDatabase(factory: databaseFactoryFfi, filePath: dbPath);
    addTearDown(store.close);

    final db = await store.database;
    expect(await db.getVersion(), 3);

    final tables = (await db.query(
      'sqlite_master',
      columns: ['name'],
      where: "type = 'table'",
    )).map((r) => r['name']).toSet();

    expect(
      tables,
      containsAll([
        'reports',
        'sync_attempts',
        'app_state',
        'account_state',
        'feed_posts',
        'followups',
      ]),
    );

    final appState = await db.query('app_state');
    expect(appState, hasLength(1));
    expect((appState.single['device_id'] as String).isNotEmpty, isTrue);

    final accountCols = (await db.rawQuery('PRAGMA table_info(account_state)'))
        .map((r) => r['name'])
        .toSet();
    expect(accountCols, contains('followup_update_cursor'));
  });

  test(
    'Upgrade v1 ke v3 mempertahankan draft, antrean, dan sync_attempts',
    () async {
      final dbPath = path.join(dir.path, 'upgrade_v1.db');
      final v1Store = AppDatabase(
        factory: databaseFactoryFfi,
        filePath: dbPath,
        migrations: [migrateV1],
      );
      final v1Db = await v1Store.database;
      await v1Db.insert('reports', {
        'report_id': 'rpt-draft-1',
        'user_id': 'user-1',
        'category': 'Lubang',
        'sync_status': 'DRAFT',
        'created_at': '2026-12-10T01:00:00Z',
        'updated_at': '2026-12-10T01:00:00Z',
      });
      await v1Db.insert('reports', {
        'report_id': 'rpt-queue-1',
        'user_id': 'user-1',
        'category': 'Retak',
        'latitude': -6.2,
        'longitude': 106.8,
        'gps_source': 'camera',
        'photo_local_path': '/tmp/p.photo',
        'sync_status': 'MENUNGGU_SINYAL',
        'created_at': '2026-12-10T02:00:00Z',
        'updated_at': '2026-12-10T02:00:00Z',
      });
      await v1Db.insert('sync_attempts', {
        'entity_type': 'report',
        'entity_id': 'rpt-queue-1',
        'attempt_no': 1,
        'attempted_at': '2026-12-10T02:01:00Z',
        'trigger': 'auto',
        'result': 'MENUNGGU_SINYAL',
      });
      await v1Store.close();

      final upgradedStore = AppDatabase(
        factory: databaseFactoryFfi,
        filePath: dbPath,
      );
      addTearDown(upgradedStore.close);
      final db = await upgradedStore.database;

      expect(await db.getVersion(), 3);
      final reports = await db.query('reports', orderBy: 'report_id ASC');
      expect(reports, hasLength(2));
      expect(reports[0]['report_id'], 'rpt-draft-1');
      expect(reports[0]['sync_status'], 'DRAFT');
      expect(reports[1]['report_id'], 'rpt-queue-1');
      expect(reports[1]['sync_status'], 'MENUNGGU_SINYAL');

      final attempts = await db.query('sync_attempts');
      expect(attempts, hasLength(1));
      expect(attempts.single['entity_id'], 'rpt-queue-1');
    },
  );

  test(
    'Upgrade v2 ke v3 mempertahankan device_id, account_state, dan reports',
    () async {
      final dbPath = path.join(dir.path, 'upgrade_v2.db');
      final v2Store = AppDatabase(
        factory: databaseFactoryFfi,
        filePath: dbPath,
        migrations: [migrateV1, migrateV2],
      );
      final v2Db = await v2Store.database;
      final deviceId = (await v2Db.query('app_state')).single['device_id'];
      await v2Db.insert('account_state', {
        'user_id': 'user-2',
        'last_sync_at': '2026-12-11T05:00:00Z',
      });
      await v2Db.insert('reports', {
        'report_id': 'rpt-v2-1',
        'user_id': 'user-2',
        'sync_status': 'TERKIRIM',
        'server_report_id': 'srv-2',
        'created_at': '2026-12-11T04:00:00Z',
        'updated_at': '2026-12-11T05:00:00Z',
      });
      await v2Store.close();

      final v3Store = AppDatabase(
        factory: databaseFactoryFfi,
        filePath: dbPath,
      );
      addTearDown(v3Store.close);
      final db = await v3Store.database;

      expect(await db.getVersion(), 3);
      expect((await db.query('app_state')).single['device_id'], deviceId);
      final account = await db.query(
        'account_state',
        where: 'user_id = ?',
        whereArgs: ['user-2'],
      );
      expect(account.single['last_sync_at'], '2026-12-11T05:00:00Z');
      expect(account.single.containsKey('followup_update_cursor'), isTrue);
      final reports = await db.query('reports');
      expect(reports.single['server_report_id'], 'srv-2');
    },
  );
}
