import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'core/contracts/contracts.dart';
import 'core/database/app_database.dart';
import 'core/network/api_config.dart';
import 'core/network/http_api_client.dart';
import 'core/network/server_connectivity_service.dart';
import 'core/notifications/local_notification_port_adapter.dart';
import 'core/notifications/local_notification_service.dart';
import 'core/sync/background_sync_worker.dart';
import 'core/sync/followup_update_scheduler.dart';
import 'core/sync/sync_engine.dart';
import 'core/sync/sync_orchestrator.dart';
import 'features/auth/auth_module.dart';
import 'features/reports/reports_module.dart';
import 'features/timeline/data/combined_history_service.dart';
import 'features/timeline/data/feed_local_data_source.dart';
import 'features/timeline/data/followup_account_data_adapter.dart';
import 'features/timeline/data/followup_history_adapter.dart';
import 'features/timeline/data/followup_local_data_source.dart';
import 'features/timeline/data/followup_queue_adapter.dart';
import 'features/timeline/data/followup_repository_impl.dart';
import 'features/timeline/data/followup_update_checker.dart';
import 'features/timeline/data/timeline_repository_impl.dart';
import 'features/timeline/data/timeline_watermark_store.dart';
import 'features/timeline/domain/repositories/followup_repository.dart';
import 'features/timeline/domain/repositories/timeline_repository.dart';

class _DeferredSessionPort implements SessionPort {
  _DeferredSessionPort(this._resolve);

  final SessionPort Function() _resolve;

  @override
  Future<String?> accessToken() => _resolve().accessToken();

  @override
  Future<SessionSnapshot?> currentSession() => _resolve().currentSession();

  @override
  Future<RefreshOutcome> refreshSession() => _resolve().refreshSession();

  @override
  Stream<SessionSnapshot?> get sessionChanges => _resolve().sessionChanges;

  @override
  Future<void> signOut() => _resolve().signOut();
}

class _DeferredSyncPort implements SyncPort {
  _DeferredSyncPort(this._resolve);

  final SyncPort Function() _resolve;

  @override
  Future<void> pauseAndDrain(String userId) => _resolve().pauseAndDrain(userId);

  @override
  Stream<QueueState> get queueStateChanges => _resolve().queueStateChanges;

  @override
  Future<void> resume(String userId) => _resolve().resume(userId);

  @override
  Future<void> retry(SyncKind kind, String clientUuid) =>
      _resolve().retry(kind, clientUuid);

  @override
  Future<void> trigger(String userId) => _resolve().trigger(userId);
}

/// Composition root tunggal aplikasi ASPAL (I3-B).
class AppModules {
  AppModules._({
    required this.baseUrl,
    required this.database,
    required this.apiClient,
    required this.connectivityPort,
    required this.sessionPort,
    required this.reportsModule,
    required this.timelineRepository,
    required this.followupRepository,
    required this.combinedHistoryService,
    required this.syncEngine,
    required this.syncOrchestrator,
    required this.notificationService,
    required this.notificationPort,
    required this.updateChecker,
    required this.updateScheduler,
    required this.backgroundWorker,
    required this.followupAccountAdapter,
  });

  static AppModules? _instance;

  static AppModules get instance => _instance ??= AppModules.create();

  @visibleForTesting
  static void setInstanceForTesting(AppModules? value) {
    _instance = value;
  }

