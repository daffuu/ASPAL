import 'notification_service.dart';

/// Implementasi palsu [NotificationService] untuk kebutuhan unit/widget testing.
class FakeNotificationService implements NotificationService {
  FakeNotificationService({
    this.initializeResult = true,
    this.notificationsEnabled = true,
    this.permissionResult = NotificationPermissionStatus.granted,
    this.throwOnShow = false,
  });

  bool initializeResult;
  bool notificationsEnabled;
  NotificationPermissionStatus permissionResult;
  bool throwOnShow;

  int initializeCount = 0;
  int permissionRequestCount = 0;
  final List<NotificationMessage> shownNotifications = <NotificationMessage>[];
  final List<int> cancelledIds = <int>[];
  int cancelAllCount = 0;
  NotificationTapCallback? _tapCallback;

  @override
  Future<bool> initialize({NotificationTapCallback? onNotificationTap}) async {
    initializeCount++;
    if (onNotificationTap != null) {
      _tapCallback = onNotificationTap;
    }
    return initializeResult;
  }

  @override
  Future<bool> areNotificationsEnabled() async => notificationsEnabled;

  @override
  Future<NotificationPermissionStatus> ensurePermission({
    bool force = false,
  }) async {
    permissionRequestCount++;
    if (permissionResult == NotificationPermissionStatus.granted) {
      notificationsEnabled = true;
    } else if (permissionResult == NotificationPermissionStatus.denied) {
      notificationsEnabled = false;
    }
    return permissionResult;
  }

  @override
  Future<bool> show(NotificationMessage message) async {
    if (throwOnShow || !notificationsEnabled) return false;
    shownNotifications.add(message);
    return true;
  }

  @override
  Future<bool> showSyncBatchNotification({
    required String title,
    required String body,
    String? payload,
  }) {
    return show(
      NotificationMessage(
        id: NotificationIds.syncBatch,
        channelId: NotificationChannels.syncBatchId,
        channelName: NotificationChannels.syncBatchName,
        channelDescription: NotificationChannels.syncBatchDescription,
        title: title,
        body: body,
        payload: payload,
      ),
    );
  }

  @override
  Future<bool> showFollowupUpdateNotification({
    required String serverFollowupId,
    required String title,
    required String body,
    String? payload,
  }) {
    return show(
      NotificationMessage(
        id: NotificationIds.forFollowupUpdate(serverFollowupId),
        channelId: NotificationChannels.followupUpdateId,
        channelName: NotificationChannels.followupUpdateName,
        channelDescription: NotificationChannels.followupUpdateDescription,
        title: title,
        body: body,
        payload: payload,
      ),
    );
  }

  @override
  Future<void> cancel(int id) async {
    cancelledIds.add(id);
  }

  @override
  Future<void> cancelAll() async {
    cancelAllCount++;
  }

  void simulateTap(String? payload) {
    _tapCallback?.call(payload);
  }
}
