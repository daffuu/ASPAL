import 'dart:convert';

import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import '../../../core/contracts/contracts.dart';
import '../../../core/database/app_database.dart';
import '../domain/models/report.dart';

typedef QuotaItem = ({Map<String, Object?> payload, Map<String, int> files});
typedef FollowupQuotaProvider = Future<List<QuotaItem>> Function(
  DatabaseExecutor db,
  String userId,
);

Map<String, Object?> reportPayload(Map<String, Object?> row) => {
  for (final key in [
    'report_id',
    'category',
    'severity',
    'description',
    'latitude',
    'longitude',
    'gps_accuracy',
    'gps_source',
    'created_at',
  ])
    key: key == 'gps_source'
        ? ReportGpsSource.toApiWireValue(row[key] as String?)
        : row[key],
};

class ReportQuota implements StorageQuotaPort {
  const ReportQuota(
    this.store, {
    this.followups,
    this.now,
    this.reservationTtl = defaultReservationTtl,
  });

  static const defaultReservationTtl = Duration(minutes: 5);

  final AppDatabase store;
  final FollowupQuotaProvider? followups;
  final DateTime Function()? now;
  final Duration reservationTtl;

  DateTime _currentUtc() => (now?.call() ?? DateTime.now()).toUtc();

  Future<void> _ensureReservationsTable(DatabaseExecutor db) async {
    await db.execute(
      'CREATE TABLE IF NOT EXISTS quota_reservations ('
      'id TEXT PRIMARY KEY, '
      'user_id TEXT NOT NULL, '
      'items INTEGER NOT NULL, '
      'bytes INTEGER NOT NULL, '
      'created_at TEXT)',
    );
    final columns = (await db.rawQuery('PRAGMA table_info(quota_reservations)'))
        .map((row) => row['name'] as String?)
        .toSet();
    if (!columns.contains('created_at')) {
      await db.execute(
        'ALTER TABLE quota_reservations ADD COLUMN created_at TEXT',
      );
    }
  }

  Future<void> _pruneStaleReservations(DatabaseExecutor db) async {
    final nowUtc = _currentUtc();
    final cutoff = nowUtc.subtract(reservationTtl);
    final rows = await db.query(
      'quota_reservations',
      columns: ['id', 'created_at'],
    );
    final nowIso = nowUtc.toIso8601String();
    for (final row in rows) {
      final id = row['id'] as String;
      final raw = row['created_at'] as String?;
      if (raw == null || raw.trim().isEmpty) {
        await db.update(
          'quota_reservations',
          {'created_at': nowIso},
          where: 'id = ?',
          whereArgs: [id],
        );
        continue;
      }
      final createdAt = DateTime.tryParse(raw)?.toUtc();
      if (createdAt == null || !createdAt.isAfter(cutoff)) {
        await db.delete('quota_reservations', where: 'id = ?', whereArgs: [id]);
      }
    }
  }

  Future<QuotaUsage> _usage(DatabaseExecutor db, String user) async {
    final rows = await db.query(
      'reports',
      where: "user_id=? AND sync_status<>'TERKIRIM'",
      whereArgs: [user],
    );
    final items = <QuotaItem>[
      for (final row in rows)
        (
          payload: reportPayload(row),
          files: {
            if (row['photo_local_path'] case final String path)
              path: row['photo_size_bytes'] as int? ?? 0,
          },
        ),
      if (followups != null) ...await followups!(db, user),
    ];
    final sizes = <String, int>{};
    var bytes = 0;
    for (final item in items) {
      bytes += utf8.encode(jsonEncode(item.payload)).length;
      for (final entry in item.files.entries) {
        if (entry.value >= (sizes[entry.key] ?? 0)) {
          sizes[entry.key] = entry.value;
        }
      }
    }
    await _ensureReservationsTable(db);
    await _pruneStaleReservations(db);
    final held = (await db.rawQuery(
      'SELECT COALESCE(SUM(items),0) AS items, COALESCE(SUM(bytes),0) AS bytes FROM quota_reservations WHERE user_id=?',
      [user],
    )).single;
    return QuotaUsage(
      itemCount: items.length + (held['items'] as int),
      byteCount:
          bytes +
          sizes.values.fold<int>(0, (a, b) => a + b) +
          (held['bytes'] as int),
    );
  }

  Future<void> check(
    DatabaseExecutor db,
    String user, {
    int items = 0,
    int bytes = 0,
  }) async {
    final used = await _usage(db, user);
    if (used.itemCount + items > 100 || used.byteCount + bytes > 500000000) {
      throw const FormatException(
        'Penyimpanan penuh. Kirim atau hapus laporan sebelum menambah data.',
      );
    }
  }

  @override
  Future<QuotaUsage> usage(String userId) async =>
      (await store.database).transaction((tx) => _usage(tx, userId));
  @override
  Future<String> reserve(String userId, {int items = 1, int bytes = 0}) async {
    if (items < 0 || bytes < 0) throw ArgumentError('Reservasi negatif');
    return (await store.database).transaction((tx) async {
      await check(tx, userId, items: items, bytes: bytes);
      final id = const Uuid().v4();
      await tx.insert('quota_reservations', {
        'id': id,
        'user_id': userId,
        'items': items,
        'bytes': bytes,
        'created_at': _currentUtc().toIso8601String(),
      });
      return id;
    });
  }

  @override
  Future<void> commitReservation(String reservationId) =>
      releaseReservation(reservationId);
  @override
  Future<void> releaseReservation(String reservationId) async {
    await (await store.database).delete(
      'quota_reservations',
      where: 'id=?',
      whereArgs: [reservationId],
    );
  }
}
