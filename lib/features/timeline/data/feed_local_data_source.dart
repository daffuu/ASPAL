import 'dart:io';

import 'package:sqflite/sqflite.dart';

import '../../reports/domain/models/sync_status.dart';
import '../domain/models/feed_post.dart';
import '../domain/models/followup.dart';
import '../domain/models/road_condition.dart';
import 'timeline_file_cleanup.dart';
import 'timeline_mapper.dart';

/// Batas cache publik per akun sesuai KEPUTUSAN_TEKNIS_ASPAL.md.
const int kMaxCachedFeedPosts = 100;
const int kMaxCachedFeedImageBytes = 100000000;

class FeedLocalDataSource {
  const FeedLocalDataSource(
    this._openDatabase, {
    this.maxPosts = kMaxCachedFeedPosts,
    this.maxImageBytes = kMaxCachedFeedImageBytes,
  });

  final Future<Database> Function() _openDatabase;
  final int maxPosts;
  final int maxImageBytes;

  Future<void> upsertPosts(String ownerUserId, List<FeedPost> posts) async {
    if (posts.isEmpty) return;
    final db = await _openDatabase();
    final removedPaths = <String?>[];
    await db.transaction((tx) async {
      for (final post in posts) {
        final existing = await tx.query(
          'feed_posts',
          columns: ['thumbnail_path'],
          where: 'cache_owner_user_id = ? AND server_report_id = ?',
          whereArgs: [ownerUserId, post.serverReportId],
        );
        if (existing.isNotEmpty) {
          final oldThumb = existing.single['thumbnail_path'] as String?;
          if (oldThumb != post.thumbnailPath) removedPaths.add(oldThumb);
        }
        await tx.insert('feed_posts', {
          'cache_owner_user_id': ownerUserId,
          ...feedPostToRow(post),
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }
      removedPaths.addAll(await _evictOverflow(tx, ownerUserId));
    });
    await discardUnreferencedTimelineFiles(db, removedPaths);
  }

  Future<List<FeedPost>> listPosts(
    String ownerUserId, {
    String? category,
    String? severity,
    RoadCondition? roadCondition,
    int? limit,
    int? offset,
  }) async {
    final where = <String>['cache_owner_user_id = ?'];
    final args = <Object?>[ownerUserId];
    if (category != null) {
      where.add('category = ?');
      args.add(category);
    }
    if (severity != null) {
      where.add('severity = ?');
      args.add(severity);
    }
    if (roadCondition != null) {
      where.add('road_condition = ?');
      args.add(roadCondition.databaseValue);
    }
    final rows = await (await _openDatabase()).query(
      'feed_posts',
      where: where.join(' AND '),
      whereArgs: args,
      orderBy: "rtrim(created_at, 'Z') DESC, server_report_id DESC",
      limit: limit,
      offset: offset,
    );
    return rows.map(feedPostFromRow).toList();
  }

  Future<FeedPost?> getPostByServerId(
    String ownerUserId,
    String serverReportId,
  ) async {
    final rows = await (await _openDatabase()).query(
      'feed_posts',
      where: 'cache_owner_user_id = ? AND server_report_id = ?',
      whereArgs: [ownerUserId, serverReportId],
    );
    return rows.isEmpty ? null : feedPostFromRow(rows.single);
  }

  /// Fallback lokal dari tabel `reports` milik pengguna aktif saat laporan TERKIRIM
  /// dibuka offline tetapi belum ada di cache `feed_posts` (FR-19).
  Future<FeedPost?> getOwnedReportPostByServerId(
    String ownerUserId,
    String serverReportId, {
    String? mediaBaseUrl,
  }) async {
    try {
      final rows = await (await _openDatabase()).query(
        'reports',
        where: 'user_id = ? AND server_report_id = ?',
        whereArgs: [ownerUserId, serverReportId],
        limit: 1,
      );
      if (rows.isEmpty) return null;
      final row = rows.single;
      final createdAt =
          DateTime.tryParse(row['created_at'] as String? ?? '')?.toUtc() ??
          DateTime.now().toUtc();
      final cachedAt =
          DateTime.tryParse(
            (row['synced_at'] ?? row['updated_at'] ?? row['created_at'])
                    as String? ??
                '',
          )?.toUtc() ??
          createdAt;
      final thumbPath = (row['thumbnail_path'] as String?)?.trim();
      final localPhotoPath = (row['photo_local_path'] as String?)?.trim();
      final resolvedThumbPath = (thumbPath != null && thumbPath.isNotEmpty)
          ? thumbPath
          : ((localPhotoPath != null && localPhotoPath.isNotEmpty)
                ? localPhotoPath
                : null);
      final category = (row['category'] as String?)?.trim();
      return FeedPost(
        serverReportId: serverReportId,
        userId: ownerUserId,
        displayName: 'Anda',
        category: (category != null && category.isNotEmpty)
            ? category
            : 'Laporan Kerusakan',
        severity: (row['severity'] as String?) ?? '',
        description: row['description'] as String?,
        latitude: (row['latitude'] as num?)?.toDouble() ?? 0,
        longitude: (row['longitude'] as num?)?.toDouble() ?? 0,
        photoUrl: resolveTimelineMediaUrl(
          row['photo_remote_url'] ?? row['thumbnail_url'],
          mediaBaseUrl: mediaBaseUrl,
        ),
        thumbnailUrl: resolveTimelineMediaUrl(
          row['thumbnail_url'],
          mediaBaseUrl: mediaBaseUrl,
        ),
        thumbnailPath: resolvedThumbPath,
        roadCondition: _parseRoadConditionOrDefault(
          row['road_condition'] as String?,
        ),
        createdAt: createdAt,
        cachedAt: cachedAt,
      );
    } on DatabaseException {
      return null;
    }
  }

  RoadCondition _parseRoadConditionOrDefault(String? raw) {
    if (raw == null || raw.trim().isEmpty) return RoadCondition.masihRusak;
    try {
      return RoadCondition.fromDatabase(raw.trim());
    } on FormatException {
      return RoadCondition.masihRusak;
    }
  }

  Future<DateTime?> getLatestCachedAt(String ownerUserId) async {
    final rows = await (await _openDatabase()).query(
      'feed_posts',
      columns: ['cached_at'],
      where: 'cache_owner_user_id = ?',
      whereArgs: [ownerUserId],
      orderBy: "rtrim(cached_at, 'Z') DESC",
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return DateTime.parse(rows.single['cached_at'] as String).toUtc();
  }

  Future<void> upsertCachedFollowups(
    String ownerUserId,
    List<Followup> followups,
  ) async {
    if (followups.isEmpty) return;
    final db = await _openDatabase();
    final removedPaths = <String?>[];
    await db.transaction((tx) async {
      removedPaths.addAll(
        await _upsertCachedFollowupsInTx(tx, ownerUserId, followups),
      );
      removedPaths.addAll(await _evictOverflow(tx, ownerUserId));
    });
    await discardUnreferencedTimelineFiles(db, removedPaths);
  }

  /// Menyelaraskan cache tindak lanjut untuk satu laporan dengan daftar otoritatif
  /// server: menghapus baris cache/TERKIRIM yang sudah dihapus di server sambil
  /// mempertahankan seluruh tindak lanjut lokal yang belum terkirim.
  Future<void> reconcileCachedFollowups(
    String ownerUserId,
    String serverReportId,
    List<Followup> serverFollowups,
  ) async {
    final db = await _openDatabase();
    if (serverFollowups.isEmpty) {
      final probe = await db.query(
        'followups',
        columns: ['followup_id'],
        where: "cache_owner_user_id = ? AND server_report_id = ? AND (cached_at IS NOT NULL OR sync_status = 'TERKIRIM')",
        whereArgs: [ownerUserId, serverReportId],
        limit: 1,
      );
      if (probe.isEmpty) return;
    }
    final removedPaths = <String?>[];
    final authoritativeServerIds = <String>{
      for (final item in serverFollowups)
        if (item.serverFollowupId != null &&
            item.serverFollowupId!.trim().isNotEmpty)
          item.serverFollowupId!.trim(),
    };
    final authoritativeNoServerIdFollowupIds = <String>{
      for (final item in serverFollowups)
        if (item.serverFollowupId == null ||
            item.serverFollowupId!.trim().isEmpty)
          item.followupId,
    };
    final allAuthoritativeFollowupIds = <String>{
      for (final item in serverFollowups) item.followupId,
    };

    await db.transaction((tx) async {
      final existingRows = await tx.query(
        'followups',
        columns: [
          'followup_id',
          'server_followup_id',
          'sync_status',
          'cached_at',
          'thumbnail_path',
          'photo_local_path',
        ],
        where: 'cache_owner_user_id = ? AND server_report_id = ?',
        whereArgs: [ownerUserId, serverReportId],
      );

      for (final row in existingRows) {
        final isLocalUnsent =
            row['cached_at'] == null &&
            row['sync_status'] != SyncStatus.terkirim.databaseValue;
        if (isLocalUnsent) continue;

        final rowFollowupId = row['followup_id'] as String;
        final rowServerId = (row['server_followup_id'] as String?)?.trim();
        final stillExistsOnServer =
            (rowServerId != null && rowServerId.isNotEmpty)
            ? (authoritativeServerIds.contains(rowServerId) ||
                  authoritativeNoServerIdFollowupIds.contains(rowFollowupId))
            : allAuthoritativeFollowupIds.contains(rowFollowupId);

        if (!stillExistsOnServer) {
          removedPaths.add(row['thumbnail_path'] as String?);
          removedPaths.add(row['photo_local_path'] as String?);
          await tx.delete(
            'followups',
            where: 'cache_owner_user_id = ? AND followup_id = ?',
            whereArgs: [ownerUserId, rowFollowupId],
          );
        }
      }

      if (serverFollowups.isNotEmpty) {
        removedPaths.addAll(
          await _upsertCachedFollowupsInTx(tx, ownerUserId, serverFollowups),
        );
        removedPaths.addAll(await _evictOverflow(tx, ownerUserId));
      }
    });
    await discardUnreferencedTimelineFiles(db, removedPaths);
  }

  Future<List<String?>> _upsertCachedFollowupsInTx(
    Transaction tx,
    String ownerUserId,
    List<Followup> followups,
  ) async {
    final removedPaths = <String?>[];
    for (final item in followups) {
      final existing = await tx.query(
        'followups',
        columns: ['cached_at', 'thumbnail_path'],
        where: 'cache_owner_user_id = ? AND followup_id = ?',
        whereArgs: [ownerUserId, item.followupId],
      );
      // Jangan timpa transaksi lokal milik sendiri (cached_at == null).
      if (existing.isNotEmpty && existing.single['cached_at'] == null) {
        continue;
      }
      if (existing.isNotEmpty) {
        final oldThumb = existing.single['thumbnail_path'] as String?;
        if (oldThumb != item.content.thumbnailPath) {
          removedPaths.add(oldThumb);
        }
      }
      final cached = Followup(
        followupId: item.followupId,
        serverReportId: item.serverReportId,
        serverFollowupId: item.serverFollowupId,
        userId: item.userId,
        displayName: item.displayName,
        content: item.content,
        photoRemoteUrl: item.photoRemoteUrl,
        syncStatus: SyncStatus.terkirim,
        createdAt: item.createdAt,
        updatedAt: item.updatedAt,
        syncedAt: item.syncedAt,
        cachedAt: (item.cachedAt ?? DateTime.now()).toUtc(),
      );
      await tx.insert('followups', {
        'cache_owner_user_id': ownerUserId,
        ...followupToRow(cached),
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    }
    return removedPaths;
  }

  Future<List<Followup>> listPublicFollowups(
    String ownerUserId,
    String serverReportId,
  ) async {
    final rows = await (await _openDatabase()).query(
      'followups',
      where: 'cache_owner_user_id = ? AND server_report_id = ?',
      whereArgs: [ownerUserId, serverReportId],
      orderBy: "rtrim(created_at, 'Z') ASC, followup_id ASC",
    );
    return rows.map(followupFromRow).toList();
  }

  Future<bool> updateRoadCondition(
    String ownerUserId,
    String serverReportId,
    RoadCondition condition, {
    int? followupCount,
  }) async {
    final count = await (await _openDatabase()).update(
      'feed_posts',
      {
        'road_condition': condition.databaseValue,
        'followup_count': ?followupCount,
      },
      where: 'cache_owner_user_id = ? AND server_report_id = ?',
      whereArgs: [ownerUserId, serverReportId],
    );
    return count > 0;
  }

  Future<void> clearAccountCache(String ownerUserId) async {
    final db = await _openDatabase();
    final removedPaths = <String?>[];
    await db.transaction((tx) async {
      final postRows = await tx.query(
        'feed_posts',
        columns: ['thumbnail_path'],
        where: 'cache_owner_user_id = ?',
        whereArgs: [ownerUserId],
      );
      final fuRows = await tx.query(
        'followups',
        columns: ['thumbnail_path'],
        where: 'cache_owner_user_id = ? AND cached_at IS NOT NULL',
        whereArgs: [ownerUserId],
      );
      for (final row in [...postRows, ...fuRows]) {
        removedPaths.add(row['thumbnail_path'] as String?);
      }
      await tx.delete(
        'feed_posts',
        where: 'cache_owner_user_id = ?',
        whereArgs: [ownerUserId],
      );
      await tx.delete(
        'followups',
        where: 'cache_owner_user_id = ? AND cached_at IS NOT NULL',
        whereArgs: [ownerUserId],
      );
    });
    await discardUnreferencedTimelineFiles(db, removedPaths);
  }

  Future<List<String?>> _evictOverflow(
    Transaction tx,
    String ownerUserId,
  ) async {
    final evictedPaths = <String?>[];
    final ordered = List<Map<String, Object?>>.from(
      await tx.query(
        'feed_posts',
        columns: ['server_report_id', 'thumbnail_path'],
        where: 'cache_owner_user_id = ?',
        whereArgs: [ownerUserId],
        orderBy: "rtrim(created_at, 'Z') DESC, server_report_id DESC",
      ),
    );

    // 1. Batas jumlah laporan cache: buang tertua lebih dari maxPosts.
    while (ordered.length > maxPosts) {
      final oldest = ordered.removeLast();
      evictedPaths.addAll(
        await _evictPost(
          tx,
          ownerUserId,
          oldest['server_report_id'] as String,
          oldest['thumbnail_path'] as String?,
        ),
      );
    }

    // 2. Batas ukuran gambar cache (100 MB): hitung file unik cache milik akun.
    while (ordered.isNotEmpty) {
      final totalBytes = await _cachedImageBytes(tx, ownerUserId);
      if (totalBytes <= maxImageBytes) break;
      final oldest = ordered.removeLast();
      evictedPaths.addAll(
        await _evictPost(
          tx,
          ownerUserId,
          oldest['server_report_id'] as String,
          oldest['thumbnail_path'] as String?,
        ),
      );
    }
    return evictedPaths;
  }

  Future<List<String?>> _evictPost(
    Transaction tx,
    String ownerUserId,
    String serverReportId,
    String? postThumb,
  ) async {
    final fuThumbs = await tx.query(
      'followups',
      columns: ['thumbnail_path'],
      where: 'cache_owner_user_id = ? AND server_report_id = ? AND cached_at IS NOT NULL',
      whereArgs: [ownerUserId, serverReportId],
    );
    await tx.delete(
      'followups',
      where: 'cache_owner_user_id = ? AND server_report_id = ? AND cached_at IS NOT NULL',
      whereArgs: [ownerUserId, serverReportId],
    );
    await tx.delete(
      'feed_posts',
      where: 'cache_owner_user_id = ? AND server_report_id = ?',
      whereArgs: [ownerUserId, serverReportId],
    );
    return [
      postThumb,
      for (final r in fuThumbs) r['thumbnail_path'] as String?,
    ];
  }

  Future<int> _cachedImageBytes(Transaction tx, String ownerUserId) async {
    final postRows = await tx.query(
      'feed_posts',
      columns: ['thumbnail_path'],
      where: 'cache_owner_user_id = ? AND thumbnail_path IS NOT NULL',
      whereArgs: [ownerUserId],
    );
    final fuRows = await tx.query(
      'followups',
      columns: ['thumbnail_path'],
      where: 'cache_owner_user_id = ? AND cached_at IS NOT NULL AND thumbnail_path IS NOT NULL',
      whereArgs: [ownerUserId],
    );
    final uniquePaths = {
      for (final row in [...postRows, ...fuRows])
        if ((row['thumbnail_path'] as String?)?.trim().isNotEmpty == true)
          row['thumbnail_path'] as String,
    };
    var total = 0;
    for (final filePath in uniquePaths) {
      final file = File(filePath);
      if (await file.exists()) {
        total += await file.length();
      }
    }
    return total;
  }
}
