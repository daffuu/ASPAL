import 'dart:async';

import 'package:flutter/foundation.dart';

import 'core/contracts/contracts.dart';
import 'core/database/app_database.dart';
import 'core/network/http_api_client.dart';
import 'core/network/server_connectivity_service.dart';
import 'core/notifications/device_registration_service.dart';
import 'core/notifications/local_notification_port_adapter.dart';
import 'core/notifications/local_notification_service.dart';
import 'core/notifications/fcm_notification_service.dart';
import 'core/notifications/notification_dedup_store.dart';
import 'core/sync/background_sync_worker.dart';
import 'core/sync/followup_update_scheduler.dart';
import 'core/sync/sync_engine.dart';
import 'core/sync/sync_orchestrator.dart';
import 'features/auth/auth_module.dart';
import 'features/reports/reports_module.dart';
import 'features/timeline/timeline_module.dart';

/// Base URL server ASPAL dikonfigurasi lewat `--dart-define=API_BASE_URL=...`.
/// Default loopback `http://127.0.0.1:8000` cocok untuk perangkat USB dengan
/// `adb reverse tcp:8000 tcp:8000`; emulator memakai `http://10.0.2.2:8000`.
const String kApiBaseUrl = String.fromEnvironment(
  'API_BASE_URL',
  defaultValue: 'http://127.0.0.1:8000',
);

/// Mode mock eksplisit hanya untuk dev/test (`--dart-define=ASPAL_USE_MOCK=true`).
/// Mode produksi/nyata tidak pernah otomatis beralih ke mock.
const bool kUseMockBackend = bool.fromEnvironment(
  'ASPAL_USE_MOCK',
  defaultValue: false,
);

/// Proxy [SessionPort] untuk memutus siklus dependensi `HttpApiClient` <-> `AuthModule`.
class _DeferredSessionPort implements SessionPort {
  @override
  Future<SessionSnapshot?> currentSession() =>
      AuthModule.sessionPort.currentSession();

  @override
  Stream<SessionSnapshot?> get sessionChanges =>
      AuthModule.sessionPort.sessionChanges;

  @override
  Future<String?> accessToken() => AuthModule.sessionPort.accessToken();

  @override
  Future<RefreshOutcome> refreshSession() =>
      AuthModule.sessionPort.refreshSession();

  @override
  Future<void> signOut() => AuthModule.sessionPort.signOut();
}

/// Proxy [SyncPort] untuk memutus siklus dependensi `AuthModule`/`ReportsModule`/`TimelineModule` <-> `SyncEngine`.
class _DeferredSyncPort implements SyncPort {
  SyncPort? target;

  @override
  Future<void> trigger(String userId) =>
      target?.trigger(userId) ?? Future.value();

  @override
  Future<void> retry(SyncKind kind, String clientUuid) =>
      target?.retry(kind, clientUuid) ?? Future.value();

  @override
  Future<void> pauseAndDrain(String userId) =>
      target?.pauseAndDrain(userId) ?? Future.value();

  @override
  Future<void> resume(String userId) =>
      target?.resume(userId) ?? Future.value();

  @override
  Stream<QueueState> get queueStateChanges =>
      target?.queueStateChanges ?? const Stream<QueueState>.empty();
}

/// Container wiring tunggal seluruh modul produksi ASPAL (P0 + Integrasi Final).
class AppModules {
  AppModules._();

  static bool _initialized = false;
  static String _apiBaseUrl = kApiBaseUrl;
  static bool _useMockMode = kUseMockBackend;
  static AppDatabase _database = AppDatabase.instance;

  static late NotificationService notifications;
  static final fcm = FcmNotificationService();
  static late NotificationDedupStore notificationDedup;
  static late DeviceRegistrationService deviceRegistration;
  static late NotificationPort notificationPort;
  static late HttpApiClient apiClient;
  static late ServerConnectivityService connectivity;
  static late ReportsModule reports;
  static late TimelineModule timeline;
  static late SyncEngine syncEngine;
  static late SyncOrchestrator syncOrchestrator;
  static late FollowupUpdateScheduler followupUpdateScheduler;
  static late BackgroundSyncWorker backgroundWorker;

  static bool get isInitialized => _initialized;
  static String get apiBaseUrl => _apiBaseUrl;
  static String get mediaBaseUrl => apiClient.originBaseUrl;
  static bool get useMockMode => _useMockMode;

  static bool get supportsMobileLocalStorage =>
      !kIsWeb &&
      const {
        TargetPlatform.android,
        TargetPlatform.iOS,
        TargetPlatform.macOS,
        TargetPlatform.linux,
        TargetPlatform.windows,
      }.contains(defaultTargetPlatform);

  static bool get supportsWorkManager =>
      !kIsWeb &&
      const {
        TargetPlatform.android,
        TargetPlatform.iOS,
      }.contains(defaultTargetPlatform);

