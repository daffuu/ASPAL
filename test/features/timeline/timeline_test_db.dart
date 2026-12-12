import 'package:aspal/core/database/app_database.dart';
import 'package:aspal/core/database/migrations/migration_v1.dart';
import 'package:aspal/features/timeline/data/timeline_migration_v3.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:uuid/uuid.dart';

/// Salinan persis schema `migration_v2.dart` milik Hasyfi (branch `hasyfi`)
/// untuk pengujian upgrade v1 -> v2 -> v3 sebelum PR integrasi digabung.
Future<void> hasyfiSchemaMigrateV2(Database db) async {
  await db.execute(
    'CREATE TABLE app_state (id INTEGER PRIMARY KEY CHECK(id=1), device_id TEXT NOT NULL)',
  );
  await db.insert('app_state', {'id': 1, 'device_id': const Uuid().v4()});
  await db.execute('''CREATE TABLE account_state (
    user_id TEXT PRIMARY KEY NOT NULL, last_sync_at TEXT,
    last_feed_sync_at TEXT, last_followup_check_at TEXT)''');
  await db.execute('ALTER TABLE reports ADD COLUMN lease_id TEXT');
  await db.execute('ALTER TABLE reports ADD COLUMN lease_until_us INTEGER');
  await db.execute('ALTER TABLE reports ADD COLUMN session_generation INTEGER');
  await db.execute('ALTER TABLE reports ADD COLUMN thumbnail_url TEXT');
  await db.execute(
    'CREATE INDEX reports_due ON reports(user_id,sync_status,next_retry_at)',
  );
}

AppDatabase createTimelineTestStore(String filePath, {int version = 3}) {
  final migrations = <DatabaseMigration>[
    migrateV1,
    hasyfiSchemaMigrateV2,
    migrateV3,
  ];
  return AppDatabase(
    factory: databaseFactoryFfi,
    filePath: filePath,
    migrations: migrations.take(version).toList(),
  );
}
