import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

Future<void> migrateV2(Database db) async {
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