  static void init({
    String? baseUrl,
    bool? useMock,
    bool forBackground = false,
  }) {
    if (_initialized && !forBackground) return;

    _apiBaseUrl = (baseUrl ?? kApiBaseUrl).trim();
    _useMockMode = useMock ?? kUseMockBackend;
    // Isolate background WorkManager harus memakai koneksi SQLite terpisah
    // (`singleInstance: false`) agar transaksi COMMIT tidak bentrok dengan isolate UI utama.
    _database = forBackground
        ? AppDatabase(singleInstance: false)
        : AppDatabase.instance;

    notifications = LocalNotificationService();
    notificationDedup = NotificationDedupStore(() => _database.database);
    notificationPort = LocalNotificationPortAdapter(
      notifications,
      dedupStore: supportsMobileLocalStorage ? notificationDedup : null,
      userIdProvider: () => AuthModule.controller.currentUser?.userId,
    );

    final deferredSession = _DeferredSessionPort();
    final deferredSync = _DeferredSyncPort();

    apiClient = HttpApiClient(
      baseUrl: _apiBaseUrl,
      sessionPort: deferredSession,
    );
    connectivity = ServerConnectivityService(apiClient: apiClient);

    deviceRegistration = DeviceRegistrationService(
      apiClient: apiClient,
      sessionPort: deferredSession,
      connectivityPort: connectivity,
      deviceIdProvider: readDeviceId,
      installationIdListenable: fcm.installationId,
      openDatabase: () => _database.database,
    );

    // Inisialisasi AuthModule dengan ApiClient nyata (kecuali ASPAL_USE_MOCK=true eksplisit).
    AuthModule.init(
      apiClient: _useMockMode ? null : apiClient,
      useMockRemote: _useMockMode,
      syncPort: deferredSync,
      onBeforeRemoteLogout: _useMockMode
          ? null
          : (_, accessToken) =>
                deviceRegistration.deactivateOnLogout(accessToken: accessToken),
    );

    reports = ReportsModule(
      _database,
      AuthModule.repository,
      sync: deferredSync,
      followups: followupQuotaItems,
      api: _useMockMode ? null : apiClient,
      sessions: AuthModule.sessionPort,
      mediaBaseUrl: apiClient.originBaseUrl,
    );

    timeline = TimelineModule(
      database: _database,
      api: apiClient,
      session: AuthModule.sessionPort,
      quota: reports.quota,
      sync: deferredSync,
      notifier: notificationPort,
      reportHistory: reports.history,
      extraAccountDataPorts: [reports.gateway],
      enqueueReportDrafts: reports.enqueueValidDrafts,
      mediaBaseUrl: apiClient.originBaseUrl,
    );

    // Daftarkan kedua AccountDataPort (Laporan + Tindak Lanjut/Timeline + Dedup Notifikasi) tanpa duplikasi.
    if (supportsMobileLocalStorage) {
      AuthModule.accountDataPort.clearPorts();
      AuthModule.accountDataPort.registerPort(reports.gateway);
      AuthModule.accountDataPort.registerPort(timeline.accountDataAdapter);
      AuthModule.accountDataPort.registerPort(
        NotificationDedupAccountDataAdapter(notificationDedup),
      );
    }

    syncEngine = SyncEngine(
      sessionPort: AuthModule.sessionPort,
      apiClient: apiClient,
      connectivityPort: connectivity,
      adapters: [reports.queue!, timeline.queueAdapter],
      scheduleForegroundRetries: !forBackground,
    );
    deferredSync.target = syncEngine;

    syncOrchestrator = SyncOrchestrator(
      syncPort: syncEngine,
      connectivityPort: connectivity,
      sessionPort: AuthModule.sessionPort,
      notificationService: notifications,
    );

    followupUpdateScheduler = FollowupUpdateScheduler(
      updateCheckPort: timeline.updateChecker,
      sessionPort: AuthModule.sessionPort,
      connectivityPort: connectivity,
    );

    backgroundWorker = BackgroundSyncWorker();
    if (!forBackground && !_useMockMode) {
      deviceRegistration.start();
    }
    _initialized = true;
  }

  static void ensureInitialized() {
    if (!_initialized) {
      init();
    }
  }

  /// Membaca `device_id` persisten dari tabel `app_state` SQLite v2 (audit).
  static Future<String?> readDeviceId() async {
    try {
      final db = await _database.database;
      final rows = await db.query(
        'app_state',
        columns: ['device_id'],
        where: 'id = 1',
        limit: 1,
      );
      if (rows.isEmpty) return null;
      return rows.single['device_id'] as String?;
    } catch (_) {
      return null;
    }
  }

  /// Membatalkan tugas latar belakang WorkManager (dipanggil saat logout).
  static Future<void> cancelBackgroundTasks() async {
    if (!supportsWorkManager || !_initialized) return;
    try {
      await backgroundWorker.cancelAll();
    } catch (_) {
      // Jangan gagalkan logout bila WorkManager tidak tersedia.
    }
  }

  /// Entry point isolate WorkManager untuk sinkronisasi latar belakang & cek update FR-28.
  static Future<void> runBackgroundWork() async {
    init(forBackground: true);
    try {
      if (_useMockMode) return;
      await notifications.initialize();
      final session = await AuthModule.sessionPort.currentSession();
      if (session == null || !session.isAuthenticated) return;
      if (!await connectivity.isServerReachable()) return;

      try {
        await syncEngine.trigger(session.userId);
      } catch (_) {
        // Isolasi error antar tugas latar belakang (M3-E).
      }

      try {
        await followupUpdateScheduler.runCheck();
      } catch (_) {
        // Isolasi error pemeriksaan tindak lanjut.
      }
    } finally {
      await _database.close();
    }
  }
}

/// Getter kompatibilitas mundur bagi layar/layanan yang mengimpor top-level `reportsModule`.
ReportsModule get reportsModule {
  AppModules.ensureInitialized();
  return AppModules.reports;
}

/// Getter kompatibilitas mundur bagi layanan notifikasi global.
NotificationService get notificationService {
  AppModules.ensureInitialized();
  return AppModules.notifications;
}
