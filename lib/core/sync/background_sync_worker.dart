import 'package:flutter/widgets.dart';
import 'package:workmanager/workmanager.dart';

import '../../app_modules.dart';

const String kBackgroundSyncTaskName = 'aspal_periodic_sync';
const String kBackgroundSyncOneOffName = 'aspal_oneoff_sync';

@pragma('vm:entry-point')
void callbackDispatcher() {
  Workmanager().executeTask((task, inputData) async {
    WidgetsFlutterBinding.ensureInitialized();
    try {
      await AppModules.runBackgroundWork();
    } catch (_) {
      // Best-effort WorkManager: hindari crash isolate saat offline/sesi habis.
    }
    return true;
  });
}

/// Pembungkus pendaftaran WorkManager untuk sinkronisasi latar belakang (FR-12, FR-28).
class BackgroundSyncWorker {
  BackgroundSyncWorker({Workmanager? workmanager})
    : _workmanager = workmanager ?? Workmanager();

  final Workmanager _workmanager;

  Future<void> initialize() => _workmanager.initialize(callbackDispatcher);

  Future<void> registerPeriodicSync() => _workmanager.registerPeriodicTask(
    kBackgroundSyncTaskName,
    kBackgroundSyncTaskName,
    frequency: const Duration(minutes: 15),
    initialDelay: const Duration(minutes: 15),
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
