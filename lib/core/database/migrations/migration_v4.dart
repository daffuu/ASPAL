import 'package:sqflite/sqflite.dart';

/// Menambahkan kolom lokasi I3-D (`photo_source`, `location_confirmed`) ke tabel
/// `reports` secara idempoten dan melakukan backfill hanya untuk kolom yang baru
/// ditambahkan tanpa menimpa nilai konfirmasi lokasi yang sudah tersimpan.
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
    // Kompatibilitas antrean dan riwayat lama: item non-draft yang sudah pernah
    // diajukan sebelum v4 dengan koordinat valid dianggap terkonfirmasi agar
    // sinkronisasi/retry antrean lama tetap berjalan tanpa kehilangan data.
    // Draft lama tetap `location_confirmed = 0` sampai dikonfirmasi pengguna.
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

/// SQLite migration v4 (I3-D): menambahkan `photo_source` dan `location_confirmed`
/// pada tabel `reports` secara non-destructive.
Future<void> migrateV4(Database db) => ensureReportLocationColumns(db);
