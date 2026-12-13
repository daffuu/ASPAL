import 'package:path/path.dart' as path;
import 'package:sqflite/sqflite.dart';

import '../../features/timeline/data/timeline_migration_v3.dart';
import 'migrations/migration_v1.dart';
import 'migrations/migration_v2.dart';
import 'migrations/migration_v4.dart';
import 'migrations/migration_v5.dart';

typedef DatabaseMigration = Future<void> Function(Database db);

/// Alokasi versi skema SQLite ASPAL:
/// - v1: Tabel `reports` dan `sync_attempts` (baseline)
/// - v2: Tabel `app_state` & antrean laporan (alokasi Hasyfi - M2-B)
/// - v3: Tabel `feed_posts` & `followups` (alokasi Daffa - M4-A)
/// - v4: Kolom `photo_source` & `location_confirmed` pada `reports` (I3-D)
/// - v5: Tabel `notification_dedup` & `device_registration_state` + rekonsiliasi I3-D (I3-F.5)
class AppDatabase {
  AppDatabase({
    this.factory,
    this.filePath,
    List<DatabaseMigration>? migrations,
    this.singleInstance = true,
  }) : _migrations = migrations ?? defaultMigrations;

  static final instance = AppDatabase();
  final DatabaseFactory? factory;
  final String? filePath;
  final bool singleInstance;
  final List<DatabaseMigration> _migrations;
  Future<Database>? _connection;

  static const int schemaVersionV1 = 1;
  static const int allocatedVersionHasyfiV2 = 2;
  static const int allocatedVersionDaffaV3 = 3;
  static const int allocatedVersionLocationV4 = 4;
  static const int allocatedVersionNotifV5 = 5;

  // Append migrations in version order. sqflite wraps create/upgrade in a transaction.
  static const List<DatabaseMigration> defaultMigrations = [
    migrateV1,
    migrateV2,
    migrateV3,
    migrateV4,
    migrateV5,
  ];

  Future<Database> get database => _connection ??= _open();

  Future<Database> _open() async {
    try {
      final driver = factory ?? databaseFactory;
      final location =
          filePath ?? path.join(await driver.getDatabasesPath(), 'aspal.db');
      for (var attempt = 0; attempt < 3; attempt++) {
        try {
          return await driver.openDatabase(
            location,
            options: OpenDatabaseOptions(
              version: _migrations.length,
              singleInstance: singleInstance,
              onConfigure: (db) async {
                await db.rawQuery('PRAGMA busy_timeout = 1000');
                if (location != inMemoryDatabasePath) {
                  try {
                    await db.rawQuery('PRAGMA journal_mode = WAL');
                  } catch (_) {
                    // Abaikan bila platform/driver tidak mendukung WAL.
                  }
                }
              },
              onCreate: (db, version) => _migrate(db, 0, version),
              onUpgrade: _migrate,
            ),
          );
        } on DatabaseException catch (error) {
          final locked = error.toString().toLowerCase().contains('locked');
          if (!locked || attempt == 2) rethrow;
          await Future<void>.delayed(
            Duration(milliseconds: 150 * (attempt + 1)),
          );
        }
      }
      throw StateError('Gagal membuka database SQLite.');
    } catch (_) {
      _connection = null;
      rethrow;
    }
  }

  Future<void> _migrate(Database db, int from, int to) async {
    for (var index = from; index < to; index++) {
      await _migrations[index](db);
    }
  }

  Future<void> close() async {
    final connection = await _connection;
    await connection?.close();
    _connection = null;
  }
}
