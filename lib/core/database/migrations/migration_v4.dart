import 'package:sqflite/sqflite.dart';

/// SQLite migration v4 (I3-F.5):
/// - `notification_dedup`: deduplikasi persisten per akun untuk FCM + polling FR-28.
/// - `device_registration_state`: status sinkronisasi registrasi FID perangkat ke backend.
Future<void> migrateV4(Database db) async {
  await db.execute('''
    CREATE TABLE notification_dedup (
      user_id TEXT NOT NULL,
      dedup_key TEXT NOT NULL,
      server_followup_id TEXT,
      source TEXT NOT NULL,
      created_at TEXT NOT NULL,
      PRIMARY KEY (user_id, dedup_key)
    )
  ''');
  await db.execute(
    'CREATE INDEX notification_dedup_user_followup ON notification_dedup(user_id, server_followup_id)',
  );
  await db.execute('''
    CREATE TABLE device_registration_state (
      id INTEGER PRIMARY KEY CHECK(id = 1),
      last_registered_user_id TEXT,
      last_registered_fid TEXT,
      last_registered_at TEXT,
      pending_sync INTEGER NOT NULL DEFAULT 0
    )
  ''');
}
