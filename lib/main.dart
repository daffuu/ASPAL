import 'package:flutter/material.dart';

import 'app_modules.dart';
import 'features/auth/auth_module.dart';
import 'routes/app_routes.dart';
import 'theme/app_theme.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final modules = AppModules.instance;
  await modules.startLifecycleServices(
    onNotificationTap: _handleNotificationTap,
  );
  runApp(AuthScope(controller: AuthModule.controller, child: const AspalApp()));
}

void _handleNotificationTap(String? payload) {
  final serverReportId = AppModules.extractServerReportIdFromPayload(payload);
  if (serverReportId == null) return;
  AppRoutes.navigatorKey.currentState?.pushNamed(
    AppRoutes.publicReportDetail,
    arguments: serverReportId,
  );
}

class AspalApp extends StatelessWidget {
  const AspalApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'ASPAL',
      debugShowCheckedModeBanner: false,
      navigatorKey: AppRoutes.navigatorKey,
      theme: AppTheme.light,
      initialRoute: AppRoutes.splash,
      onGenerateRoute: AppRoutes.onGenerateRoute,
      onUnknownRoute: AppRoutes.onUnknownRoute,
    );
  }
}
