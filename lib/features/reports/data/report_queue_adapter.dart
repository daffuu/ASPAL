import 'dart:io';

import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import '../../../core/contracts/contracts.dart';
import '../../../core/database/app_database.dart';
import '../domain/models/report_validation.dart';
import 'report_mapper.dart';
import 'report_retention.dart';
import 'report_quota.dart';
import 'report_photos.dart';

class ReportQueueAdapter implements ManageableQueueAdapter {
  ReportQueueAdapter(
    this.store,
    this.sessions, {
    this.clock = DateTime.now,
    this.photos = const ReportPhotos(),
    this.mediaBaseUrl,
  });
  final ReportPhotos photos;
  final AppDatabase store;
  final SessionPort sessions;
  final DateTime Function() clock;
  final String? mediaBaseUrl;
  final Map<String, int?> _claimLogoutEpochs = {};

  @override
  SyncKind get kind => SyncKind.report;

  Future<bool> _active(
    String user,
    int generation, {
    int? claimLogoutEpoch,
    bool allowExpiredRelease = false,
  }) async {
    final session = await sessions.currentSession();
    if (session == null) {
      return allowExpiredRelease;
    }
    if (!session.isAuthenticated || session.userId != user) {
      return false;
    }
    if (claimLogoutEpoch != null && session.logoutEpoch != null) {
      return session.logoutEpoch == claimLogoutEpoch &&
          session.sessionGeneration >= generation;
    }
    return session.sessionGeneration == generation;
  }

  String? _resolveUrl(String? raw) {
    if (raw == null || raw.isEmpty) return raw;
    final base = mediaBaseUrl;
    if (base == null || base.isEmpty) return raw;
    final parsed = Uri.tryParse(raw);
    if (parsed != null && parsed.hasScheme) return raw;
    final baseUri = Uri.tryParse(base);
    if (baseUri == null) return raw;
    return baseUri.resolve(raw).toString();
  }

  Future<List<QueueItem>> _due(
    DatabaseExecutor db,
    String user,
    DateTime now,
  ) async {
    // Normalize variable-width ISO fractions written by v1 before comparing.
    final stamp = now.toUtc().toIso8601String();
    final rows = await db.query(
      'reports',
      where: """user_id=? AND sync_status='MENUNGGU_SINYAL'
      AND (next_retry_at IS NULL OR rtrim(next_retry_at,'Z') <= rtrim(?,'Z'))""",
      whereArgs: [user, stamp],
      orderBy: 'created_at, report_id',
      limit: 1,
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
  Future<QueueClaim?> claimNextDue(
    String userId,
    DateTime now,
    Duration lease,
    int sessionGeneration,
  ) async {
    if (lease <= Duration.zero) throw ArgumentError.value(lease, 'lease');
    return (await store.database).transaction((tx) async {
      final session = await sessions.currentSession();
      if (session == null ||
          !session.isAuthenticated ||
          session.userId != userId ||
          session.sessionGeneration != sessionGeneration) {
        return null;
      }
      final candidates = await _due(tx, userId, now);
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
      _claimLogoutEpochs[token] = session.logoutEpoch;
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
  Future<int> countFailed(String userId) async => Sqflite.firstIntValue(
    await (await store.database).rawQuery(
      "SELECT count(*) FROM reports WHERE user_id=? AND sync_status='GAGAL_TERKIRIM'",
      [userId],
    ),
  )!;

  @override
  Future<bool> requeueFailed(String userId, String clientUuid) async {
    return (await store.database).transaction((tx) async {
      final rows = await tx.query(
        'reports',
        where: "report_id=? AND user_id=? AND sync_status='GAGAL_TERKIRIM'",
        whereArgs: [clientUuid, userId],
        limit: 1,
      );
      if (rows.isEmpty) return false;
      final report = reportFromRow(rows.single);
      validateSubmission(report.content);
      final photoPath = report.content.photoLocalPath;
      if (photoPath == null || !await File(photoPath).exists()) {
        throw const FormatException('Foto lokal laporan tidak ditemukan.');
      }
      final updated = await tx.update(
        'reports',
        {
          ..._clearLease,
          'sync_status': 'MENUNGGU_SINYAL',
          'retry_count': 0,
          'next_retry_at': null,
          'last_attempt_at': null,
          'last_error_message': null,
          'updated_at': clock().toUtc().toIso8601String(),
        },
        where: "report_id=? AND user_id=? AND sync_status='GAGAL_TERKIRIM'",
        whereArgs: [clientUuid, userId],
      );
      return updated > 0;
    });
  }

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
      _finish(claim, SyncStatus.menungguSinyal, allowExpiredRelease: true);

  Future<void> _finish(
    QueueClaim claim,
    SyncStatus status, {
    ApiFailure? error,
    DateTime? next,
    SyncReceipt? receipt,
    bool allowExpiredRelease = false,
  }) async {
    final item = claim.item;
    final claimLogoutEpoch = _claimLogoutEpochs.remove(claim.leaseId);
    await (await store.database).transaction((tx) async {
      if (item.kind != kind ||
          !await _active(
            item.userId,
            claim.sessionGeneration,
            claimLogoutEpoch: claimLogoutEpoch,
            allowExpiredRelease: allowExpiredRelease,
          )) {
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
            'photo_remote_url': _resolveUrl(receipt.photoRemoteUrl),
            'thumbnail_url': _resolveUrl(receipt.thumbnailUrl),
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
