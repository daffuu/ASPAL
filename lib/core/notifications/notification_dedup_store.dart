import 'package:sqflite/sqflite.dart';

import '../contracts/contracts.dart';

/// Penyimpanan deduplikasi notifikasi tindak lanjut persisten per akun (SQLite v4).
class NotificationDedupStore {
  NotificationDedupStore(this._openDatabase, {DateTime Function()? now})
    : _now = now ?? (() => DateTime.now().toUtc());

  final Future<Database> Function() _openDatabase;
  final DateTime Function() _now;

  /// Mengembalikan `true` bila event belum pernah dicatat untuk [userId], lalu menyimpannya.
  Future<bool> markIfNew({
    required String userId,
    required String eventId,
    String? serverFollowupId,
    required String source,
    DateTime? now,
  }) async {
    final trimmedUser = userId.trim();
    final trimmedEvent = eventId.trim();
    final trimmedFollowup = serverFollowupId?.trim();
    if (trimmedUser.isEmpty || trimmedEvent.isEmpty) {
      return false;
    }

    final db = await _openDatabase();
    final timestamp = (now ?? _now()).toUtc().toIso8601String();
    return db.transaction((tx) async {
      final byEvent = await tx.query(
        'notification_dedup',
        columns: ['dedup_key'],
        where: 'user_id = ? AND dedup_key = ?',
        whereArgs: [trimmedUser, trimmedEvent],
        limit: 1,
      );
      if (byEvent.isNotEmpty) {
        return false;
      }

      if (trimmedFollowup != null && trimmedFollowup.isNotEmpty) {
        final byFollowup = await tx.query(
          'notification_dedup',
          columns: ['dedup_key'],
          where: 'user_id = ? AND server_followup_id = ?',
          whereArgs: [trimmedUser, trimmedFollowup],
          limit: 1,
        );
        if (byFollowup.isNotEmpty) {
          return false;
        }
      }

      await tx.insert('notification_dedup', {
        'user_id': trimmedUser,
        'dedup_key': trimmedEvent,
        'server_followup_id':
            (trimmedFollowup == null || trimmedFollowup.isEmpty)
            ? null
            : trimmedFollowup,
        'source': source,
        'created_at': timestamp,
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
      return true;
    });
  }

  Future<bool> isSeen({
    required String userId,
    String? eventId,
    String? serverFollowupId,
  }) async {
    final trimmedUser = userId.trim();
    final trimmedEvent = eventId?.trim();
    final trimmedFollowup = serverFollowupId?.trim();
    if (trimmedUser.isEmpty) return false;

    final db = await _openDatabase();
    if (trimmedEvent != null && trimmedEvent.isNotEmpty) {
      final rows = await db.query(
        'notification_dedup',
        columns: ['dedup_key'],
        where: 'user_id = ? AND dedup_key = ?',
        whereArgs: [trimmedUser, trimmedEvent],
        limit: 1,
      );
      if (rows.isNotEmpty) return true;
    }

    if (trimmedFollowup != null && trimmedFollowup.isNotEmpty) {
      final rows = await db.query(
        'notification_dedup',
        columns: ['dedup_key'],
        where: 'user_id = ? AND server_followup_id = ?',
        whereArgs: [trimmedUser, trimmedFollowup],
        limit: 1,
      );
      if (rows.isNotEmpty) return true;
    }

    return false;
  }

  Future<void> clearUser(String userId) async {
    final trimmedUser = userId.trim();
    if (trimmedUser.isEmpty) return;
    final db = await _openDatabase();
    await db.delete(
      'notification_dedup',
      where: 'user_id = ?',
      whereArgs: [trimmedUser],
    );
  }
}

/// Adapter pembersihan data deduplikasi notifikasi saat akun logout.
class NotificationDedupAccountDataAdapter implements AccountDataPort {
  const NotificationDedupAccountDataAdapter(this._store);

  final NotificationDedupStore _store;

  @override
  Future<int> countUnsent(String userId) async => 0;

  @override
  Future<void> clearAccount(String userId) => _store.clearUser(userId);
}
