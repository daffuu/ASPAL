import 'followup.dart';

/// Batas maksimal ukuran foto per KEPUTUSAN_TEKNIS_ASPAL.md (2.000.000 byte).
const int kMaxFollowupPhotoBytes = 2000000;

void validateFollowupDraft(String serverReportId, FollowupContent content) {
  if (serverReportId.trim().isEmpty) {
    throw const FormatException(
      'Tindak lanjut hanya bisa dibuat untuk laporan yang sudah terkirim.',
    );
  }
  final hasPhoto = content.photoLocalPath?.trim().isNotEmpty == true;
  final size = content.photoSizeBytes;
  if (hasPhoto &&
      (size == null || size <= 0 || size > kMaxFollowupPhotoBytes)) {
    throw const FormatException('Ukuran foto tindak lanjut maksimal 2 MB.');
  }
  if (!hasPhoto &&
      size != null &&
      (size <= 0 || size > kMaxFollowupPhotoBytes)) {
    throw const FormatException('Ukuran foto tindak lanjut maksimal 2 MB.');
  }
}

void validateFollowupSubmission(
  String serverReportId,
  FollowupContent content,
) {
  validateFollowupDraft(serverReportId, content);
  if (content.roadCondition == null) {
    throw const FormatException('Pilih kondisi jalan sebelum Kirim.');
  }
}
