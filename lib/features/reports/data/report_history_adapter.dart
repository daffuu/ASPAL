import '../../../core/contracts/contracts.dart';
import '../domain/models/report.dart';
import '../domain/models/report_validation.dart';
import 'report_local_data_source.dart';

/// Adapter riwayat laporan milik sendiri untuk komposisi HistoryPort lintas modul.
class ReportHistoryAdapter implements HistoryPort {
  const ReportHistoryAdapter(
    this._local, {
    this.auth,
    this.api,
    this.mediaBaseUrl,
  });

  final ReportLocalDataSource _local;
  final TokenProvider? auth;
  final ApiClient? api;
  final String? mediaBaseUrl;

  @override
  SyncKind get kind => SyncKind.report;

  HistoryItem _toHistoryItem(Report report) {
    final err = report.lastErrorMessage?.trim();
    final subtitle =
        (report.syncStatus == SyncStatus.gagalTerkirim &&
            err != null &&
            err.isNotEmpty)
        ? err
        : report.content.description;
    return HistoryItem(
      kind: SyncKind.report,
      clientUuid: report.reportId,
      syncStatus: report.syncStatus,
      timestamp: report.createdAt,
      serverId: report.serverReportId,
      title: report.content.category,
      subtitle: subtitle,
    );
  }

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
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw ApiFailure(
        code: 'HISTORY_RESTORE_FAILED',
        message: 'Gagal memulihkan riwayat laporan dari server.',
        kind: response.statusCode == 401
            ? ApiFailureKind.sessionExpired
            : (response.statusCode >= 500
                  ? ApiFailureKind.transient
                  : ApiFailureKind.permanent),
        httpStatus: response.statusCode,
      );
    }
    if (auth != null && await auth!.getUserId() != userId) {
      throw StateError('Akun berubah saat memulihkan riwayat.');
    }
    final data = response.data;
    if (data == null || data['items'] is! List) {
      throw const FormatException('Format respons riwayat server tidak valid.');
    }
    final rawItems = data['items'] as List;
    final reports = <Report>[
      for (final entry in rawItems)
        if (entry is Map)
          ?_fromServer(Map<String, dynamic>.from(entry), userId),
    ];
    await _local.restoreUpsert(userId, reports);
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

  String? _resolveUrl(Object? raw) {
    if (raw is! String || raw.isEmpty) return null;
    final base = mediaBaseUrl;
    if (base == null || base.isEmpty) return raw;
    final parsed = Uri.tryParse(raw);
    if (parsed != null && parsed.hasScheme) return raw;
    final baseUri = Uri.tryParse(base);
    if (baseUri == null) return raw;
    return baseUri.resolve(raw).toString();
  }

  Report? _fromServer(Map<String, dynamic> item, String userId) {
    final status = item['sync_status'];
    if (status is String && status != SyncStatus.terkirim.databaseValue) {
      return null;
    }
    final serverId = item['server_report_id'];
    final reportId = item['report_id'];
    if (reportId is! String ||
        reportId.isEmpty ||
        serverId is! String ||
        serverId.isEmpty) {
      return null;
    }
    final syncedAt = _parseDate(item['synced_at']) ?? DateTime.now().toUtc();
    final createdAt = _parseDate(item['created_at']) ?? syncedAt;
    final updatedAt = _parseDate(item['updated_at']) ?? syncedAt;
    final latitude = _toDouble(item['latitude']);
    final longitude = _toDouble(item['longitude']);
    final gpsSource = item['gps_source'] as String?;
    return Report(
      reportId: reportId,
      userId: userId,
      createdAt: createdAt,
      updatedAt: updatedAt,
      syncStatus: SyncStatus.terkirim,
      serverReportId: serverId,
      roadCondition: item['road_condition'] as String?,
      photoRemoteUrl: _resolveUrl(item['photo_remote_url']),
      thumbnailUrl: _resolveUrl(item['thumbnail_url']),
      syncedAt: syncedAt,
      content: ReportContent(
        category: item['category'] as String?,
        severity: item['severity'] as String?,
        description: item['description'] as String?,
        latitude: latitude,
        longitude: longitude,
        gpsAccuracy: _toDouble(item['gps_accuracy']),
        gpsSource: gpsSource,
        photoSource: gpsSource == ReportGpsSource.camera
            ? ReportPhotoSource.camera
            : (gpsSource == null ? null : ReportPhotoSource.gallery),
        locationConfirmed: hasValidCoordinates(latitude, longitude),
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
