import 'core/database/app_database.dart';
import 'core/notifications/local_notification_service.dart';
import 'core/notifications/notification_service.dart';
import 'features/auth/auth_module.dart';
import 'features/reports/reports_module.dart';

final reportsModule = ReportsModule(
  AppDatabase.instance,
  AuthModule.repository,
);

NotificationService notificationService = LocalNotificationService();
