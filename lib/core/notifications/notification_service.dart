/// Konstanta channel dan ID notifikasi stabil untuk modul ASPAL.
class NotificationChannels {
  NotificationChannels._();

  static const String syncBatchId = 'aspal_sync_batch';
  static const String syncBatchName = 'Sinkronisasi Antrean';
  static const String syncBatchDescription =
      'Status penyelesaian sinkronisasi laporan dan tindak lanjut.';

  static const String followupUpdateId = 'aspal_followup_updates';
  static const String followupUpdateName = 'Pembaruan Tindak Lanjut';
  static const String followupUpdateDescription =
      'Notifikasi tindak lanjut baru dari pengguna lain pada laporan Anda.';
}

/// Konstanta ID notifikasi agar notifikasi sync dan tindak lanjut tidak saling menimpa.
class NotificationIds {
  NotificationIds._();

  static const int syncBatch = 1001;
  static const int followupUpdateBase = 2000;
  static const int _followupRange = 900000;

  /// Menghasilkan ID integer stabil dalam rentang 2000..901999 untuk followup server.
  static int forFollowupUpdate(String serverFollowupId) {
    var hash = 0x811c9dc5;
    for (final unit in serverFollowupId.codeUnits) {
      hash ^= unit;
      hash = (hash * 0x01000193) & 0x7fffffff;
    }
    return followupUpdateBase + (hash % _followupRange);
  }
}

/// Hasil pengecekan atau permintaan izin notifikasi runtime.
enum NotificationPermissionStatus {
  granted,
  denied,
  alreadyRequested,
  unavailable,
  error,
}

/// Payload standar notifikasi lokal ASPAL.
class NotificationMessage {
  const NotificationMessage({
    required this.id,
    required this.channelId,
    required this.channelName,
    required this.title,
    required this.body,
    this.channelDescription,
    this.payload,
  });

  final int id;
  final String channelId;
  final String channelName;
  final String? channelDescription;
  final String title;
  final String body;
  final String? payload;
}

typedef NotificationTapCallback = void Function(String? payload);

/// Kontrak layanan notifikasi lokal yang dapat diinjeksi dan diuji.
abstract interface class NotificationService {
  Future<bool> initialize({NotificationTapCallback? onNotificationTap});

  Future<NotificationPermissionStatus> ensurePermission({bool force = false});

  Future<bool> areNotificationsEnabled();

  Future<bool> show(NotificationMessage message);

  Future<bool> showSyncBatchNotification({
    required String title,
    required String body,
    String? payload,
  });

  Future<bool> showFollowupUpdateNotification({
    required String serverFollowupId,
    required String title,
    required String body,
    String? payload,
  });

  Future<void> cancel(int id);

  Future<void> cancelAll();
}
