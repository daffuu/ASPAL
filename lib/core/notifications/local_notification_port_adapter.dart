import '../contracts/contracts.dart';
import 'notification_dedup_store.dart';

/// Implementasi produksi [NotificationPort] yang menjembatani ke [NotificationService]
/// dengan deduplikasi `eventId` persisten per akun dan ID notifikasi stabil (FR-28).
class LocalNotificationPortAdapter implements NotificationPort {
  LocalNotificationPortAdapter(
    this._service, {
    this._dedupStore,
    this._userIdProvider,
  });

  final NotificationService _service;
  final NotificationDedupStore? _dedupStore;
  final String? Function()? _userIdProvider;
  final Set<String> _notifiedEvents = <String>{};

  @override
  Future<bool> notify(String eventId, Map<String, dynamic> payload) async {
    final trimmedId = eventId.trim();
    if (trimmedId.isEmpty) {
      return false;
    }

    final serverFollowupId =
        payload['server_followup_id']?.toString().trim() ?? '';
    final serverReportId = payload['server_report_id']?.toString().trim() ?? '';
    final targetUserId =
        payload['target_user_id']?.toString().trim() ??
        _userIdProvider?.call()?.trim();

    if (_dedupStore != null &&
        targetUserId != null &&
        targetUserId.isNotEmpty) {
      final isNew = await _dedupStore.markIfNew(
        userId: targetUserId,
        eventId: trimmedId,
        serverFollowupId: serverFollowupId.isNotEmpty ? serverFollowupId : null,
        source: 'polling',
      );
      if (!isNew) {
        return false;
      }
    } else if (!_notifiedEvents.add(trimmedId)) {
      return false;
    }

    final title = payload['title']?.toString() ?? 'Tindak Lanjut Baru';
    final body =
        payload['body']?.toString() ??
        'Ada pembaruan kondisi jalan pada laporan Anda.';

    final encodedPayload = serverReportId.isNotEmpty
        ? (targetUserId != null && targetUserId.isNotEmpty
              ? 'report:$serverReportId|$targetUserId'
              : 'report:$serverReportId')
        : null;

    return _service.showFollowupUpdateNotification(
      serverFollowupId: serverFollowupId.isNotEmpty
          ? serverFollowupId
          : trimmedId,
      title: title,
      body: body,
      payload: encodedPayload,
    );
  }
}
