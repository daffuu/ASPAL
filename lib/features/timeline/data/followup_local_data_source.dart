import 'dart:io';

import 'package:sqflite/sqflite.dart';

import '../../reports/domain/models/sync_status.dart';
import '../domain/models/followup.dart';
import '../domain/models/followup_validation.dart';
import 'timeline_file_cleanup.dart';
import 'timeline_mapper.dart';

/// Provider item kuota gabungan yang kompatibel 1:1 dengan `FollowupQuotaProvider` pada `ReportQuota` (Hasyfi).
Future<List<({Map<String, Object?> payload, Map<String, int> files})>>
followupQuotaItems(DatabaseExecutor db, String userId) async {
  final rows = await db.query(
    'followups',
    where: "cache_owner_user_id = ? AND user_id = ? AND cached_at IS NULL AND sync_status <> 'TERKIRIM'",
    whereArgs: [userId, userId],
  );
  return [
    for (final row in rows)
      (
        payload: {
          for (final key in [
            'followup_id',
            'server_report_id',
            'road_condition',
            'note',
            'created_at',
          ])
            key: row[key],
        },
        files: {
          if (row['photo_local_path'] case final String photoPath
              when photoPath.trim().isNotEmpty)
            photoPath: (row['photo_size_bytes'] as num?)?.toInt() ?? 0,
        },
      ),
  ];
}

class FollowupLocalDataSource {
  const FollowupLocalDataSource(this._openDatabase);

  final Future<Database> Function() _openDatabase;

  static const _ownedRow =
      'cache_owner_user_id = ? AND user_id = ? AND cached_at IS NULL';
  static const _ownedById = '$_ownedRow AND followup_id = ?';
  static const _editable =
      "$_ownedById AND sync_status IN ('DRAFT', 'GAGAL_TERKIRIM')";
  static const _claimed =
      "$_ownedById AND sync_status = 'MENGIRIM' AND lease_id = ? AND session_generation = ?";

  Future<void> insert(Followup followup) async {
    if (followup.syncStatus == SyncStatus.menungguSinyal) {
      validateFollowupSubmission(followup.serverReportId, followup.content);
    } else {
      validateFollowupDraft(followup.serverReportId, followup.content);
    }
    await (await _openDatabase()).insert('followups', {
      'cache_owner_user_id': followup.userId,
      ...followupToRow(followup),
      'cached_at': null,
    });
  }

  Future<Followup?> getById(String userId, String followupId) async {
    final rows = await (await _openDatabase()).query(
      'followups',
      where: _ownedById,
      whereArgs: [userId, userId, followupId],
    );
    return rows.isEmpty ? null : followupFromRow(rows.single);
  }

  Future<List<Followup>> listOwned(String userId, {SyncStatus? status}) async {
    final rows = await (await _openDatabase()).query(
      'followups',
      where: status == null ? _ownedRow : '$_ownedRow AND sync_status = ?',
      whereArgs: [userId, userId, if (status != null) status.databaseValue],
      orderBy: "rtrim(created_at, 'Z') DESC, followup_id ASC",
    );
    return rows.map(followupFromRow).toList();
  }

  Future<List<Followup>> listUnsent(String userId) async {
    final rows = await (await _openDatabase()).query(
      'followups',
      where: '$_ownedRow AND sync_status <> ?',
      whereArgs: [userId, userId, SyncStatus.terkirim.databaseValue],
      orderBy: "rtrim(created_at, 'Z') DESC, followup_id ASC",
    );
    return rows.map(followupFromRow).toList();
  }

  Future<List<Followup>> listDue(String userId, DateTime now) async {
    final nowIso = now.toUtc().toIso8601String();
    final rows = await (await _openDatabase()).query(
      'followups',
      where:
          "$_ownedRow AND sync_status = 'MENUNGGU_SINYAL' AND (next_retry_at IS NULL OR rtrim(next_retry_at, 'Z') <= rtrim(?, 'Z'))",
      whereArgs: [userId, userId, nowIso],
      orderBy: "rtrim(created_at, 'Z') ASC, followup_id ASC",
    );
    return rows.map(followupFromRow).toList();
  }

