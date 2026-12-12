import 'package:flutter/widgets.dart';
import 'package:workmanager/workmanager.dart';

import '../../app_modules.dart';

const String kBackgroundSyncTaskName = 'aspal_periodic_sync';
const String kBackgroundSyncOneOffName = 'aspal_oneoff_sync';

@pragma('vm:entry-point')
void callbackDispatcher() {
  Workmanager().executeTask((task, inputData) async {
    return runBackgroundSyncTask();
  });
}

/// Menjalankan satu siklus sinkronisasi + pemeriksaan update pada isolate background.
///
/// Mengembalikan `true` agar WorkManager tidak melakukan reschedule tak terbatas
/// ketika sesi tidak aktif atau offline; mekanisme retry/backoff ditangani
/// oleh [SyncEngine] melalui klaim atomik SQLite.
Future<bool> runBackgroundSyncTask({
  AppModules? modules,
  bool closeDatabaseOnFinish = true,
}) async {
  final ownsModules = modules == null;
  if (ownsModules) {
    WidgetsFlutterBinding.ensureInitialized();
  }
  final activeModules = modules ?? AppModules.create();
  try {
    await activeModules.notificationService.initialize();
    final session = await activeModules.sessionPort.currentSession();
    if (session == null || !session.isAuthenticated || session.userId.isEmpty) {
      return true;
    }

    await activeModules.syncEngine.trigger(session.userId);

    final latestSession = await activeModules.sessionPort.currentSession();
    if (latestSession == null ||
        !latestSession.isAuthenticated ||
        latestSession.userId != session.userId ||
        latestSession.sessionGeneration != session.sessionGeneration) {
      return true;
    }

    await activeModules.updateScheduler.runCheck();
    return true;
  } catch (error) {
    debugPrint('Background sync task error: $error');
    return true;
  } finally {
    if (ownsModules) {
      await activeModules.disposeLifecycleServices();
      if (closeDatabaseOnFinish) {
        await activeModules.database.close();
      }
    }
  }
}

/// Pembungkus pendaftaran WorkManager untuk sinkronisasi latar belakang (FR-12).
class BackgroundSyncWorker {
  BackgroundSyncWorker({Workmanager? workmanager})
    : _workmanager = workmanager ?? Workmanager();

  final Workmanager _workmanager;

  Future<void> initialize() => _workmanager.initialize(callbackDispatcher);

  Future<void> registerPeriodicSync() => _workmanager.registerPeriodicTask(
    kBackgroundSyncTaskName,
    kBackgroundSyncTaskName,
    frequency: const Duration(minutes: 15),
    constraints: Constraints(networkType: NetworkType.connected),
    existingWorkPolicy: ExistingPeriodicWorkPolicy.keep,
  );

  Future<void> triggerOneOffSync() => _workmanager.registerOneOffTask(
    kBackgroundSyncOneOffName,
    kBackgroundSyncOneOffName,
    constraints: Constraints(networkType: NetworkType.connected),
    existingWorkPolicy: ExistingWorkPolicy.replace,
  );

  Future<void> cancelAll() => _workmanager.cancelAll();
}