  factory AppModules.create({
    AppDatabase? database,
    String? baseUrl,
    ApiClient? apiClient,
    ConnectivityPort? connectivityPort,
    NotificationService? notificationService,
    BackgroundSyncWorker? backgroundWorker,
    bool registerAuthModule = true,
  }) {
    final resolvedBaseUrl = ApiConfig.normalizeApiBaseUrl(
      baseUrl ?? ApiConfig.configuredBaseUrl(),
    );
    final db = database ?? AppDatabase.instance;

    late final SyncEngine engine;
    final deferredSession = _DeferredSessionPort(() => AuthModule.sessionPort);
    final deferredSync = _DeferredSyncPort(() => engine);

    final client =
        apiClient ??
        HttpApiClient(baseUrl: resolvedBaseUrl, sessionPort: deferredSession);
    final connectivity =
        connectivityPort ?? ServerConnectivityService(apiClient: client);

    if (registerAuthModule) {
      AuthModule.init(apiClient: client, syncPort: deferredSync);
    }

    final session = AuthModule.sessionPort;
    final reports = ReportsModule(
      db,
      AuthModule.repository,
      sync: deferredSync,
      followups: followupQuotaItems,
      api: client,
      sessions: session,
      mediaBaseUrl: resolvedBaseUrl,
    );

    final feedLocal = FeedLocalDataSource(() => db.database);
    final followupLocal = FollowupLocalDataSource(() => db.database);
    final watermarks = TimelineWatermarkStore(() => db.database);
    final followupAccount = FollowupAccountDataAdapter(
      followups: followupLocal,
      feed: feedLocal,
      watermarks: watermarks,
    );

    if (registerAuthModule) {
      AuthModule.gateway.clearGateways();
      AuthModule.gateway.registerGateway(reports.gateway);
      AuthModule.gateway.registerGateway(followupAccount);

      AuthModule.accountDataPort.clearPorts();
      AuthModule.accountDataPort.registerPort(reports.gateway);
      AuthModule.accountDataPort.registerPort(followupAccount);
    }

    final reportQueueAdapter = reports.createQueueAdapter(session);
    final followupQueueAdapter = FollowupQueueAdapter(
      local: followupLocal,
      feed: feedLocal,
      session: session,
    );

    engine = SyncEngine(
      sessionPort: session,
      apiClient: client,
      connectivityPort: connectivity,
      adapters: [reportQueueAdapter, followupQueueAdapter],
    );

    final timelineRepo = TimelineRepositoryImpl(
      local: feedLocal,
      api: client,
      session: session,
      watermarks: watermarks,
      mediaBaseUrl: resolvedBaseUrl,
    );
    final followupRepo = FollowupRepositoryImpl(
      local: followupLocal,
      session: session,
      quota: reports.quota,
      sync: engine,
    );
    final followupHistory = FollowupHistoryAdapter(
      local: followupLocal,
      api: client,
      session: session,
      mediaBaseUrl: resolvedBaseUrl,
    );
    final combinedHistory = CombinedHistoryService(
      reportHistory: reports.history,
      followupHistory: followupHistory,
      session: session,
      sync: engine,
      accountDataPorts: [reports.gateway, followupAccount],
    );

    final notifService = notificationService ?? LocalNotificationService();
    final notifPort = LocalNotificationPortAdapter(notifService);
    final checker = FollowupUpdateChecker(
      api: client,
      feed: feedLocal,
      notifier: notifPort,
      watermarks: watermarks,
    );
    final scheduler = FollowupUpdateScheduler(
      updateCheckPort: checker,
      sessionPort: session,
      connectivityPort: connectivity,
    );
    final orchestrator = SyncOrchestrator(
      syncPort: engine,
      connectivityPort: connectivity,
      sessionPort: session,
      notificationService: notifService,
    );
    final worker = backgroundWorker ?? BackgroundSyncWorker();

    return AppModules._(
      baseUrl: resolvedBaseUrl,
      database: db,
      apiClient: client,
      connectivityPort: connectivity,
      sessionPort: session,
      reportsModule: reports,
      timelineRepository: timelineRepo,
      followupRepository: followupRepo,
      combinedHistoryService: combinedHistory,
      syncEngine: engine,
      syncOrchestrator: orchestrator,
      notificationService: notifService,
      notificationPort: notifPort,
      updateChecker: checker,
      updateScheduler: scheduler,
      backgroundWorker: worker,
      followupAccountAdapter: followupAccount,
    );
  }

  final String baseUrl;
  final AppDatabase database;
  final ApiClient apiClient;
  final ConnectivityPort connectivityPort;
  final SessionPort sessionPort;
  final ReportsModule reportsModule;
  final TimelineRepository timelineRepository;
  final FollowupRepository followupRepository;
  final CombinedHistoryService combinedHistoryService;
  final SyncEngine syncEngine;
  final SyncOrchestrator syncOrchestrator;
  final NotificationService notificationService;
  final NotificationPort notificationPort;
  final FollowupUpdateChecker updateChecker;
  final FollowupUpdateScheduler updateScheduler;
  final BackgroundSyncWorker backgroundWorker;
  final FollowupAccountDataAdapter followupAccountAdapter;

  StreamSubscription<SessionSnapshot?>? _sessionSub;
  bool _lifecycleStarted = false;

  Future<void> startLifecycleServices({
    void Function(String? payload)? onNotificationTap,
    bool initializeBackgroundWorker = true,
  }) async {
    if (_lifecycleStarted) return;
    _lifecycleStarted = true;

    await notificationService.initialize(onNotificationTap: onNotificationTap);
    syncOrchestrator.start();

    if (initializeBackgroundWorker &&
        !kIsWeb &&
        defaultTargetPlatform == TargetPlatform.android) {
      try {
        await backgroundWorker.initialize();
      } catch (error) {
        debugPrint('Inisialisasi WorkManager tertunda: $error');
      }
    }

    _sessionSub = sessionPort.sessionChanges.listen((snapshot) {
      unawaited(_onSessionChanged(snapshot));
    });

    final current = await sessionPort.currentSession();
    if (current != null && current.isAuthenticated) {
      await _onSessionChanged(current);
    }
  }

  Future<void> _onSessionChanged(SessionSnapshot? snapshot) async {
    if (snapshot == null || !snapshot.isAuthenticated) {
      if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
        try {
          await backgroundWorker.cancelAll();
        } catch (_) {}
      }
      return;
    }

    await syncEngine.resume(snapshot.userId);
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      try {
        await backgroundWorker.registerPeriodicSync();
      } catch (_) {}
    }
    syncOrchestrator.scheduleTrigger();
    unawaited(updateScheduler.runCheck());
  }

  static String? extractServerReportIdFromPayload(String? payload) {
    if (payload == null || payload.trim().isEmpty) return null;
    try {
      final decoded = jsonDecode(payload);
      if (decoded is Map) {
        final reportId = decoded['server_report_id']?.toString().trim();
        if (reportId != null && reportId.isNotEmpty) {
          return reportId;
        }
      }
    } catch (_) {
      return null;
    }
    return null;
  }

  Future<void> disposeLifecycleServices() async {
    _lifecycleStarted = false;
    await _sessionSub?.cancel();
    _sessionSub = null;
    await syncOrchestrator.dispose();
    await syncEngine.dispose();
  }
}

ReportsModule get reportsModule => AppModules.instance.reportsModule;
NotificationService get notificationService =>
    AppModules.instance.notificationService;
