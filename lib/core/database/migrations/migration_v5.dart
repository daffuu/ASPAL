import 'package:sqflite/sqflite.dart';

import 'migration_v4.dart';

/// SQLite migration v5 (I3-F.5 + rekonsiliasi I3-D):
/// - Memastikan kolom lokasi I3-D (`photo_source`, `location_confirmed`) tersedia
///   bagi instalasi v4 lama milik I3-F.5 tanpa menimpa data yang sudah ada.
/// - Membuat tabel `notification_dedup` (beserta index) dan `device_registration_state`
///   secara idempoten.
Future<void> migrateV5(Database db) async {
  await ensureReportLocationColumns(db);

  await db.execute('''
    CREATE TABLE IF NOT EXISTS notification_dedup (
      user_id TEXT NOT NULL,
      dedup_key TEXT NOT NULL,
      server_followup_id TEXT,
      source TEXT NOT NULL,
      created_at TEXT NOT NULL,
      PRIMARY KEY (user_id, dedup_key)
    )
  ''');
  await db.execute(
    'CREATE INDEX IF NOT EXISTS notification_dedup_user_followup ON notification_dedup(user_id, server_followup_id)',
  );
  await db.execute('''
    CREATE TABLE IF NOT EXISTS device_registration_state (
      id INTEGER PRIMARY KEY CHECK(id = 1),
      last_registered_user_id TEXT,
      last_registered_fid TEXT,
      last_registered_at TEXT,
      pending_sync INTEGER NOT NULL DEFAULT 0
    )
  ''');
}
