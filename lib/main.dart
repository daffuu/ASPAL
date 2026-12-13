import 'dart:async';

import 'package:flutter/material.dart';

import 'app_modules.dart';
import 'features/auth/auth_module.dart';
import 'routes/report_notification_router.dart';
import 'routes/app_routes.dart';
import 'theme/app_theme.dart';

final GlobalKey<NavigatorState> appNavigatorKey = GlobalKey<NavigatorState>();

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  AppModules.markForegroundActive();
  AppModules.init();
  AppModules.deviceRegistration.onRequestFid = _startFcm;

  // Inisialisasi notifikasi lokal & izin Android 13+ (non-blocking).
  unawaited(
    AppModules.notifications
        .initialize(onNotificationTap: notificationRouter.local)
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

  startFcm();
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

final notificationRouter = ReportNotificationRouter(
  dedupStore: AppModules.supportsMobileLocalStorage
      ? AppModules.notificationDedup
      : null,
  currentUserIdProvider: () => AuthModule.controller.currentUser?.userId,
  isAuthenticatedProvider: () => AuthModule.controller.isAuthenticated,
  isAuthInitializingProvider: () => AuthModule.controller.isInitializingAuth,
);
Future<void> _startFcm() => AppModules.fcm.start(
  foreground: notificationRouter.foreground,
  opened: notificationRouter.opened,
);
void startFcm() => unawaited(_startFcm());

class AspalApp extends StatefulWidget {
  const AspalApp({super.key});

  @override
  State<AspalApp> createState() => _AspalAppState();
}

class _AspalAppState extends State<AspalApp> with WidgetsBindingObserver {
  bool _wasAuthenticated = false;
  String? _previousUser;
  bool _reauthNavigated = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _wasAuthenticated = AuthModule.controller.isAuthenticated;
    _previousUser = AuthModule.controller.currentUser?.userId;
    AuthModule.controller.addListener(_onAuthChanged);
  }

  @override
  void dispose() {
    AppModules.markForegroundInactive();
    AuthModule.controller.removeListener(_onAuthChanged);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  void _onAuthChanged() {
    final controller = AuthModule.controller;
    final user = controller.currentUser?.userId;
    if ((_previousUser != null &&
            (user != _previousUser || !controller.isAuthenticated)) ||
        (!controller.isAuthenticated && !controller.isInitializingAuth)) {
      notificationRouter.sessionEnded();
    }
    _previousUser = user;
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
    if (state == AppLifecycleState.resumed) {
      AppModules.markForegroundActive();
      startFcm();
      unawaited(_handleAppResumed());
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      AppModules.markForegroundInactive();
    }
  }

  Future<void> _handleAppResumed() async {
    await AuthModule.controller.verifySessionOnResume();
    if (!mounted || !AuthModule.controller.isAuthenticated) return;
    AppModules.syncOrchestrator.scheduleTrigger();
    if (!AppModules.useMockMode) {
      unawaited(AppModules.followupUpdateScheduler.runCheck());
    }
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      navigatorKey: appNavigatorKey,
      scaffoldMessengerKey: notificationRouter.messenger,
      navigatorObservers: [notificationRouter],
      title: 'ASPAL',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.light,
      initialRoute: AppRoutes.splash,
      onGenerateRoute: AppRoutes.onGenerateRoute,
      onUnknownRoute: AppRoutes.onUnknownRoute,
    );
  }
}
