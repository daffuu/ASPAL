import 'sync_status.dart';

/// Nilai baku kolom `photo_source` pada SQLite & domain model laporan.
abstract final class ReportPhotoSource {
  static const String camera = 'camera';
  static const String gallery = 'gallery';

  static String label(String? source) => switch (source) {
    camera => 'Kamera',
    gallery => 'Galeri',
    _ => 'Belum dipilih',
  };
}

/// Nilai baku kolom `gps_source` pada SQLite & domain model laporan.
abstract final class ReportGpsSource {
  static const String camera = 'camera';
  static const String exif = 'exif';
  static const String deviceGps = 'device_gps';
  static const String manual = 'manual';

  static bool hasDeviceAccuracy(String? source) =>
      source == camera || source == deviceGps;

  /// Normalisasi `gps_source` untuk kontrak API v1 (`camera` | `manual`)
  /// tanpa mengubah skema MySQL atau kontrak OpenAPI.
  static String toApiWireValue(String? source) =>
      source == camera ? camera : manual;

  static String label(String? source) => switch (source) {
    camera => 'GPS kamera',
    exif => 'Metadata EXIF foto',
    deviceGps => 'GPS perangkat terkini',
    manual => 'Koordinat manual',
    _ => 'Belum ditentukan',
  };
}

/// Editable fields of a draft. A null value clears that field on save.
class ReportContent {
  const ReportContent({
    this.category,
    this.severity,
    this.description,
    this.latitude,
    this.longitude,
    this.gpsAccuracy,
    this.gpsSource,
    this.photoSource,
    this.locationConfirmed = false,
    this.photoLocalPath,
    this.thumbnailPath,
    this.photoSizeBytes,
  });
  final String? category;
  final String? severity;
  final String? description;
  final double? latitude;
  final double? longitude;
  final double? gpsAccuracy;
  final String? gpsSource;
  final String? photoSource;
  final bool locationConfirmed;
  final String? photoLocalPath;
  final String? thumbnailPath;
  final int? photoSizeBytes;
}

class Report {
  final ReportContent content;
  final String reportId;
  final String userId;
  final DateTime createdAt;
  final DateTime updatedAt;
  final SyncStatus syncStatus;
  final int retryCount;
  final String? serverReportId;
  final String? roadCondition;
  final String? photoRemoteUrl;
  final String? thumbnailUrl;
  final DateTime? syncedAt;
  final DateTime? lastAttemptAt;
  final DateTime? nextRetryAt;
  final String? lastErrorMessage;

  const Report({
    this.content = const ReportContent(),
    required this.reportId,
    required this.userId,
    required this.createdAt,
    required this.updatedAt,
    this.syncStatus = SyncStatus.draft,
    this.retryCount = 0,
    this.serverReportId,
    this.roadCondition,
    this.photoRemoteUrl,
    this.thumbnailUrl,
    this.syncedAt,
    this.lastAttemptAt,
    this.nextRetryAt,
    this.lastErrorMessage,
  });
}