  Future<bool> update(
    String userId,
    String followupId,
    FollowupContent content, {
    bool queue = false,
  }) async {
    final db = await _openDatabase();
    final args = [userId, userId, followupId];
    final result = await db.transaction((tx) async {
      final rows = await tx.query(
        'followups',
        columns: ['server_report_id', 'photo_local_path'],
        where: _editable,
        whereArgs: args,
      );
      if (rows.isEmpty) return (false, null);
      final serverReportId = rows.single['server_report_id'] as String;
      if (queue) {
        validateFollowupSubmission(serverReportId, content);
      } else {
        validateFollowupDraft(serverReportId, content);
      }
      await tx.update(
        'followups',
        {
          ...followupContentToRow(content),
          if (queue) ...{
            'sync_status': SyncStatus.menungguSinyal.databaseValue,
            'retry_count': 0,
            'next_retry_at': null,
            'last_error_message': null,
            'lease_id': null,
            'lease_expires_at': null,
            'session_generation': null,
          },
          'updated_at': DateTime.now().toUtc().toIso8601String(),
        },
        where: _editable,
        whereArgs: args,
      );
      return (true, rows.single['photo_local_path'] as String?);
    });
    if (result.$1 && result.$2 != content.photoLocalPath) {
      await discardUnreferencedTimelineFiles(db, [result.$2]);
    }
    return result.$1;
  }

  Future<bool> delete(String userId, String followupId) async {
    final db = await _openDatabase();
    final args = [userId, userId, followupId];
    final removedPaths = <String?>[];
    final deleted = await db.transaction((tx) async {
      final rows = await tx.query(
        'followups',
        columns: ['photo_local_path', 'thumbnail_path'],
        where: _editable,
        whereArgs: args,
      );
      if (rows.isEmpty) return false;
      for (final row in rows) {
        removedPaths.add(row['photo_local_path'] as String?);
        removedPaths.add(row['thumbnail_path'] as String?);
      }
      await tx.delete('followups', where: _editable, whereArgs: args);
      return true;
    });
    if (deleted) {
      await discardUnreferencedTimelineFiles(db, removedPaths);
    }
    return deleted;
  }

  Future<Followup?> claimDue(
    String userId, {
    required DateTime now,
    required String leaseId,
    required Duration leaseDuration,
    required int sessionGeneration,
  }) async {
    final nowUtc = now.toUtc();
    final nowIso = nowUtc.toIso8601String();
    final leaseExpiryIso = nowUtc.add(leaseDuration).toIso8601String();
    return (await _openDatabase()).transaction((tx) async {
      final rows = await tx.query(
        'followups',
        where:
            "$_ownedRow AND sync_status = 'MENUNGGU_SINYAL' AND (next_retry_at IS NULL OR rtrim(next_retry_at, 'Z') <= rtrim(?, 'Z'))",
        whereArgs: [userId, userId, nowIso],
        orderBy: "rtrim(created_at, 'Z') ASC, followup_id ASC",
        limit: 1,
      );
      if (rows.isEmpty) return null;
      final id = rows.single['followup_id'] as String;
      final updated = await tx.update(
        'followups',
        {
          'sync_status': SyncStatus.mengirim.databaseValue,
          'lease_id': leaseId,
          'lease_expires_at': leaseExpiryIso,
          'session_generation': sessionGeneration,
          'last_attempt_at': nowIso,
          'updated_at': nowIso,
        },
        where: "$_ownedById AND sync_status = 'MENUNGGU_SINYAL'",
        whereArgs: [userId, userId, id],
      );
      if (updated == 0) return null;
      final claimedRows = await tx.query(
        'followups',
        where: _ownedById,
        whereArgs: [userId, userId, id],
      );
      return followupFromRow(claimedRows.single);
    });
  }

