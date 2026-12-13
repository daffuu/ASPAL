import 'package:aspal/core/notifications/fake_notification_service.dart';
import 'package:aspal/core/notifications/local_notification_gateway.dart';
import 'package:aspal/core/notifications/local_notification_service.dart';
import 'package:aspal/core/notifications/notification_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _StubNotificationGateway implements LocalNotificationGateway {
  bool initializeResult = true;
  bool throwOnInitialize = false;
  bool? notificationsEnabled = true;
  bool throwOnEnabledCheck = false;
  bool? requestPermissionResult = true;
  bool throwOnRequestPermission = false;
  bool throwOnShow = false;
  bool throwOnCancel = false;

  int initializeCount = 0;
  int requestPermissionCount = 0;
  final List<String> createdChannelIds = <String>[];
  final List<NotificationMessage> shown = <NotificationMessage>[];
  final List<int> cancelledIds = <int>[];
  int cancelAllCount = 0;
  NotificationTapCallback? tapCallback;

  @override
  Future<bool> initialize({
    required String defaultAndroidIcon,
    NotificationTapCallback? onNotificationTap,
  }) async {
    initializeCount++;
    if (throwOnInitialize) {
      throw StateError('plugin init error');
    }
    tapCallback = onNotificationTap;
    return initializeResult;
  }

  @override
  Future<void> createAndroidChannel({
    required String id,
    required String name,
    String? description,
  }) async {
    createdChannelIds.add(id);
  }

  @override
  Future<bool?> areAndroidNotificationsEnabled() async {
    if (throwOnEnabledCheck) throw StateError('check failed');
    return notificationsEnabled;
  }

  @override
  Future<bool?> requestAndroidNotificationsPermission() async {
    requestPermissionCount++;
    if (throwOnRequestPermission) throw StateError('permission dialog failed');
    return requestPermissionResult;
  }

  @override
  Future<void> showNotification(NotificationMessage message) async {
    if (throwOnShow) throw StateError('show failed');
    shown.add(message);
  }

  @override
  Future<void> cancel(int id) async {
    if (throwOnCancel) throw StateError('cancel failed');
    cancelledIds.add(id);
  }

  @override
  Future<void> cancelAll() async {
    if (throwOnCancel) throw StateError('cancelAll failed');
    cancelAllCount++;
  }

  @override
  Future<String?> getLaunchNotificationPayload() async => null;
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('NotificationIds', () {
    test(
      'ID sync batch dan followup update stabil serta tidak bertabrakan',
      () {
        final first = NotificationIds.forFollowupUpdate('srv-fu-101');
        final second = NotificationIds.forFollowupUpdate('srv-fu-101');
        final third = NotificationIds.forFollowupUpdate('srv-fu-202');

        expect(first, second);
        expect(first, greaterThanOrEqualTo(NotificationIds.followupUpdateBase));
        expect(third, greaterThanOrEqualTo(NotificationIds.followupUpdateBase));
        expect(first, isNot(NotificationIds.syncBatch));
        expect(third, isNot(NotificationIds.syncBatch));
      },
    );
  });

  group('LocalNotificationService', () {
    test(
      'initialize membuat kedua channel Android dan bersifat idempoten',
      () async {
        final gateway = _StubNotificationGateway();
        String? tappedPayload;
        final service = LocalNotificationService(
          gateway: gateway,
          isAndroidPlatform: () => true,
        );

        expect(
          await service.initialize(
            onNotificationTap: (payload) => tappedPayload = payload,
          ),
          isTrue,
        );
        expect(await service.initialize(), isTrue);

        expect(gateway.initializeCount, 1);
        expect(gateway.createdChannelIds, <String>[
          NotificationChannels.syncBatchId,
          NotificationChannels.followupUpdateId,
        ]);

        gateway.tapCallback?.call('report:123');
        expect(tappedPayload, 'report:123');
      },
    );

    test('non-Android tidak crash dan mengembalikan unavailable', () async {
      final gateway = _StubNotificationGateway();
      final service = LocalNotificationService(
        gateway: gateway,
        isAndroidPlatform: () => false,
      );

      expect(await service.initialize(), isFalse);
      expect(
        await service.ensurePermission(),
        NotificationPermissionStatus.unavailable,
      );
      expect(
        await service.showSyncBatchNotification(title: 'Sync', body: 'Done'),
        isFalse,
      );
      expect(gateway.initializeCount, 0);
    });

    test('izin sudah aktif tidak memicu prompt runtime berulang', () async {
      final gateway = _StubNotificationGateway()..notificationsEnabled = true;
      final service = LocalNotificationService(
        gateway: gateway,
        isAndroidPlatform: () => true,
      );

      final status = await service.ensurePermission();

      expect(status, NotificationPermissionStatus.granted);
      expect(gateway.requestPermissionCount, 0);
    });

    test(
      'penolakan izin hanya diminta sekali dan tidak berulang setelah restart',
      () async {
        final gateway = _StubNotificationGateway()
          ..notificationsEnabled = false
          ..requestPermissionResult = false;
        final firstInstance = LocalNotificationService(
          gateway: gateway,
          isAndroidPlatform: () => true,
        );

        expect(
          await firstInstance.ensurePermission(),
          NotificationPermissionStatus.denied,
        );
        expect(gateway.requestPermissionCount, 1);

        expect(
          await firstInstance.ensurePermission(),
          NotificationPermissionStatus.alreadyRequested,
        );
        expect(gateway.requestPermissionCount, 1);

        // Simulasi instance baru setelah aplikasi dibuka ulang
        final secondInstance = LocalNotificationService(
          gateway: gateway,
          isAndroidPlatform: () => true,
        );
        expect(
          await secondInstance.ensurePermission(),
          NotificationPermissionStatus.alreadyRequested,
        );
        expect(gateway.requestPermissionCount, 1);

        // Explicit force tetap diizinkan bila dipicu tindakan pengguna
        gateway.requestPermissionResult = true;
        expect(
          await secondInstance.ensurePermission(force: true),
          NotificationPermissionStatus.granted,
        );
        expect(gateway.requestPermissionCount, 2);
      },
    );

    test(
      'izin ditolak tidak menggagalkan atau memblokir pemanggil notifikasi',
      () async {
        final gateway = _StubNotificationGateway()
          ..notificationsEnabled = false;
        final service = LocalNotificationService(
          gateway: gateway,
          isAndroidPlatform: () => true,
        );

        final shownSync = await service.showSyncBatchNotification(
          title: 'Sinkronisasi selesai',
          body: '2 laporan terkirim',
        );
        final shownFollowup = await service.showFollowupUpdateNotification(
          serverFollowupId: 'fu-1',
          title: 'Tindak lanjut baru',
          body: 'Kondisi jalan diperbarui',
        );

        expect(shownSync, isFalse);
        expect(shownFollowup, isFalse);
        expect(gateway.shown, isEmpty);
      },
    );

    test('menampilkan notifikasi sync dan followup dengan channel serta ID terpisah', () async {
      final gateway = _StubNotificationGateway()..notificationsEnabled = true;
      final service = LocalNotificationService(
        gateway: gateway,
        isAndroidPlatform: () => true,
      );

      expect(
        await service.showSyncBatchNotification(
          title: 'Antrean terkirim',
          body: '3 laporan selesai diunggah',
          payload: 'sync_batch',
        ),
        isTrue,
      );
      expect(
        await service.showFollowupUpdateNotification(
          serverFollowupId: 'fu-99',
          title: 'Ada tindak lanjut baru',
          body: 'Status berubah menjadi Sedang Diperbaiki',
          payload: 'followup:fu-99',
        ),
        isTrue,
      );

      expect(gateway.shown, hasLength(2));
      expect(gateway.shown[0].id, NotificationIds.syncBatch);
      expect(gateway.shown[0].channelId, NotificationChannels.syncBatchId);
      expect(gateway.shown[1].id, NotificationIds.forFollowupUpdate('fu-99'));
      expect(gateway.shown[1].channelId, NotificationChannels.followupUpdateId);

      await service.cancel(NotificationIds.syncBatch);
      await service.cancelAll();
      expect(gateway.cancelledIds, <int>[NotificationIds.syncBatch]);
      expect(gateway.cancelAllCount, 1);
    });

    test('exception plugin ditangani aman tanpa crash', () async {
      final gateway = _StubNotificationGateway()..throwOnInitialize = true;
      final failingInitService = LocalNotificationService(
        gateway: gateway,
        isAndroidPlatform: () => true,
      );

      expect(await failingInitService.initialize(), isFalse);
      expect(
        await failingInitService.ensurePermission(),
        NotificationPermissionStatus.error,
      );
      expect(
        await failingInitService.showSyncBatchNotification(
          title: 'Sync',
          body: 'Body',
        ),
        isFalse,
      );

      final showErrorGateway = _StubNotificationGateway()
        ..notificationsEnabled = true
        ..throwOnShow = true
        ..throwOnCancel = true;
      final showErrorService = LocalNotificationService(
        gateway: showErrorGateway,
        isAndroidPlatform: () => true,
      );

      expect(
        await showErrorService.showSyncBatchNotification(
          title: 'Sync',
          body: 'Body',
        ),
        isFalse,
      );
      await showErrorService.cancel(1);
      await showErrorService.cancelAll();
    });
  });

  group('FakeNotificationService', () {
    test('merekam notifikasi, simulasi tap, dan status izin', () async {
      final fake = FakeNotificationService(
        notificationsEnabled: false,
        permissionResult: NotificationPermissionStatus.granted,
      );
      String? payload;

      await fake.initialize(onNotificationTap: (p) => payload = p);
      expect(
        await fake.ensurePermission(),
        NotificationPermissionStatus.granted,
      );
      expect(
        await fake.showSyncBatchNotification(
          title: 'Selesai',
          body: 'Semua terkirim',
          payload: 'riwayat',
        ),
        isTrue,
      );
      fake.simulateTap('riwayat');

      expect(fake.initializeCount, 1);
      expect(fake.permissionRequestCount, 1);
      expect(fake.shownNotifications, hasLength(1));
      expect(payload, 'riwayat');
    });
  });
}
