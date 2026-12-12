import 'dart:io';

import '../../../core/database/app_database.dart';
import 'report_photos.dart';

Future<void> recoverRetention(
  AppDatabase store,
  ReportPhotos photos,
  String user,
) async {
  final db = await store.database;
  const eligible =
      "user_id=? AND sync_status='TERKIRIM' AND server_report_id IS NOT NULL AND synced_at IS NOT NULL AND photo_local_path IS NOT NULL";
  final rows = await db.query(
    'reports',
    columns: ['report_id'],
    where: eligible,
    whereArgs: [user],
  );
  for (final row in rows) {
    final args = [user, row['report_id']];
    const owned = '$eligible AND report_id=?';
    try {
      await db.transaction((tx) async {
        final current = await tx.query(
          'reports',
          where: owned,
          whereArgs: args,
        );
        if (current.isEmpty) return;
        final data = current.single;
        if (data['thumbnail_path'] case final String thumbnail) {
          if (await File(thumbnail).exists()) return;
        }
        final thumb = await photos.thumbnail(
          data['photo_local_path'] as String,
        );
        await tx.update(
          'reports',
          {'thumbnail_path': thumb},
          where: owned,
          whereArgs: args,
        );
      });
      // Only unlink after both the receipt and the thumbnail path have committed.
      await db.transaction((tx) async {
        final current = await tx.query(
          'reports',
          where: '$owned AND thumbnail_path IS NOT NULL',
          whereArgs: args,
        );
        if (current.isEmpty) return;
        final source = current.single['photo_local_path'] as String;
        final others = await tx.query(
          'reports',
          columns: ['report_id'],
          where: 'report_id<>? AND (photo_local_path=? OR thumbnail_path=?)',
          whereArgs: [row['report_id'], source, source],
          limit: 1,
        );
        if (others.isEmpty && current.single['thumbnail_path'] != source) {
          await photos.discard(source);
        }
        await tx.update(
          'reports',
          {'photo_local_path': null},
          where: owned,
          whereArgs: args,
        );
      });
    } on Exception {
      // Preserve the source path for another cleanup on the next history read.
      continue;
    }
  }
}
