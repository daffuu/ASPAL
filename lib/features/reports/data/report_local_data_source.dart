import 'dart:io';

import 'package:flutter/foundation.dart';

import '../domain/models/report_validation.dart';
import 'report_quota.dart';
import 'report_retention.dart';

import 'report_photos.dart';

import 'package:sqflite/sqflite.dart';

import '../../../core/database/app_database.dart';
import '../domain/models/report.dart';
import '../domain/models/sync_status.dart';
import 'report_mapper.dart';

class ReportLocalDataSource {
  const ReportLocalDataSource(
    AppDatabase database, {
    ReportQuota? quota,
    this.photos = const ReportPhotos(),
  }) : _database = database,
       _providedQuota = quota;
  final ReportQuota? _providedQuota;
  ReportQuota get quota => _providedQuota ?? ReportQuota(_database);
  final ReportPhotos photos;
  final AppDatabase _database;
  static const _owned = 'report_id = ? AND user_id = ?';
  static const _editable =
      "$_owned AND sync_status IN ('DRAFT', 'GAGAL_TERKIRIM')";

  Future<Map<String, Object?>> _compatibleRow(
    DatabaseExecutor tx,
    Map<String, Object?> values,
  ) async {
    final columns = (await tx.rawQuery('PRAGMA table_info(reports)'))
        .map((row) => row['name'] as String?)
        .toSet();
    if (columns.contains('photo_source') &&
        columns.contains('location_confirmed')) {
      return values;
    }
    return {
      for (final entry in values.entries)
        if (columns.contains(entry.key)) entry.key: entry.value,
    };
  }

  Future<void> insert(Report report) async {
    await (await _database.database).transaction((tx) async {
      await tx.insert('reports', await _compatibleRow(tx, reportToRow(report)));
      await quota.check(tx, report.userId);
    });
  }

  Future<Report?> getById(String userId, String reportId) async {
    final rows = await (await _database.database).query(
      'reports',
      where: _owned,
      whereArgs: [reportId, userId],
    );
    return rows.isEmpty ? null : reportFromRow(rows.single);
  }

  Future<List<Report>> list(String userId, {SyncStatus? status}) async {
    await recoverRetention(_database, photos, userId);
    final rows = await (await _database.database).query(
      'reports',
      where: status == null ? 'user_id = ?' : 'user_id = ? AND sync_status = ?',
      whereArgs: [userId, if (status != null) status.databaseValue],
      // ISO UTC uses 3 or 6 fractional digits. Ignore Z so an exact
      // millisecond sorts before later microseconds in that millisecond.
      orderBy: "rtrim(created_at, 'Z') DESC, report_id ASC",
    );
    return rows.map(reportFromRow).toList();
  }

  Future<bool> update(
    String userId,
    String reportId,
    ReportContent content, {
    bool queue = false,
  }) async {
    final where = queue ? "$_owned AND sync_status = 'DRAFT'" : _editable;
    final args = [reportId, userId];
    final result = await (await _database.database).transaction((tx) async {
      final rows = await tx.query(
        'reports',
        columns: ['photo_local_path'],
        where: where,
        whereArgs: args,
      );
      if (rows.isEmpty) return (false, null);
      await tx.update(
        'reports',
        await _compatibleRow(tx, {
          ...contentToRow(content),
          if (queue) 'sync_status': SyncStatus.menungguSinyal.databaseValue,
          'updated_at': DateTime.now().toUtc().toIso8601String(),
        }),
        where: where,
        whereArgs: args,
      );
      await quota.check(tx, userId);
      return (true, rows.single['photo_local_path'] as String?);
    });
    if (result.$2 != content.photoLocalPath) await _discard(result.$2);
    return result.$1;
  }

  Future<void> _discard(String? name) async {
    try {
      await photos.discard(name);
    } catch (error) {
      // The row has committed. Never retry the write or remove its new photo.
      debugPrint('Pembersihan foto laporan tertunda: $error');
    }
  }

  Future<int> enqueue(
    String user,
    Set<String> failed, {
    required bool includeDrafts,
  }) async {
    return (await _database.database).transaction((tx) async {
      final rows = await tx.query(
        'reports',
        where: "user_id=? AND sync_status IN ('DRAFT','GAGAL_TERKIRIM')",
        whereArgs: [user],
      );
      var skipped = 0;
      for (final row in rows) {
        final report = reportFromRow(row);
        if (report.syncStatus == SyncStatus.draft
            ? !includeDrafts
            : !failed.contains(report.reportId)) {
          continue;
        }
        try {
          validateSubmission(report.content);
          final size = await File(report.content.photoLocalPath!).length();
          if (size != report.content.photoSizeBytes) {
            throw const FormatException('Foto berubah.');
          }
        } on FormatException {
          skipped++;
          continue;
        } on FileSystemException {
          skipped++;
          continue;
        }
        await tx.update(
          'reports',
          {
            'sync_status': 'MENUNGGU_SINYAL',
            'retry_count': 0,
            'last_error_message': null,
            'next_retry_at': null,
            'last_attempt_at': null,
            'updated_at': DateTime.now().toUtc().toIso8601String(),
          },
          where: _owned,
          whereArgs: [report.reportId, user],
        );
      }
      return skipped;
    });
  }

