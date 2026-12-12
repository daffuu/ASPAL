import 'package:workmanager/workmanager.dart';

const String kBackgroundSyncTaskName = 'aspal_periodic_sync';
const String kBackgroundSyncOneOffName = 'aspal_oneoff_sync';

@pragma('vm:entry-point')
void callbackDispatcher() {
  Workmanager().executeTask((task, inputData) async {
    // Pada integrasi akhir (G5), inisialisasi AppDatabase, SessionPort,
    // HttpApiClient, dan SyncEngine dijalankan di isolate ini.
    return Future.value(true);
  });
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
    existingWorkPolicy: ExistingWorkPolicy.keep,
  );

  Future<void> triggerOneOffSync() => _workmanager.registerOneOffTask(
    kBackgroundSyncOneOffName,
    kBackgroundSyncOneOffName,
    constraints: Constraints(networkType: NetworkType.connected),
    existingWorkPolicy: ExistingWorkPolicy.replace,
  );

  Future<void> cancelAll() => _workmanager.cancelAll();
}
