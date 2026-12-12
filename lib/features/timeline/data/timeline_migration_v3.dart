import 'package:sqflite/sqflite.dart';

/// SQLite migration v3 milik Modul 4 (Daffa): tabel `feed_posts` dan `followups`.
/// Pendaftaran ke AppDatabase._migrations diatur integrator setelah v2 (Hasyfi).
Future<void> migrateV3(Database db) async {
  await db.execute('''
    CREATE TABLE feed_posts (
      cache_owner_user_id TEXT NOT NULL,
      server_report_id TEXT NOT NULL,
      user_id TEXT NOT NULL,
      display_name TEXT NOT NULL,
      category TEXT NOT NULL,
      severity TEXT NOT NULL,
      description TEXT,
      region_name TEXT,
      latitude REAL NOT NULL,
      longitude REAL NOT NULL,
      photo_url TEXT,
      thumbnail_path TEXT,
      road_condition TEXT NOT NULL DEFAULT 'MASIH_RUSAK' CHECK (
        road_condition IN ('MASIH_RUSAK','SEDANG_DIPERBAIKI','SUDAH_DIPERBAIKI')
      ),
      followup_count INTEGER NOT NULL DEFAULT 0,
      created_at TEXT NOT NULL,
      cached_at TEXT NOT NULL,
      PRIMARY KEY (cache_owner_user_id, server_report_id)
    )
  ''');
  await db.execute(
    'CREATE INDEX feed_posts_owner_created ON feed_posts(cache_owner_user_id, created_at DESC, server_report_id ASC)',
  );
  await db.execute(
    'CREATE INDEX feed_posts_owner_filters ON feed_posts(cache_owner_user_id, category, severity, road_condition)',
  );
  await db.execute(
    'CREATE INDEX feed_posts_owner_cached ON feed_posts(cache_owner_user_id, cached_at DESC)',
  );

  await db.execute('''
    CREATE TABLE followups (
      cache_owner_user_id TEXT NOT NULL,
      followup_id TEXT NOT NULL,
      server_report_id TEXT NOT NULL,
      server_followup_id TEXT,
      user_id TEXT NOT NULL,
      display_name TEXT,
      road_condition TEXT CHECK (
        road_condition IS NULL OR
        road_condition IN ('MASIH_RUSAK','SEDANG_DIPERBAIKI','SUDAH_DIPERBAIKI')
      ),
      note TEXT,
      photo_local_path TEXT,
      photo_remote_url TEXT,
      thumbnail_path TEXT,
      photo_size_bytes INTEGER,
      sync_status TEXT NOT NULL DEFAULT 'DRAFT' CHECK (
        sync_status IN ('DRAFT','MENUNGGU_SINYAL','MENGIRIM','GAGAL_TERKIRIM','TERKIRIM')
      ),
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL,
      synced_at TEXT,
      cached_at TEXT,
      retry_count INTEGER NOT NULL DEFAULT 0,
      last_attempt_at TEXT,
      next_retry_at TEXT,
      last_error_message TEXT,
      lease_id TEXT,
      lease_expires_at TEXT,
      session_generation INTEGER,
      PRIMARY KEY (cache_owner_user_id, followup_id)
    )
  ''');
  await db.execute(
    'CREATE INDEX followups_owner_user ON followups(cache_owner_user_id, user_id)',
  );
  await db.execute(
    'CREATE INDEX followups_owner_status ON followups(cache_owner_user_id, sync_status)',
  );
  await db.execute(
    'CREATE INDEX followups_owner_due ON followups(cache_owner_user_id, sync_status, next_retry_at)',
  );
  await db.execute(
    'CREATE INDEX followups_owner_created ON followups(cache_owner_user_id, created_at)',
  );
  await db.execute(
    'CREATE INDEX followups_owner_parent ON followups(cache_owner_user_id, server_report_id, created_at)',
  );
  await db.execute('''
    CREATE TRIGGER followups_delete_attempts
    AFTER DELETE ON followups
    WHEN OLD.cached_at IS NULL
    BEGIN
      DELETE FROM sync_attempts
      WHERE entity_type = 'followup' AND entity_id = OLD.followup_id;
    END
  ''');
  // Tambah cursor event per akun pada tabel account_state yang dibuat migration v2 (Hasyfi).
  await db.execute(
    'ALTER TABLE account_state ADD COLUMN followup_update_cursor TEXT',
  );
}
