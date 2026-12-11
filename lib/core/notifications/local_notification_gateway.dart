import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

import 'notification_service.dart';

/// Abstraksi tipis atas plugin platform agar logika notifikasi dapat diuji tanpa platform channel nyata.
abstract interface class LocalNotificationGateway {
  Future<bool> initialize({
    required String defaultAndroidIcon,
    NotificationTapCallback? onNotificationTap,
  });

  Future<void> createAndroidChannel({
    required String id,
    required String name,
    String? description,
  });

  Future<bool?> areAndroidNotificationsEnabled();

  Future<bool?> requestAndroidNotificationsPermission();

  Future<void> showNotification(NotificationMessage message);

  Future<void> cancel(int id);

  Future<void> cancelAll();
}

/// Implementasi gateway menggunakan `flutter_local_notifications`.
class FlutterLocalNotificationGateway implements LocalNotificationGateway {
  FlutterLocalNotificationGateway({FlutterLocalNotificationsPlugin? plugin})
    : _plugin = plugin ?? FlutterLocalNotificationsPlugin();

  final FlutterLocalNotificationsPlugin _plugin;

  @override
  Future<bool> initialize({
    required String defaultAndroidIcon,
    NotificationTapCallback? onNotificationTap,
  }) async {
    final settings = InitializationSettings(
      android: AndroidInitializationSettings(defaultAndroidIcon),
    );
    final initialized = await _plugin.initialize(
      settings: settings,
      onDidReceiveNotificationResponse: onNotificationTap == null
          ? null
          : (response) => onNotificationTap(response.payload),
    );
    return initialized ?? true;
  }

  @override
  Future<void> createAndroidChannel({
    required String id,
    required String name,
    String? description,
  }) async {
    final android = _plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();
    if (android == null) return;
    await android.createNotificationChannel(
      AndroidNotificationChannel(
        id,
        name,
        description: description,
        importance: Importance.defaultImportance,
      ),
    );
  }

  @override
  Future<bool?> areAndroidNotificationsEnabled() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      return false;
    }
    final android = _plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();
    return android?.areNotificationsEnabled();
  }

  @override
  Future<bool?> requestAndroidNotificationsPermission() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      return null;
    }
    final android = _plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();
    return android?.requestNotificationsPermission();
  }

  @override
  Future<void> showNotification(NotificationMessage message) async {
    final details = NotificationDetails(
      android: AndroidNotificationDetails(
        message.channelId,
        message.channelName,
        channelDescription: message.channelDescription,
        importance: Importance.defaultImportance,
        priority: Priority.defaultPriority,
      ),
    );
    await _plugin.show(
      id: message.id,
      title: message.title,
      body: message.body,
      notificationDetails: details,
      payload: message.payload,
    );
  }

  @override
  Future<void> cancel(int id) => _plugin.cancel(id: id);

  @override
  Future<void> cancelAll() => _plugin.cancelAll();
}
