import 'report.dart';

const maxReportPhotoBytes = 2_000_000;

bool hasValidCoordinates(double? latitude, double? longitude) =>
    latitude != null &&
    longitude != null &&
    latitude.isFinite &&
    latitude.abs() <= 90 &&
    longitude.isFinite &&
    longitude.abs() <= 180;

double? normalizeGpsAccuracy(double? accuracy) {
  if (accuracy == null || !accuracy.isFinite || accuracy < 0) return null;
  return accuracy;
}

double? accuracyForGpsSource(String? gpsSource, double? accuracy) {
  if (!ReportGpsSource.hasDeviceAccuracy(gpsSource)) return null;
  return normalizeGpsAccuracy(accuracy);
}

double? parseCoordinate(String text, int bound, String label) {
  if (text.trim().isEmpty) return null;
  final value = double.tryParse(text.trim());
  if (value == null || !value.isFinite || value.abs() > bound) {
    throw FormatException(
      '$label harus berupa angka dari -$bound sampai $bound.',
    );
  }
  return value;
}

void validateSubmission(ReportContent content) {
  if (content.photoLocalPath == null ||
      (content.photoSizeBytes ?? 0) <= 0 ||
      content.photoSizeBytes! > maxReportPhotoBytes) {
    throw const FormatException('Pilih foto maksimal 2 MB sebelum Kirim.');
  }
  if (!hasValidCoordinates(content.latitude, content.longitude)) {
    throw const FormatException(
      'Lengkapi koordinat lokasi yang valid sebelum Kirim.',
    );
  }
  if (!content.locationConfirmed) {
    throw const FormatException(
      'Konfirmasi titik lokasi laporan terlebih dahulu sebelum Kirim.',
    );
  }
  if (content.category?.trim().isNotEmpty != true) {
    throw const FormatException('Pilih kategori sebelum Kirim.');
  }
}