  Future<bool> markSent({
    required String userId,
    required String followupId,
    required String leaseId,
    required int sessionGeneration,
    required String serverFollowupId,
    required DateTime syncedAt,
    String? photoRemoteUrl,
    String? thumbnailPath,
    required String trigger,
    int? httpStatus,
  }) async {
    final db = await _openDatabase();
    final syncedIso = syncedAt.toUtc().toIso8601String();
    String? originalPhotoToDelete;
    final ok = await db.transaction((tx) async {
      final rows = await tx.query(
        'followups',
        columns: ['photo_local_path', 'thumbnail_path'],
        where: _claimed,
        whereArgs: [userId, userId, followupId, leaseId, sessionGeneration],
      );
      if (rows.isEmpty) return false;
      originalPhotoToDelete = rows.single['photo_local_path'] as String?;
      final retainedThumb =
          thumbnailPath ?? rows.single['thumbnail_path'] as String?;
      await tx.update(
        'followups',
        {
          'server_followup_id': serverFollowupId,
          'synced_at': syncedIso,
          'updated_at': syncedIso,
          'photo_remote_url': photoRemoteUrl,
          'thumbnail_path': retainedThumb,
          // Foto asli dihapus pasca-receipt; metadata dan thumbnail dipertahankan.
          'photo_local_path': null,
          'photo_size_bytes': null,
          'sync_status': SyncStatus.terkirim.databaseValue,
          'next_retry_at': null,
          'last_error_message': null,
          'lease_id': null,
          'lease_expires_at': null,
          'session_generation': null,
        },
        where: _claimed,
        whereArgs: [userId, userId, followupId, leaseId, sessionGeneration],
      );
      await _recordAttempt(
        tx,
        followupId: followupId,
        attemptedAt: syncedIso,
        trigger: trigger,
        result: 'success',
        httpStatus: httpStatus,
      );
      await tx.insert(
        'account_state',
        {'user_id': userId},
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
      await tx.update(
        'account_state',
        {'last_sync_at': syncedIso},
        where:
            "user_id = ? AND (last_sync_at IS NULL OR rtrim(last_sync_at, 'Z') < rtrim(?, 'Z'))",
        whereArgs: [userId, syncedIso],
      );
      return true;
    });
    if (ok && originalPhotoToDelete != null) {
      await discardUnreferencedTimelineFiles(db, [originalPhotoToDelete]);
    }
    return ok;
  }

  Future<bool> markRetry({
    required String userId,
    required String followupId,
    required String leaseId,
    required int sessionGeneration,
    required DateTime nextRetryAt,
    required String errorCode,
    required String errorMessage,
    required String trigger,
    int? httpStatus,
    required DateTime attemptedAt,
  }) async {
    final attemptedIso = attemptedAt.toUtc().toIso8601String();
    final nextRetryIso = nextRetryAt.toUtc().toIso8601String();
    return (await _openDatabase()).transaction((tx) async {
      final rows = await tx.query(
        'followups',
        columns: ['retry_count'],
        where: _claimed,
        whereArgs: [userId, userId, followupId, leaseId, sessionGeneration],
      );
      if (rows.isEmpty) return false;
      final retryCount = (rows.single['retry_count'] as int) + 1;
      await tx.update(
        'followups',
        {
          'sync_status': SyncStatus.menungguSinyal.databaseValue,
          'retry_count': retryCount,
          'last_attempt_at': attemptedIso,
          'next_retry_at': nextRetryIso,
          'last_error_message': errorMessage,
          'updated_at': attemptedIso,
          'lease_id': null,
          'lease_expires_at': null,
          'session_generation': null,
        },
        where: _claimed,
        whereArgs: [userId, userId, followupId, leaseId, sessionGeneration],
      );
      await _recordAttempt(
        tx,
        followupId: followupId,
        attemptedAt: attemptedIso,
        trigger: trigger,
        result: 'retry',
        httpStatus: httpStatus,
        errorCode: errorCode,
        errorMessage: errorMessage,
      );
      return true;
    });
  }

  Future<bool> markFailed({
    required String userId,
    required String followupId,
    required String leaseId,
    required int sessionGeneration,
    required String errorCode,
    required String errorMessage,
    required String trigger,
    int? httpStatus,
    required DateTime attemptedAt,
    bool incrementRetry = true,
  }) async {
    final attemptedIso = attemptedAt.toUtc().toIso8601String();
    return (await _openDatabase()).transaction((tx) async {
      final rows = await tx.query(
        'followups',
        columns: ['retry_count'],
        where: _claimed,
        whereArgs: [userId, userId, followupId, leaseId, sessionGeneration],
      );
      if (rows.isEmpty) return false;
      final currentRetries = rows.single['retry_count'] as int;
      await tx.update(
        'followups',
        {
          'sync_status': SyncStatus.gagalTerkirim.databaseValue,
          'retry_count': incrementRetry ? currentRetries + 1 : currentRetries,
          'last_attempt_at': attemptedIso,
          'next_retry_at': null,
          'last_error_message': errorMessage,
          'updated_at': attemptedIso,
          'lease_id': null,
          'lease_expires_at': null,
          'session_generation': null,
        },
        where: _claimed,
        whereArgs: [userId, userId, followupId, leaseId, sessionGeneration],
      );
      await _recordAttempt(
        tx,
        followupId: followupId,
        attemptedAt: attemptedIso,
        trigger: trigger,
        result: 'failed',
        httpStatus: httpStatus,
        errorCode: errorCode,
        errorMessage: errorMessage,
      );
      return true;
    });
  }

  Future<bool> releaseClaim({
    required String userId,
    required String followupId,
    required String leaseId,
    required int sessionGeneration,
    required DateTime now,
  }) async {
    final updated = await (await _openDatabase()).update(
      'followups',
      {
        'sync_status': SyncStatus.menungguSinyal.databaseValue,
        'lease_id': null,
        'lease_expires_at': null,
        'session_generation': null,
        'updated_at': now.toUtc().toIso8601String(),
      },
      where: _claimed,
      whereArgs: [userId, userId, followupId, leaseId, sessionGeneration],
    );
    return updated > 0;
  }

  Future<int> recoverExpiredClaims(String userId, DateTime now) async {
    final nowIso = now.toUtc().toIso8601String();
    return (await _openDatabase()).update(
      'followups',
      {
        'sync_status': SyncStatus.menungguSinyal.databaseValue,
        'lease_id': null,
        'lease_expires_at': null,
        'session_generation': null,
        'updated_at': nowIso,
      },
      where:
          "$_ownedRow AND sync_status = 'MENGIRIM' AND (lease_expires_at IS NULL OR rtrim(lease_expires_at, 'Z') <= rtrim(?, 'Z'))",
      whereArgs: [userId, userId, nowIso],
    );
  }

  Future<int> countUnsent(String userId) async {
    final rows = await (await _openDatabase()).rawQuery(
      'SELECT COUNT(*) FROM followups WHERE $_ownedRow AND sync_status <> ?',
      [userId, userId, SyncStatus.terkirim.databaseValue],
    );
    return Sqflite.firstIntValue(rows) ?? 0;
  }

  Future<int> countPending(String userId) async {
    final rows = await (await _openDatabase()).rawQuery(
      'SELECT COUNT(*) FROM followups WHERE $_ownedRow AND sync_status = ?',
      [userId, userId, SyncStatus.menungguSinyal.databaseValue],
    );
    return Sqflite.firstIntValue(rows) ?? 0;
  }

  Future<int> countFailed(String userId) async {
    final rows = await (await _openDatabase()).rawQuery(
      'SELECT COUNT(*) FROM followups WHERE $_ownedRow AND sync_status = ?',
      [userId, userId, SyncStatus.gagalTerkirim.databaseValue],
    );
    return Sqflite.firstIntValue(rows) ?? 0;
  }

  Future<bool> requeueFailed(
    String userId,
    String followupId, {
    DateTime? now,
  }) async {
    final stamp = (now ?? DateTime.now()).toUtc().toIso8601String();
    return (await _openDatabase()).transaction((tx) async {
      final rows = await tx.query(
        'followups',
        where: '$_ownedRow AND followup_id = ? AND sync_status = ?',
        whereArgs: [
          userId,
          userId,
          followupId,
          SyncStatus.gagalTerkirim.databaseValue,
        ],
        limit: 1,
      );
      if (rows.isEmpty) return false;
      final item = followupFromRow(rows.single);
      validateFollowupSubmission(item.serverReportId, item.content);
      final photoPath = item.content.photoLocalPath;
      if (photoPath != null &&
          photoPath.isNotEmpty &&
          !await File(photoPath).exists()) {
        throw const FormatException('Foto lokal tindak lanjut tidak ditemukan.');
      }
      final updated = await tx.update(
        'followups',
        {
          'sync_status': SyncStatus.menungguSinyal.databaseValue,
          'retry_count': 0,
          'next_retry_at': null,
          'last_attempt_at': null,
          'last_error_message': null,
          'lease_id': null,
          'lease_expires_at': null,
          'session_generation': null,
          'updated_at': stamp,
        },
        where: '$_ownedRow AND followup_id = ? AND sync_status = ?',
        whereArgs: [
          userId,
          userId,
          followupId,
          SyncStatus.gagalTerkirim.databaseValue,
        ],
      );
      return updated > 0;
    });
  }

  Future<int> enqueueValidDrafts(String userId, {DateTime? now}) async {
    final stamp = (now ?? DateTime.now()).toUtc().toIso8601String();
    return (await _openDatabase()).transaction((tx) async {
      final rows = await tx.query(
        'followups',
        where: '$_ownedRow AND sync_status = ?',
        whereArgs: [userId, userId, SyncStatus.draft.databaseValue],
      );
      var skipped = 0;
      for (final row in rows) {
        final item = followupFromRow(row);
        try {
          validateFollowupSubmission(item.serverReportId, item.content);
          final photoPath = item.content.photoLocalPath;
          if (photoPath != null &&
              photoPath.isNotEmpty &&
              !await File(photoPath).exists()) {
            throw const FormatException('Foto tindak lanjut tidak ditemukan.');
          }
        } on FormatException {
          skipped++;
          continue;
        } on FileSystemException {
          skipped++;
          continue;
        }
        await tx.update(
          'followups',
          {
            'sync_status': SyncStatus.menungguSinyal.databaseValue,
            'retry_count': 0,
            'next_retry_at': null,
            'last_attempt_at': null,
            'last_error_message': null,
            'updated_at': stamp,
          },
          where: '$_ownedRow AND followup_id = ? AND sync_status = ?',
          whereArgs: [
            userId,
            userId,
            item.followupId,
            SyncStatus.draft.databaseValue,
          ],
        );
      }
      return skipped;
    });
  }

  Future<void> upsertRestoredSent(
    String userId,
    List<Followup> sentFollowups,
  ) async {
    if (sentFollowups.isEmpty) return;
    await (await _openDatabase()).transaction((tx) async {
      for (final item in sentFollowups) {
        final existing = await tx.query(
          'followups',
          columns: ['sync_status', 'cached_at'],
          where: 'cache_owner_user_id = ? AND followup_id = ?',
          whereArgs: [userId, item.followupId],
        );
        // Jangan timpa draft atau antrean lokal yang belum terkirim.
        if (existing.isNotEmpty &&
            existing.single['cached_at'] == null &&
            existing.single['sync_status'] !=
                SyncStatus.terkirim.databaseValue) {
          continue;
        }
        final restored = Followup(
          followupId: item.followupId,
          serverReportId: item.serverReportId,
          serverFollowupId: item.serverFollowupId,
          userId: userId,
          displayName: item.displayName,
          content: item.content,
          photoRemoteUrl: item.photoRemoteUrl,
          syncStatus: SyncStatus.terkirim,
          createdAt: item.createdAt,
          updatedAt: item.updatedAt,
          syncedAt: item.syncedAt ?? item.updatedAt,
          cachedAt: null,
        );
        await tx.insert('followups', {
          'cache_owner_user_id': userId,
          ...followupToRow(restored),
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }
    });
  }

  Future<void> clearUserData(String userId) async {
    final db = await _openDatabase();
    final removedPaths = <String?>[];
    await db.transaction((tx) async {
      final rows = await tx.query(
        'followups',
        columns: ['photo_local_path', 'thumbnail_path'],
        where: _ownedRow,
        whereArgs: [userId, userId],
      );
      for (final row in rows) {
        removedPaths.add(row['photo_local_path'] as String?);
        removedPaths.add(row['thumbnail_path'] as String?);
      }
      await tx.delete(
        'followups',
        where: _ownedRow,
        whereArgs: [userId, userId],
      );
    });
    await discardUnreferencedTimelineFiles(db, removedPaths);
  }

  Future<void> _recordAttempt(
    Transaction tx, {
    required String followupId,
    required String attemptedAt,
    required String trigger,
    required String result,
    int? httpStatus,
    String? errorCode,
    String? errorMessage,
  }) async {
    final nextNo =
        Sqflite.firstIntValue(
          await tx.rawQuery(
            "SELECT COALESCE(MAX(attempt_no), 0) + 1 FROM sync_attempts WHERE entity_type = 'followup' AND entity_id = ?",
            [followupId],
          ),
        ) ??
        1;
    await tx.insert('sync_attempts', {
      'entity_type': 'followup',
      'entity_id': followupId,
      'attempt_no': nextNo,
      'attempted_at': attemptedAt,
      'trigger': trigger,
      'result': result,
      'http_status': httpStatus,
      'error_code': errorCode,
      'error_message': errorMessage,
    });
  }
}
