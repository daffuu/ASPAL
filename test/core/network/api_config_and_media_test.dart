import 'dart:convert';

import 'package:aspal/core/network/api_config.dart';
import 'package:aspal/core/notifications/fake_notification_service.dart';
import 'package:aspal/core/notifications/local_notification_port_adapter.dart';
import 'package:aspal/features/timeline/data/timeline_mapper.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('ApiConfig menormalisasi dan memvalidasi API_BASE_URL tanpa duplikasi /api/v1', () {
    expect(
      ApiConfig.normalizeApiBaseUrl('http://10.0.2.2:8000'),
      'http://10.0.2.2:8000/api/v1',
    );
    expect(
      ApiConfig.normalizeApiBaseUrl('http://10.0.2.2:8000/api/v1/'),
      'http://10.0.2.2:8000/api/v1',
    );
    expect(
      ApiConfig.normalizeApiBaseUrl('http://127.0.0.1:8000/api/v1'),
      'http://127.0.0.1:8000/api/v1',
    );

    expect(
      () => ApiConfig.validateApiBaseUrl(
        'http://10.0.2.2:8000/api/v1',
        isRelease: false,
      ),
      returnsNormally,
    );
    expect(
      () => ApiConfig.validateApiBaseUrl(
        'http://10.0.2.2:8000/api/v1',
        isRelease: true,
      ),
      throwsFormatException,
    );
    expect(
      () => ApiConfig.validateApiBaseUrl(
        'https://api.aspal.example/api/v1',
        isRelease: true,
      ),
      returnsNormally,
    );
  });

  test('ApiConfig me-resolve URL media dan membatasi header Bearer hanya untuk origin sama', () {
    const base = 'https://api.aspal.example/api/v1';

    expect(
      ApiConfig.resolveMediaUrl('/api/v1/timeline/media/abc', baseUrl: base),
      'https://api.aspal.example/api/v1/timeline/media/abc',
    );
    expect(
      ApiConfig.resolveMediaUrl('/api/v1/media/xyz', baseUrl: base),
      'https://api.aspal.example/api/v1/media/xyz',
    );
    expect(
      ApiConfig.resolveMediaUrl(
        'https://cdn.other.test/img.jpg',
        baseUrl: base,
      ),
      'https://cdn.other.test/img.jpg',
    );

    expect(
      ApiConfig.authHeadersForMedia(
        'https://api.aspal.example/api/v1/media/xyz',
        'secret-tok',
        baseUrl: base,
      ),
      {'Authorization': 'Bearer secret-tok'},
    );
    expect(
      ApiConfig.authHeadersForMedia(
        'https://cdn.other.test/img.jpg',
        'secret-tok',
        baseUrl: base,
      ),
      isNull,
    );
  });

  test('TimelineMapper me-resolve URL media relatif terhadap mediaBaseUrl', () {
    final post = feedPostFromApiJson({
      'server_report_id': 'srv-1',
      'user_id': 'u-1',
      'display_name': 'Ana',
      'category': 'Lubang',
      'severity': 'Sedang',
      'latitude': -6.2,
      'longitude': 106.8,
      'photo_url': '/api/v1/timeline/media/m-1',
      'created_at': '2026-12-10T10:00:00Z',
    }, mediaBaseUrl: 'http://10.0.2.2:8000/api/v1');
    expect(post.photoUrl, 'http://10.0.2.2:8000/api/v1/timeline/media/m-1');

    final followup = followupFromApiJson(
      {
        'followup_id': 'fup-1',
        'server_report_id': 'srv-1',
        'server_followup_id': 'srv-fup-1',
        'user_id': 'u-2',
        'road_condition': 'SEDANG_DIPERBAIKI',
        'photo_remote_url': '/api/v1/timeline/media/m-2',
        'created_at': '2026-12-10T11:00:00Z',
      },
      cachedAt: DateTime.utc(2026, 12, 10, 11, 1),
      mediaBaseUrl: 'http://10.0.2.2:8000/api/v1',
    );
    expect(
      followup.photoRemoteUrl,
      'http://10.0.2.2:8000/api/v1/timeline/media/m-2',
    );
  });

  test('LocalNotificationPortAdapter meneruskan event followup ke NotificationService', () async {
    final fakeNotifications = FakeNotificationService();
    final adapter = LocalNotificationPortAdapter(fakeNotifications);

    final ok = await adapter.notify('ev-1', {
      'server_report_id': 'srv-rpt-1',
      'server_followup_id': 'srv-fup-1',
      'title': 'Update baru',
      'body': 'Budi menindaklanjuti laporan Anda.',
    });

    expect(ok, isTrue);
    expect(fakeNotifications.shownNotifications, hasLength(1));
    final shown = fakeNotifications.shownNotifications.single;
    expect(shown.title, 'Update baru');
    final decoded = jsonDecode(shown.payload!) as Map<String, dynamic>;
    expect(decoded['type'], 'followup_update');
    expect(decoded['server_report_id'], 'srv-rpt-1');
    expect(decoded['server_followup_id'], 'srv-fup-1');
  });
}
