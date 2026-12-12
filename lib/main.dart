import 'dart:async';

import 'package:flutter/material.dart';

import 'app_modules.dart';
import 'features/auth/auth_module.dart';
import 'features/timeline/timeline_module.dart';
import 'routes/app_routes.dart';
import 'theme/app_theme.dart';

final GlobalKey<NavigatorState> appNavigatorKey = GlobalKey<NavigatorState>();

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  AppModules.init();

  // Inisialisasi notifikasi lokal & izin Android 13+ (non-blocking).
  unawaited(
    AppModules.notifications
        .initialize(onNotificationTap: _handleNotificationTap)
        .then((_) => AppModules.notifications.ensurePermission()),
  );

  // Daftarkan WorkManager periodik (15 menit) khusus Android/iOS.
  if (AppModules.supportsWorkManager && !AppModules.useMockMode) {
    unawaited(_initBackgroundWorker());
  }

  AppModules.syncOrchestrator.start();
  if (!AppModules.useMockMode) {
    AppModules.followupUpdateScheduler.start();
  }

  runApp(AuthScope(controller: AuthModule.controller, child: const AspalApp()));
}

Future<void> _initBackgroundWorker() async {
  try {
    await AppModules.backgroundWorker.initialize();
    await AppModules.backgroundWorker.registerPeriodicSync();
  } catch (_) {
    // Kegagalan inisialisasi WorkManager tidak boleh memblokir aplikasi.
  }
}

void _handleNotificationTap(String? payload) {
  if (payload == null || !payload.startsWith('report:')) return;
  final serverReportId = payload.substring('report:'.length).trim();
  if (serverReportId.isEmpty) return;
  final nav = appNavigatorKey.currentState;
  if (nav == null || !AuthModule.controller.isAuthenticated) return;

  unawaited(() async {
    final token = await AuthModule.sessionPort.accessToken();
    final headers = token != null && token.isNotEmpty
        ? {'Authorization': 'Bearer $token'}
        : null;
    nav.push(
      MaterialPageRoute<void>(
        builder: (_) => PublicReportDetailScreen(
          serverReportId: serverReportId,
          timelineRepository: AppModules.timeline.timelineRepository,
          followupRepository: AppModules.timeline.followupRepository,
          currentUserId: AuthModule.controller.currentUser?.userId,
          authHeaders: headers,
        ),
      ),
    );
  }());
}

class AspalApp extends StatefulWidget {
  const AspalApp({super.key});

  @override
  State<AspalApp> createState() => _AspalAppState();
}

class _AspalAppState extends State<AspalApp> with WidgetsBindingObserver {
  bool _wasAuthenticated = false;
  bool _reauthNavigated = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _wasAuthenticated = AuthModule.controller.isAuthenticated;
    AuthModule.controller.addListener(_onAuthChanged);
  }

  @override
  void dispose() {
    AuthModule.controller.removeListener(_onAuthChanged);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  void _onAuthChanged() {
    final controller = AuthModule.controller;
    if (controller.requiresReauth && !_reauthNavigated) {
      _reauthNavigated = true;
      _wasAuthenticated = false;
      appNavigatorKey.currentState?.pushNamedAndRemoveUntil(
        AppRoutes.login,
        (route) => false,
      );
      return;
    }

    if (controller.isAuthenticated) {
      _reauthNavigated = false;
      if (!_wasAuthenticated) {
        _wasAuthenticated = true;
        AppModules.syncOrchestrator.scheduleTrigger();
        if (!AppModules.useMockMode) {
          unawaited(AppModules.followupUpdateScheduler.runCheck());
          if (AppModules.supportsWorkManager) {
            unawaited(
              AppModules.backgroundWorker.registerPeriodicSync().catchError(
                (_) {},
              ),
            );
          }
        }
      }
    } else {
      _wasAuthenticated = false;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed &&
        AuthModule.controller.isAuthenticated) {
      AppModules.syncOrchestrator.scheduleTrigger();
      if (!AppModules.useMockMode) {
        unawaited(AppModules.followupUpdateScheduler.runCheck());
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      navigatorKey: appNavigatorKey,
      title: 'ASPAL',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.light,
      initialRoute: AppRoutes.splash,
      onGenerateRoute: AppRoutes.onGenerateRoute,
      onUnknownRoute: AppRoutes.onUnknownRoute,
    );
  }
}
