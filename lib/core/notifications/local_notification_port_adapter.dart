import '../contracts/contracts.dart';

/// Implementasi produksi [NotificationPort] yang menjembatani ke [NotificationService]
/// dengan deduplikasi `eventId` dan ID notifikasi stabil (FR-28).
class LocalNotificationPortAdapter implements NotificationPort {
  LocalNotificationPortAdapter(this._service);

  final NotificationService _service;
  final Set<String> _notifiedEvents = <String>{};

  @override
  Future<bool> notify(String eventId, Map<String, dynamic> payload) async {
    final trimmedId = eventId.trim();
    if (trimmedId.isEmpty || !_notifiedEvents.add(trimmedId)) {
      return false;
    }

    final serverFollowupId =
        payload['server_followup_id']?.toString().trim() ?? '';
    final serverReportId = payload['server_report_id']?.toString().trim() ?? '';
    final title =
        payload['title']?.toString() ?? 'Tindak lanjut baru pada laporan Anda';
    final body =
        payload['body']?.toString() ??
        'Ada pembaruan kondisi jalan pada laporan Anda.';

    return _service.showFollowupUpdateNotification(
      serverFollowupId: serverFollowupId.isNotEmpty
          ? serverFollowupId
          : trimmedId,
      title: title,
      body: body,
      payload: serverReportId.isNotEmpty ? 'report:$serverReportId' : null,
    );
  }
}
