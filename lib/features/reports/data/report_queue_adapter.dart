import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import '../../../core/contracts/contracts.dart';
import '../../../core/database/app_database.dart';
import 'report_retention.dart';
import 'report_quota.dart';
import 'report_photos.dart';

class ReportQueueAdapter implements QueueAdapter {
  ReportQueueAdapter(
    this.store,
    this.sessions, {
    this.clock = DateTime.now,
    this.photos = const ReportPhotos(),
  });
  final ReportPhotos photos;
  final AppDatabase store;
  final SessionPort sessions;
  final DateTime Function() clock;

  @override
  SyncKind get kind => SyncKind.report;

  Future<bool> _active(String user, int generation) async {
    final session = await sessions.currentSession();
    return session != null &&
        session.isAuthenticated &&
        session.userId == user &&
        session.sessionGeneration == generation;
  }

  Future<List<QueueItem>> _due(
    DatabaseExecutor db,
    String user,
    DateTime now, {
    int? limit,
  }) async {
    // Normalize variable-width ISO fractions written by v1 before comparing.
    final stamp = now.toUtc().toIso8601String();
    final rows = await db.query(
      'reports',
      where: """user_id=? AND sync_status='MENUNGGU_SINYAL'
      AND (next_retry_at IS NULL OR rtrim(next_retry_at,'Z') <= rtrim(?,'Z'))""",
      whereArgs: [user, stamp],
      orderBy: 'created_at, report_id',
      limit: limit,
    );
    return rows.map((r) => _item(r, SyncStatus.menungguSinyal)).toList();
  }

  QueueItem _item(Map<String, Object?> row, SyncStatus status) => QueueItem(
    kind: kind,
    clientUuid: row['report_id'] as String,
    userId: row['user_id'] as String,
    syncStatus: status,
    photoPath: row['photo_local_path'] as String?,
    retryCount: row['retry_count'] as int,
    createdAt: DateTime.parse(row['created_at'] as String),
    nextRetryAt: DateTime.tryParse(row['next_retry_at'] as String? ?? ''),
    payload: reportPayload(row),
  );

  @override
  Future<List<QueueItem>> claimDue(
    String userId,
    DateTime now,
    Duration lease,
  ) async => _due(await store.database, userId, now);

  @override
  Future<QueueClaim?> claimNextDue(
    String userId,
    DateTime now,
    Duration lease,
    int sessionGeneration,
  ) async {
    if (lease <= Duration.zero) throw ArgumentError.value(lease, 'lease');
    return (await store.database).transaction((tx) async {
      if (!await _active(userId, sessionGeneration)) return null;
      final candidates = await _due(tx, userId, now, limit: 1);
      if (candidates.isEmpty) return null;
      final id = candidates.single.clientUuid;
      final token = const Uuid().v4();
      final expires = now.add(lease);
      final changed = await tx.update(
        'reports',
        {
          'sync_status': 'MENGIRIM',
          'lease_id': token,
          'lease_until_us': expires.microsecondsSinceEpoch,
          'session_generation': sessionGeneration,
        },
        where: "report_id=? AND user_id=? AND sync_status='MENUNGGU_SINYAL'",
        whereArgs: [id, userId],
      );
      if (changed == 0) return null;
      final row = (await tx.query(
        'reports',
        where: 'report_id=? AND user_id=?',
        whereArgs: [id, userId],
      )).single;
      return QueueClaim(
        item: _item(row, SyncStatus.mengirim),
        leaseId: token,
        leaseExpiresAt: expires,
        sessionGeneration: sessionGeneration,
      );
    });
  }

  static const _clearLease = {
    'lease_id': null,
    'lease_until_us': null,
    'session_generation': null,
  };

