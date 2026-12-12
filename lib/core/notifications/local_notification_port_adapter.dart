import 'dart:convert';

import '../contracts/ports.dart';
import 'notification_service.dart';

/// Adapter produksi yang menjembatani kontrak [NotificationPort] ke [NotificationService].
class LocalNotificationPortAdapter implements NotificationPort {
  const LocalNotificationPortAdapter(this._notificationService);

  final NotificationService _notificationService;

  @override
  Future<bool> notify(String eventId, Map<String, dynamic> payload) {
    final serverFollowupId =
        payload['server_followup_id']?.toString().trim().isNotEmpty == true
        ? payload['server_followup_id'].toString().trim()
        : eventId;
    final title =
        payload['title']?.toString() ?? 'Tindak lanjut baru pada laporan Anda';
    final body =
        payload['body']?.toString() ?? 'Ada pembaruan tindak lanjut baru.';

    final tapPayload = jsonEncode({
      'type': 'followup_update',
      'event_id': eventId,
      if (payload['server_report_id'] != null)
        'server_report_id': payload['server_report_id'].toString(),
      'server_followup_id': serverFollowupId,
    });

    return _notificationService.showFollowupUpdateNotification(
      serverFollowupId: serverFollowupId,
      title: title,
      body: body,
      payload: tapPayload,
    );
  }
}
