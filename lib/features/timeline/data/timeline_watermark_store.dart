import 'package:sqflite/sqflite.dart';

/// Penyimpanan per-akun pada tabel SQLite `account_state` (v2 Hasyfi + kolom cursor v3 Daffa)
/// untuk timestamp cache timeline dan watermark/cursor pemeriksaan update followup.
class TimelineWatermarkStore {
  const TimelineWatermarkStore(this._openDatabase);

  final Future<Database> Function() _openDatabase;

  Future<Map<String, Object?>?> _row(DatabaseExecutor db, String userId) async {
    final rows = await db.query(
      'account_state',
      columns: [
        'last_feed_sync_at',
        'last_followup_check_at',
        'followup_update_cursor',
      ],
      where: 'user_id = ?',
      whereArgs: [userId],
    );
    return rows.isEmpty ? null : rows.single;
  }

  Future<void> _ensureRow(DatabaseExecutor db, String userId) => db.insert(
    'account_state',
    {'user_id': userId},
    conflictAlgorithm: ConflictAlgorithm.ignore,
  );

  Future<DateTime?> getLastFeedSyncAt(String userId) async {
    final row = await _row(await _openDatabase(), userId);
    final raw = row?['last_feed_sync_at'] as String?;
    return raw == null ? null : DateTime.parse(raw).toUtc();
  }

  Future<void> setLastFeedSyncAt(String userId, DateTime timestamp) async {
    await (await _openDatabase()).transaction((tx) async {
      await _ensureRow(tx, userId);
      await tx.update(
        'account_state',
        {'last_feed_sync_at': timestamp.toUtc().toIso8601String()},
        where: 'user_id = ?',
        whereArgs: [userId],
      );
    });
  }

  Future<bool> isFollowupInitialized(String userId) async {
    final row = await _row(await _openDatabase(), userId);
    return row?['last_followup_check_at'] != null;
  }

  Future<String?> getFollowupCursor(String userId) async {
    final row = await _row(await _openDatabase(), userId);
    return row?['followup_update_cursor'] as String?;
  }

  Future<DateTime?> getLastFollowupCheckAt(String userId) async {
    final row = await _row(await _openDatabase(), userId);
    final raw = row?['last_followup_check_at'] as String?;
    return raw == null ? null : DateTime.parse(raw).toUtc();
  }

  Future<void> saveFollowupCursor(
    String userId, {
    required String? cursor,
    required DateTime checkedAt,
  }) async {
    await (await _openDatabase()).transaction((tx) async {
      await _ensureRow(tx, userId);
      await tx.update(
        'account_state',
        {
          'last_followup_check_at': checkedAt.toUtc().toIso8601String(),
          if (cursor != null && cursor.isNotEmpty)
            'followup_update_cursor': cursor,
        },
        where: 'user_id = ?',
        whereArgs: [userId],
      );
    });
  }

  /// Hanya mengosongkan kolom milik Modul 4 agar `last_sync_at` (Hasyfi) dan `device_id` tetap utuh.
  Future<void> clearUser(String userId) async {
    await (await _openDatabase()).update(
      'account_state',
      {
        'last_feed_sync_at': null,
        'last_followup_check_at': null,
        'followup_update_cursor': null,
      },
      where: 'user_id = ?',
      whereArgs: [userId],
    );
  }
}
