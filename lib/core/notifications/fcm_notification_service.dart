import 'dart:async';

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import '../../features/auth/data/datasources/auth_local_data_source.dart';
import '../../features/auth/data/services/profile_cache_service.dart';
import '../../features/auth/data/services/secure_storage_service.dart';
import '../../features/auth/domain/models/auth_session.dart';
import '../../firebase_options.dart';
import '../database/app_database.dart';
import 'local_notification_service.dart';
import 'notification_dedup_store.dart';
import 'notification_service.dart';

@pragma('vm:entry-point')
Future<void> fcmBackgroundHandler(RemoteMessage message) async {
  WidgetsFlutterBinding.ensureInitialized();
  await Firebase.initializeApp(options: DefaultFirebaseOptions.android);
  await handleBackgroundRemoteMessage(message);
}

/// Menangani pesan FCM pada background/terminated isolate secara aman dan terdeduplikasi.
///
/// - Jika sesi lokal tidak aktif (mis. setelah logout offline) atau `target_user_id`
///   tidak cocok dengan pengguna aktif, pesan ditekan agar tidak membocorkan informasi.
/// - Jika pesan memiliki `notification` payload (mis. dari Firebase Console), Android
///   sudah menampilkannya; handler hanya mencatat event deduplikasi agar polling tidak ganda.
/// - Jika pesan berupa data-only payload (dari backend FastAPI), handler menampilkan
///   notifikasi lokal melalui [NotificationService] setelah memastikan belum pernah tampil.
Future<bool> handleBackgroundRemoteMessage(
  RemoteMessage message, {
  Future<AuthSession?> Function()? readSession,
  NotificationDedupStore? dedupStore,
  NotificationService? notificationService,
  Future<void> Function()? closeDatabase,
}) async {
  if (message.data['type'] != 'report_update') {
    return false;
  }

  AppDatabase? ownedDb;
  try {
    final session =
        await (readSession ??
            () => AuthLocalDataSourceImpl(
              secureStorageService: SecureStorageService(),
              profileCacheService: ProfileCacheService(),
            ).getSession())();
    if (session == null || !session.isOfflineSessionValid()) {
      return false;
    }

    final targetUserId = message.data['target_user_id']?.toString().trim();
    if (targetUserId != null &&
        targetUserId.isNotEmpty &&
        targetUserId != session.userId) {
      return false;
    }

    final eventId =
        (message.data['event_id'] ??
                message.messageId ??
                message.data['server_followup_id'])
            ?.toString()
            .trim();
    final serverFollowupId = message.data['server_followup_id']
        ?.toString()
        .trim();
    final serverReportId = message.data['server_report_id']?.toString().trim();

    NotificationDedupStore activeDedup;
    if (dedupStore != null) {
      activeDedup = dedupStore;
    } else {
      ownedDb = AppDatabase(singleInstance: false);
      activeDedup = NotificationDedupStore(() => ownedDb!.database);
    }

    var isNew = true;
    if (eventId != null && eventId.isNotEmpty) {
      isNew = await activeDedup.markIfNew(
        userId: session.userId,
        eventId: eventId,
        serverFollowupId: serverFollowupId,
        source: message.notification != null
            ? 'fcm_console_bg'
            : 'fcm_background',
      );
    }

    // Pesan dengan `notification` block sudah ditampilkan Android OS secara otomatis.
    if (message.notification != null || !isNew) {
      return false;
    }

    final notifier = notificationService ?? LocalNotificationService();
    await notifier.initialize();
    final title = message.data['title']?.toString().trim().isNotEmpty == true
        ? message.data['title'].toString().trim()
        : 'Tindak Lanjut Baru';
    final body = message.data['body']?.toString().trim().isNotEmpty == true
        ? message.data['body'].toString().trim()
        : 'Ada pembaruan kondisi jalan pada laporan Anda.';

    final effectiveTargetUserId =
        (targetUserId != null && targetUserId.isNotEmpty)
        ? targetUserId
        : session.userId;
    final encodedPayload = (serverReportId != null && serverReportId.isNotEmpty)
        ? (effectiveTargetUserId.isNotEmpty
              ? 'report:$serverReportId|$effectiveTargetUserId'
              : 'report:$serverReportId')
        : null;

    return await notifier.showFollowupUpdateNotification(
      serverFollowupId:
          (serverFollowupId != null && serverFollowupId.isNotEmpty)
          ? serverFollowupId
          : (eventId ?? serverReportId ?? 'report_update'),
      title: title,
      body: body,
      payload: encodedPayload,
    );
  } catch (_) {
    return false;
  } finally {
    if (closeDatabase != null) {
      await closeDatabase();
    } else if (ownedDb != null) {
      await ownedDb.close();
    }
  }
}

class FcmNotificationService {
  final installationId = ValueNotifier<String?>(null);
  bool _listening = false;
  bool _starting = false;

  Future<void> start({
    required void Function(RemoteMessage) foreground,
    required void Function(RemoteMessage) opened,
  }) async {
    if (kIsWeb ||
        defaultTargetPlatform != TargetPlatform.android ||
        _starting) {
      return;
    }
    _starting = true;
    try {
      await Firebase.initializeApp(options: DefaultFirebaseOptions.android);
      final messaging = FirebaseMessaging.instance;
      if (!_listening) {
        FirebaseMessaging.onBackgroundMessage(fcmBackgroundHandler);
        messaging.onRegistered.listen(
          (id) => installationId.value = id,
          onError: (Object _) {},
        );
        FirebaseMessaging.onMessage.listen(foreground);
        FirebaseMessaging.onMessageOpenedApp.listen(opened);
        _listening = true;
      }
      final initial = await messaging.getInitialMessage();
      if (initial != null) opened(initial);
      if (installationId.value == null) await messaging.register();
    } catch (_) {
      // Resume retries initialization or registration after connectivity returns.
    } finally {
      _starting = false;
    }
  }
}
