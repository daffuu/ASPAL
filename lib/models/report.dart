enum ReportStatus {
  draft('Draft'),
  menungguSinyal('Menunggu Sinyal'),
  mengirim('Mengirim'),
  gagalTerkirim('Gagal Terkirim'),
  terkirim('Terkirim');

  const ReportStatus(this.label);
  final String label;

  bool get canEdit =>
      this == ReportStatus.draft || this == ReportStatus.gagalTerkirim;

  bool get canDelete =>
      this == ReportStatus.draft || this == ReportStatus.gagalTerkirim;
}

class Report {
  final String id;
  final ReportStatus status;
  final String coordinates;
  final String address;
  final String time;
  final String imageUrl;
  final String type;
  final int severity;
  final String notes;
  final String? photoLocalPath;
  final double? latitude;
  final double? longitude;
  final String? gpsSource;
  final String? lastErrorMessage;
  final int retryCount;

  const Report({
    required this.id,
    required this.status,
    required this.coordinates,
    required this.address,
    required this.time,
    required this.imageUrl,
    required this.type,
    required this.severity,
    required this.notes,
    this.photoLocalPath,
    this.latitude,
    this.longitude,
    this.gpsSource,
    this.lastErrorMessage,
    this.retryCount = 0,
  });

  Report copyWith({
    ReportStatus? status,
    String? address,
    String? imageUrl,
    String? type,
    int? severity,
    String? notes,
    String? photoLocalPath,
    double? latitude,
    double? longitude,
    String? gpsSource,
    String? lastErrorMessage,
    int? retryCount,
  }) {
    return Report(
      id: id,
      status: status ?? this.status,
      coordinates: coordinates,
      address: address ?? this.address,
      time: time,
      imageUrl: imageUrl ?? this.imageUrl,
      type: type ?? this.type,
      severity: severity ?? this.severity,
      notes: notes ?? this.notes,
      photoLocalPath: photoLocalPath ?? this.photoLocalPath,
      latitude: latitude ?? this.latitude,
      longitude: longitude ?? this.longitude,
      gpsSource: gpsSource ?? this.gpsSource,
      lastErrorMessage: lastErrorMessage ?? this.lastErrorMessage,
      retryCount: retryCount ?? this.retryCount,
    );
  }
}