  @override
  Future<int> recoverExpiredClaims(String userId, DateTime now) async =>
      (await store.database).update(
        'reports',
        {..._clearLease, 'sync_status': 'MENUNGGU_SINYAL'},
        where: "user_id=? AND sync_status='MENGIRIM' AND (lease_until_us IS NULL OR lease_until_us<=?)",
        whereArgs: [userId, now.microsecondsSinceEpoch],
      );

  @override
  Future<int> countPending(String userId) async => Sqflite.firstIntValue(
    await (await store.database).rawQuery(
      "SELECT count(*) FROM reports WHERE user_id=? AND sync_status='MENUNGGU_SINYAL'",
      [userId],
    ),
  )!;

  @override
  Future<void> markSent(QueueClaim claim, SyncReceipt receipt) async {
    if (receipt.clientUuid != claim.item.clientUuid ||
        receipt.serverId.isEmpty) {
      throw ArgumentError('Receipt tidak cocok');
    }
    await _finish(claim, SyncStatus.terkirim, receipt: receipt);
    await recoverRetention(store, photos, claim.item.userId);
  }

  @override
  Future<void> markRetry(
    QueueClaim claim,
    ApiFailure error,
    DateTime nextRetryAt,
  ) => _finish(
    claim,
    SyncStatus.menungguSinyal,
    error: error,
    next: nextRetryAt,
  );

  @override
  Future<void> markFailed(QueueClaim claim, ApiFailure error) =>
      _finish(claim, SyncStatus.gagalTerkirim, error: error);

  @override
  Future<void> releaseClaim(QueueClaim claim) =>
      _finish(claim, SyncStatus.menungguSinyal);

  Future<void> _finish(
    QueueClaim claim,
    SyncStatus status, {
    ApiFailure? error,
    DateTime? next,
    SyncReceipt? receipt,
  }) async {
    final item = claim.item;
    await (await store.database).transaction((tx) async {
      if (item.kind != kind ||
          !await _active(item.userId, claim.sessionGeneration)) {
        return;
      }
      final now = clock().toUtc();
      final stamp = now.toIso8601String();
      final attempt = error != null || receipt != null;
      final synced = receipt?.syncedAt.toUtc().toIso8601String();
      final changed = await tx.update(
        'reports',
        {
          ..._clearLease,
          'sync_status': status.databaseValue,
          'updated_at': stamp,
          if (attempt) ...{
            'last_attempt_at': stamp,
            'next_retry_at': next?.toUtc().toIso8601String(),
            'last_error_message': error?.message,
          },
          if (error != null) 'retry_count': item.retryCount + 1,
          if (receipt != null) ...{
            'server_report_id': receipt.serverId,
            'synced_at': synced,
            'photo_remote_url': receipt.photoRemoteUrl,
            'thumbnail_url': receipt.thumbnailUrl,
            'road_condition': receipt.roadCondition,
          },
        },
        where: "report_id=? AND user_id=? AND sync_status='MENGIRIM' AND lease_id=? AND session_generation=? AND lease_until_us>?",
        whereArgs: [
          item.clientUuid,
          item.userId,
          claim.leaseId,
          claim.sessionGeneration,
          now.microsecondsSinceEpoch,
        ],
      );
      if (changed == 0 || !attempt) return;
      await tx.insert('sync_attempts', {
        'entity_type': 'report',
        'entity_id': item.clientUuid,
        'attempt_no': item.retryCount + 1,
        'attempted_at': stamp,
        'trigger': 'queue',
        'result': status.databaseValue,
        'http_status': error?.httpStatus,
        'error_code': error?.code,
        'error_message': error?.message,
      });
      if (receipt != null) {
        await tx.insert('account_state', {
          'user_id': item.userId,
        }, conflictAlgorithm: ConflictAlgorithm.ignore);
        await tx.update(
          'account_state',
          {'last_sync_at': synced},
          where: 'user_id=? AND (last_sync_at IS NULL OR rtrim(last_sync_at,\'Z\') < rtrim(?,\'Z\'))',
          whereArgs: [item.userId, synced],
        );
      }
    });
  }
}
