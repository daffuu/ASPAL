import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'local_notification_gateway.dart';
import 'notification_service.dart';

/// Implementasi [NotificationService] untuk notifikasi lokal Android ASPAL.
///
/// Menjaga agar kegagalan inisialisasi atau penolakan izin tidak pernah
/// memicu crash atau memblokir alur aplikasi maupun sinkronisasi.
class LocalNotificationService implements NotificationService {
  LocalNotificationService({
    LocalNotificationGateway? gateway,
    Future<SharedPreferences> Function()? preferencesProvider,
    bool Function()? isAndroidPlatform,
    this.defaultAndroidIcon = '@mipmap/ic_launcher',
  }) : _gateway = gateway ?? FlutterLocalNotificationGateway(),
       _preferencesProvider =
           preferencesProvider ?? SharedPreferences.getInstance,
       _isAndroidPlatform = isAndroidPlatform ?? _defaultIsAndroid;

  static const String permissionRequestedKey =
      'notifications_permission_requested_v1';

  final LocalNotificationGateway _gateway;
  final Future<SharedPreferences> Function() _preferencesProvider;
  final bool Function() _isAndroidPlatform;
  final String defaultAndroidIcon;

  bool _initialized = false;
  bool _launchPayloadChecked = false;
  bool _permissionRequestedInMemory = false;
  Future<bool>? _initializing;
  NotificationTapCallback? _tapCallback;

  static bool _defaultIsAndroid() =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  @override
  Future<bool> initialize({NotificationTapCallback? onNotificationTap}) async {
    if (onNotificationTap != null) {
      _tapCallback = onNotificationTap;
    }
    if (_initialized) {
      await _dispatchLaunchPayloadIfNeeded();
      return true;
    }
    final pending = _initializing;
    if (pending != null) return pending;

    final future = _initializeInternal();
    _initializing = future;
    try {
      final ok = await future;
      if (ok) {
        await _dispatchLaunchPayloadIfNeeded();
      }
      return ok;
    } finally {
      _initializing = null;
    }
  }

  Future<void> _dispatchLaunchPayloadIfNeeded() async {
    if (_launchPayloadChecked || _tapCallback == null) return;
    _launchPayloadChecked = true;
    try {
      final payload = await _gateway.getLaunchNotificationPayload();
      if (payload != null && payload.isNotEmpty) {
        _tapCallback?.call(payload);
      }
    } catch (_) {
      // Abaikan kegagalan membaca launch details agar inisialisasi tidak gagal.
    }
  }

  Future<bool> _initializeInternal() async {
    if (!_isAndroidPlatform()) {
      return false;
    }
    try {
      final ok = await _gateway.initialize(
        defaultAndroidIcon: defaultAndroidIcon,
        onNotificationTap: (payload) => _tapCallback?.call(payload),
      );
      if (!ok) {
        return false;
      }
      await _gateway.createAndroidChannel(
        id: NotificationChannels.syncBatchId,
        name: NotificationChannels.syncBatchName,
        description: NotificationChannels.syncBatchDescription,
      );
      await _gateway.createAndroidChannel(
        id: NotificationChannels.followupUpdateId,
        name: NotificationChannels.followupUpdateName,
        description: NotificationChannels.followupUpdateDescription,
      );
      _initialized = true;
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> areNotificationsEnabled() async {
    if (!_isAndroidPlatform()) return false;
    if (!await initialize()) return false;
    try {
      return (await _gateway.areAndroidNotificationsEnabled()) ?? false;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<NotificationPermissionStatus> ensurePermission({
    bool force = false,
  }) async {
    if (!_isAndroidPlatform()) {
      return NotificationPermissionStatus.unavailable;
    }
    if (!await initialize()) {
      return NotificationPermissionStatus.error;
    }
    try {
      final enabled = await _gateway.areAndroidNotificationsEnabled();
      if (enabled == true) {
        return NotificationPermissionStatus.granted;
      }

      if (!force && await _wasPermissionAlreadyRequested()) {
        return NotificationPermissionStatus.alreadyRequested;
      }

      await _markPermissionRequested();
      final granted = await _gateway.requestAndroidNotificationsPermission();
      if (granted == null) {
        return NotificationPermissionStatus.unavailable;
      }
      return granted
          ? NotificationPermissionStatus.granted
          : NotificationPermissionStatus.denied;
    } catch (_) {
      return NotificationPermissionStatus.error;
    }
  }

  Future<bool> _wasPermissionAlreadyRequested() async {
    if (_permissionRequestedInMemory) return true;
    try {
      final prefs = await _preferencesProvider();
      final stored = prefs.getBool(permissionRequestedKey) ?? false;
      if (stored) _permissionRequestedInMemory = true;
      return stored;
    } catch (_) {
      return _permissionRequestedInMemory;
    }
  }

  Future<void> _markPermissionRequested() async {
    _permissionRequestedInMemory = true;
    try {
      final prefs = await _preferencesProvider();
      await prefs.setBool(permissionRequestedKey, true);
    } catch (_) {
      // Abaikan kegagalan persistence flag agar permintaan izin tidak crash.
    }
  }

  @override
  Future<bool> show(NotificationMessage message) async {
    if (!await areNotificationsEnabled()) {
      return false;
    }
    try {
      await _gateway.showNotification(message);
      return true;
    } catch (_) {
      return false;
    }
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
    if (!_isAndroidPlatform() || !_initialized) return;
    try {
      await _gateway.cancel(id);
    } catch (_) {
      // Tidak boleh melempar error ke caller sinkronisasi.
    }
  }

  @override
  Future<void> cancelAll() async {
    if (!_isAndroidPlatform() || !_initialized) return;
    try {
      await _gateway.cancelAll();
    } catch (_) {
      // Tidak boleh melempar error ke caller sinkronisasi.
    }
  }
}
