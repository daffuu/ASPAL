import 'package:aspal/routes/report_notification_router.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final valid in [true, false]) {
    testWidgets('Foreground report action for valid UUID: $valid', (
      tester,
    ) async {
      final router = ReportNotificationRouter();
      await tester.pumpWidget(
        MaterialApp(
          scaffoldMessengerKey: router.messenger,
          home: const Scaffold(),
        ),
      );
      router.foreground(
        RemoteMessage(
          notification: const RemoteNotification(body: 'Pembaruan laporan'),
          data: {
            'type': 'report_update',
            'server_report_id': valid
                ? '83c418a4-a189-4453-8530-0a1453933559'
                : '../invalid',
          },
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Pembaruan laporan'), findsOneWidget);
      expect(find.text('Lihat'), valid ? findsOneWidget : findsNothing);
    });
  }
}
