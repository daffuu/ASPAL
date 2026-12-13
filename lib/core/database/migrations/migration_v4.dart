import 'package:sqflite/sqflite.dart';

Future<void> ensureReportLocationColumns(Database db) async {
  final columns = (await db.rawQuery('PRAGMA table_info(reports)'))
      .map((row) => row['name'] as String?)
      .toSet();

  final addedPhotoSource = !columns.contains('photo_source');
  final addedLocationConfirmed = !columns.contains('location_confirmed');

  if (addedPhotoSource) {
    await db.execute('ALTER TABLE reports ADD COLUMN photo_source TEXT');
    await db.execute('''
      UPDATE reports
      SET photo_source = CASE
        WHEN gps_source = 'camera' THEN 'camera'
        WHEN gps_source IN ('manual', 'exif', 'device_gps') THEN 'gallery'
        ELSE photo_source
      END
      WHERE photo_source IS NULL
    ''');
  }

  if (addedLocationConfirmed) {
    await db.execute(
      'ALTER TABLE reports ADD COLUMN location_confirmed INTEGER NOT NULL DEFAULT 0',
    );

    await db.execute('''
      UPDATE reports
      SET location_confirmed = 1
      WHERE sync_status IN ('MENUNGGU_SINYAL', 'MENGIRIM', 'GAGAL_TERKIRIM', 'TERKIRIM')
        AND latitude IS NOT NULL
        AND longitude IS NOT NULL
        AND latitude >= -90 AND latitude <= 90
        AND longitude >= -180 AND longitude <= 180
    ''');
  }
}

Future<void> migrateV4(Database db) => ensureReportLocationColumns(db);
