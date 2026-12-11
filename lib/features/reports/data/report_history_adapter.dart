import '../../../core/contracts/contracts.dart';
import '../domain/models/report.dart';
import 'report_local_data_source.dart';

/// Adapter riwayat laporan milik sendiri untuk komposisi HistoryPort lintas modul.
class ReportHistoryAdapter implements HistoryPort {
  const ReportHistoryAdapter(this._local, {this.auth, this.api});

  final ReportLocalDataSource _local;
  final TokenProvider? auth;
  final ApiClient? api;

  @override
  SyncKind get kind => SyncKind.report;

  HistoryItem _toHistoryItem(Report report) => HistoryItem(
    kind: SyncKind.report,
    clientUuid: report.reportId,
    syncStatus: report.syncStatus,
    timestamp: report.createdAt,
    serverId: report.serverReportId,
    title: report.content.category,
    subtitle: report.content.description,
  );

  @override
  Future<List<HistoryItem>> listLocal(String userId, {Object? filter}) async {
    final status = filter is SyncStatus ? filter : null;
    final rows = await _local.list(userId, status: status);
    return rows.map(_toHistoryItem).toList();
  }

  @override
  Future<String?> restorePage(String userId, {String? cursor}) async {
    final client = api;
    if (client == null) return null;
    if (auth != null && await auth!.getUserId() != userId) {
      throw StateError('Akun tidak sesuai dengan sesi aktif.');
    }
    final response = await client.request(
      'GET',
      '/reports/mine',
      query: {
        'limit': '10',
        if (cursor != null && cursor.isNotEmpty) 'cursor': cursor,
      },
    );
    if (auth != null && await auth!.getUserId() != userId) {
      throw StateError('Akun berubah saat memulihkan riwayat.');
    }
    final data = response.data ?? const <String, dynamic>{};
    final rawItems = data['items'];
    if (rawItems is List) {
      final reports = <Report>[
        for (final entry in rawItems)
          if (entry is Map)
            _fromServer(Map<String, dynamic>.from(entry), userId),
      ];
      await _local.restoreUpsert(userId, reports);
    }
    final next = data['next_cursor'];
    return next is String && next.isNotEmpty ? next : null;
  }

  @override
  Future<HistoryItem?> getDetail(String clientUuid) async {
    final userId = await auth?.getUserId();
    if (userId == null) return null;
    final report = await _local.getById(userId, clientUuid);
    return report == null ? null : _toHistoryItem(report);
  }

  Report _fromServer(Map<String, dynamic> item, String userId) {
    final syncedAt = _parseDate(item['synced_at']) ?? DateTime.now().toUtc();
    final createdAt = _parseDate(item['created_at']) ?? syncedAt;
    final updatedAt = _parseDate(item['updated_at']) ?? syncedAt;
    final serverId = item['server_report_id'] as String?;
    final reportId = (item['report_id'] as String?) ?? serverId ?? '';
    return Report(
      reportId: reportId,
      userId: userId,
      createdAt: createdAt,
      updatedAt: updatedAt,
      syncStatus: SyncStatus.terkirim,
      serverReportId: serverId,
      roadCondition: item['road_condition'] as String?,
      photoRemoteUrl: item['photo_remote_url'] as String?,
      thumbnailUrl: item['thumbnail_url'] as String?,
      syncedAt: syncedAt,
      content: ReportContent(
        category: item['category'] as String?,
        severity: item['severity'] as String?,
        description: item['description'] as String?,
        latitude: _toDouble(item['latitude']),
        longitude: _toDouble(item['longitude']),
        gpsAccuracy: _toDouble(item['gps_accuracy']),
        gpsSource: item['gps_source'] as String?,
      ),
    );
  }

  static DateTime? _parseDate(Object? value) {
    if (value is! String || value.isEmpty) return null;
    return DateTime.tryParse(value)?.toUtc();
  }

  static double? _toDouble(Object? value) =>
      value is num ? value.toDouble() : null;
}
