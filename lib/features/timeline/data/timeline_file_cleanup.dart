import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:sqflite/sqflite.dart';

/// Menghapus file lokal pasca-commit hanya jika tidak lagi dirujuk tabel timeline/followup.
Future<void> discardUnreferencedTimelineFiles(
  Database db,
  Iterable<String?> candidates,
) async {
  final uniquePaths = {
    for (final raw in candidates)
      if (raw != null && raw.trim().isNotEmpty) raw,
  };
  for (final filePath in uniquePaths) {
    final refs = Sqflite.firstIntValue(
      await db.rawQuery(
        '''
        SELECT
          (SELECT COUNT(*) FROM feed_posts WHERE thumbnail_path = ?) +
          (SELECT COUNT(*) FROM followups WHERE photo_local_path = ? OR thumbnail_path = ?)
        ''',
        [filePath, filePath, filePath],
      ),
    );
    if ((refs ?? 0) > 0) continue;
    try {
      final file = File(filePath);
      if (await file.exists()) await file.delete();
    } catch (error) {
      // Baris SQLite sudah committed; jangan gagalkan operasi hanya karena cleanup file.
      debugPrint('Pembersihan file timeline tertunda: $error');
    }
  }
}