  Future<bool> delete(String userId, String reportId) =>
      _deleteWhere(_editable, [reportId, userId]);

  Future<bool> _deleteWhere(
    String where,
    List<String> args, {
    String? clearAccountStateForUser,
  }) async {
    final rows = await (await _database.database).transaction((tx) async {
      final rows = await tx.query(
        'reports',
        columns: ['photo_local_path', 'thumbnail_path'],
        where: where,
        whereArgs: args,
      );
      await tx.delete('reports', where: where, whereArgs: args);
      if (clearAccountStateForUser != null) {
        for (final table in ['quota_reservations', 'account_state']) {
          final exists = await tx.rawQuery(
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?",
            [table],
          );
          if (exists.isNotEmpty) {
            await tx.delete(
              table,
              where: 'user_id = ?',
              whereArgs: [clearAccountStateForUser],
            );
          }
        }
      }
      return rows;
    });
    for (final row in rows) {
      await _discard(row['photo_local_path'] as String?);
      await _discard(row['thumbnail_path'] as String?);
    }
    return rows.isNotEmpty;
  }

  Future<int> countUnsent(String userId) async {
    final rows = await (await _database.database).rawQuery(
      'SELECT COUNT(*) FROM reports WHERE user_id = ? AND sync_status <> ?',
      [userId, SyncStatus.terkirim.databaseValue],
    );
    return Sqflite.firstIntValue(rows)!;
  }

  Future<int> countPending(String userId) async => Sqflite.firstIntValue(
    await (await _database.database).rawQuery(
      "SELECT COUNT(*) FROM reports WHERE user_id=? AND sync_status='MENUNGGU_SINYAL'",
      [userId],
    ),
  )!;

  /// Upserts restored TERKIRIM reports by UUID or server_report_id without
  /// overwriting local drafts or queued/failed items.
  Future<void> restoreUpsert(String userId, List<Report> items) async {
    if (items.isEmpty) return;
    await (await _database.database).transaction((tx) async {
      for (final item in items) {
        if (item.userId != userId || item.syncStatus != SyncStatus.terkirim) {
          continue;
        }
        final existing = await tx.query(
          'reports',
          where: item.serverReportId == null
              ? 'user_id = ? AND report_id = ?'
              : 'user_id = ? AND (report_id = ? OR server_report_id = ?)',
          whereArgs: item.serverReportId == null
              ? [userId, item.reportId]
              : [userId, item.reportId, item.serverReportId],
          limit: 1,
        );
        if (existing.isEmpty) {
          await tx.insert(
            'reports',
            await _compatibleRow(tx, reportToRow(item)),
          );
          continue;
        }
        final current = existing.single;
        if (current['sync_status'] != SyncStatus.terkirim.databaseValue) {
          continue;
        }
        final currentSource = current['gps_source'] as String?;
        final restoredSource =
            (currentSource == ReportGpsSource.exif ||
                currentSource == ReportGpsSource.deviceGps)
            ? currentSource
            : (item.content.gpsSource ?? currentSource);
        await tx.update(
          'reports',
          await _compatibleRow(tx, {
            'server_report_id':
                item.serverReportId ?? current['server_report_id'],
            'road_condition': item.roadCondition ?? current['road_condition'],
            'photo_remote_url':
                item.photoRemoteUrl ?? current['photo_remote_url'],
            'thumbnail_url': item.thumbnailUrl ?? current['thumbnail_url'],
            'synced_at':
                item.syncedAt?.toUtc().toIso8601String() ??
                current['synced_at'],
            'category': item.content.category ?? current['category'],
            'severity': item.content.severity ?? current['severity'],
            'description': item.content.description ?? current['description'],
            'latitude': item.content.latitude ?? current['latitude'],
            'longitude': item.content.longitude ?? current['longitude'],
            'gps_source': restoredSource,
            'photo_source': current['photo_source'] ?? item.content.photoSource,
            'location_confirmed':
                (item.content.locationConfirmed ||
                    current['location_confirmed'] == 1)
                ? 1
                : 0,
            'updated_at': item.updatedAt.toUtc().toIso8601String(),
          }),
          where: 'user_id = ? AND report_id = ?',
          whereArgs: [userId, current['report_id']],
        );
      }
    });
  }

  Future<void> clearUserData(String userId) async {
    await _deleteWhere('user_id = ?', [
      userId,
    ], clearAccountStateForUser: userId);
  }
}
