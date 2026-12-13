import 'dart:async';
import 'dart:io';

import 'package:aspal/core/contracts/contracts.dart';
import 'package:aspal/core/database/app_database.dart';
import 'package:aspal/features/timeline/timeline_module.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;

import '../../support/fake_ports.dart';
import '../../support/test_fixtures.dart';
import 'timeline_test_db.dart';

/// ApiClient palsu yang juga merekam query params dan mendukung respons async/lambat untuk uji overlap.
class _RecordingApiClient implements ApiClient {
  final List<({String method, String path, Map<String, String>? query})> calls =
      [];
  Future<ApiResponse> Function(
    String method,
    String path,
    Map<String, String>? query,
  )?
  handler;

  @override
  Future<ApiResponse> request(
    String method,
    String path, {
    Map<String, String>? query,
    Object? body,
    Map<String, String>? headers,
    bool auth = true,
  }) async {
    calls.add((method: method, path: path, query: query));
    if (handler != null) return handler!(method, path, query);
    return const ApiResponse(statusCode: 200, data: {'items': <Object>[]});
  }

  @override
  Future<ApiResponse> upload(
    String path, {
    required Map<String, String> fields,
    String? fileFieldName,
    String? filePath,
    bool auth = true,
  }) async => const ApiResponse(statusCode: 201, data: {'ok': true});
}

class _DeniedNotificationPort implements NotificationPort {
  final List<String> attemptedIds = [];

  @override
  Future<bool> notify(String eventId, Map<String, dynamic> payload) async {
    attemptedIds.add(eventId);
    return false;
  }
}

void main() {
  late Directory tempDir;
  late AppDatabase store;
  late FeedLocalDataSource feedLocal;
  late FollowupLocalDataSource followupLocal;
  late TimelineWatermarkStore watermarkStore;
  late FakeSessionPort session;
  late _RecordingApiClient api;
  late FakeClock clock;
  late TimelineRepositoryImpl timelineRepo;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('aspal_m4be_');
    store = createTimelineTestStore(path.join(tempDir.path, 'aspal.db'));
    feedLocal = FeedLocalDataSource(() => store.database);
    followupLocal = FollowupLocalDataSource(() => store.database);
    watermarkStore = TimelineWatermarkStore(() => store.database);
    session = FakeSessionPort(
      initialSession: TestFixtures.sessionUserA(generation: 1),
    );
    api = _RecordingApiClient();
    clock = FakeClock(TestFixtures.baseTime);
    timelineRepo = TimelineRepositoryImpl(
      local: feedLocal,
      api: api,
      session: session,
      watermarks: watermarkStore,
      now: clock.now,
    );
  });

  tearDown(() async {
    await store.close();
    await session.dispose();
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  group('TimelineRepositoryImpl (M4-B pagination, filter, cache, detail)', () {
    test('fetches paginated filtered timeline (limit capped at 10), caches locally, and falls back to cache offline', () async {
      api.handler = (method, reqPath, query) async {
        expect(method, 'GET');
        expect(reqPath, '/reports');
        expect(query?['limit'], '10');
        expect(query?['category'], 'Lubang');
        expect(query?['severity'], 'Parah');
        expect(query?['road_condition'], 'MASIH_RUSAK');
        return const ApiResponse(
          statusCode: 200,
          data: {
            'items': [
              {
                'server_report_id': 'srv-10',
                'user_id': TestFixtures.userBId,
                'display_name': 'Daffa',
                'category': 'Lubang',
                'severity': 'Parah',
                'description': 'Lubang besar',
                'region_name': 'Bukittinggi',
                'latitude': -0.3055,
                'longitude': 100.3692,
                'photo_url': '/api/v1/media/m-10',
                'road_condition': 'MASIH_RUSAK',
                'followup_count': 1,
                'created_at': '2026-12-11T10:00:00Z',
              },
            ],
            'next_cursor': 'cur-2',
          },
        );
      };

      const filter = TimelineFilter(
        category: 'Lubang',
        severity: 'Parah',
        roadCondition: RoadCondition.masihRusak,
      );
      // Minta limit=50 harus di-clamp jadi 10 sesuai KEPUTUSAN_TEKNIS_ASPAL.md.
      final onlinePage = await timelineRepo.fetchTimeline(
        filter: filter,
        limit: 50,
      );
      expect(onlinePage.fromCache, isFalse);
      expect(onlinePage.nextCursor, 'cur-2');
      expect(onlinePage.items.single.serverReportId, 'srv-10');
      expect(onlinePage.lastSyncedAt, clock.now());
      expect(await timelineRepo.getLastFeedSyncAt(), clock.now());

      // Offline pada halaman 1 -> fallback ke cache SQLite + timestamp pembaruan.
      api.handler = (_, _, _) async => throw TestFixtures.offlineError;
      final cachedPage = await timelineRepo.fetchTimeline(filter: filter);
      expect(cachedPage.fromCache, isTrue);
      expect(cachedPage.nextCursor, isNull);
      expect(cachedPage.items.single.serverReportId, 'srv-10');
      expect(cachedPage.lastSyncedAt, clock.now());

      // Offline saat memuat halaman berikutnya (cursor != null) harus melempar error.
      await expectLater(
        timelineRepo.fetchTimeline(filter: filter, cursor: 'cur-2'),
        throwsA(isA<ApiFailure>()),
      );

      // Error 401/sessionExpired tidak boleh disembunyikan oleh cache.
      api.handler = (_, _, _) async => throw TestFixtures.unauthorized401;
      await expectLater(
        timelineRepo.fetchTimeline(filter: filter),
        throwsA(isA<ApiFailure>()),
      );

      await session.signOut();
      await expectLater(
        timelineRepo.fetchTimeline(filter: filter),
        throwsStateError,
      );
    });

    test('fetchReportDetail loads report + chronological followups, merges local draft, and works offline', () async {
      // Draft lokal milik akun A untuk srv-10 harus tetap tampil kronologis.
      await followupLocal.insert(
        Followup(
          followupId: 'fu-local-draft',
          serverReportId: 'srv-10',
          userId: TestFixtures.userAId,
          content: const FollowupContent(
            roadCondition: RoadCondition.sudahDiperbaiki,
            note: 'Draft lokal A',
          ),
          syncStatus: SyncStatus.draft,
          createdAt: DateTime.utc(2026, 12, 11, 11, 0),
          updatedAt: DateTime.utc(2026, 12, 11, 11, 0),
        ),
      );

      api.handler = (method, reqPath, query) async {
        if (reqPath == '/reports/srv-10') {
          return const ApiResponse(
            statusCode: 200,
            data: {
              'server_report_id': 'srv-10',
              'user_id': TestFixtures.userBId,
              'display_name': 'Daffa',
              'category': 'Lubang',
              'severity': 'Parah',
              'region_name': 'Padang',
              'latitude': -0.94,
              'longitude': 100.35,
              'road_condition': 'SEDANG_DIPERBAIKI',
              'followup_count': 1,
              'created_at': '2026-12-11T08:00:00Z',
            },
          );
        }
        if (reqPath == '/reports/srv-10/followups') {
          return const ApiResponse(
            statusCode: 200,
            data: {
              'items': [
                {
                  'followup_id': 'fu-srv-1',
                  'server_report_id': 'srv-10',
                  'server_followup_id': 'sf-1',
                  'user_id': TestFixtures.userBId,
                  'display_name': 'Daffa',
                  'road_condition': 'SEDANG_DIPERBAIKI',
                  'note': 'Mulai diperbaiki',
                  'created_at': '2026-12-11T09:00:00Z',
                  'synced_at': '2026-12-11T09:01:00Z',
                },
              ],
            },
          );
        }
        throw StateError('Unexpected path $reqPath');
      };

      final detail = (await timelineRepo.fetchReportDetail('srv-10'))!;
      expect(detail.fromCache, isFalse);
      expect(detail.post.roadCondition, RoadCondition.sedangDiperbaiki);
      expect(detail.followups.map((f) => f.followupId), [
        'fu-srv-1',
        'fu-local-draft',
      ]);

      // Offline -> tetap menampilkan post + followup kronologis dari cache.
      api.handler = (_, _, _) async => throw TestFixtures.offlineError;
      final offlineDetail = (await timelineRepo.fetchReportDetail('srv-10'))!;
      expect(offlineDetail.fromCache, isTrue);
      expect(offlineDetail.followups.map((f) => f.followupId), [
        'fu-srv-1',
        'fu-local-draft',
      ]);
    });

    test('offline fetchReportDetail falls back to reportHistory when feed_posts lacks user TERKIRIM report', () async {
      final reportHistory = FakeHistoryPort(
        SyncKind.report,
        items: [
          HistoryItem(
            kind: SyncKind.report,
            clientUuid: 'rpt-local-99',
            syncStatus: SyncStatus.terkirim,
            timestamp: DateTime.utc(2026, 12, 11, 8, 30),
            serverId: 'srv-own-99',
            title: 'Lubang',
            subtitle: 'Lubang besar depan pasar',
          ),
        ],
      );
      final repoWithHistory = TimelineRepositoryImpl(
        local: feedLocal,
        api: api,
        session: session,
        watermarks: watermarkStore,
        reportHistory: reportHistory,
        now: clock.now,
      );

      await followupLocal.insert(
        Followup(
          followupId: 'fu-own-99',
          serverReportId: 'srv-own-99',
          userId: TestFixtures.userAId,
          content: const FollowupContent(
            roadCondition: RoadCondition.sedangDiperbaiki,
            note: 'Sedang ditambal',
          ),
          syncStatus: SyncStatus.draft,
          createdAt: DateTime.utc(2026, 12, 11, 9, 0),
          updatedAt: DateTime.utc(2026, 12, 11, 9, 0),
        ),
      );

      api.handler = (_, _, _) async => throw TestFixtures.offlineError;
      final detail = await repoWithHistory.fetchReportDetail('srv-own-99');
      expect(detail, isNotNull);
      expect(detail!.fromCache, isTrue);
      expect(detail.post.serverReportId, 'srv-own-99');
      expect(detail.post.category, 'Lubang');
      expect(detail.post.description, 'Lubang besar depan pasar');
      expect(detail.post.followupCount, 1);
      expect(detail.followups.map((f) => f.followupId), ['fu-own-99']);
    });

    test('offline fetchReportDetail reads owned TERKIRIM report with thumbnailPath from SQLite reports and isolates accounts', () async {
      final db = await store.database;
      await db.insert('reports', {
        'report_id': 'rpt-db-1',
        'user_id': TestFixtures.userAId,
        'category': 'Amblas',
        'severity': 'Parah',
        'description': 'Jalan amblas 30 cm',
        'latitude': -0.9471,
        'longitude': 100.3543,
        'thumbnail_path': '/local/cache/rpt-db-1.thumb.photo',
        'photo_remote_url': '/api/v1/media/m-db-1',
        'sync_status': 'TERKIRIM',
        'road_condition': 'SEDANG_DIPERBAIKI',
        'server_report_id': 'srv-db-1',
        'created_at': '2026-12-11T08:00:00.000Z',
        'updated_at': '2026-12-11T08:05:00.000Z',
        'synced_at': '2026-12-11T08:05:00.000Z',
      });

      api.handler = (_, _, _) async => throw TestFixtures.offlineError;
      final detailA = await timelineRepo.fetchReportDetail('srv-db-1');
      expect(detailA, isNotNull);
      expect(detailA!.fromCache, isTrue);
      expect(detailA.post.category, 'Amblas');
      expect(detailA.post.severity, 'Parah');
      expect(detailA.post.latitude, -0.9471);
      expect(detailA.post.longitude, 100.3543);
      expect(detailA.post.thumbnailPath, '/local/cache/rpt-db-1.thumb.photo');
      expect(detailA.post.roadCondition, RoadCondition.sedangDiperbaiki);

      // Akun B tidak boleh melihat fallback laporan lokal milik Akun A.
      session.emitSession(TestFixtures.sessionUserB(generation: 1));
      expect(await timelineRepo.fetchReportDetail('srv-db-1'), isNull);
    });

    test('fetchReportDetail evicts server-deleted followups from cache while preserving local unsent drafts', () async {
      await followupLocal.insert(
        Followup(
          followupId: 'fu-draft-keep',
          serverReportId: 'srv-del-1',
          userId: TestFixtures.userAId,
          content: const FollowupContent(
            roadCondition: RoadCondition.masihRusak,
            note: 'Draft lokal jangan hilang',
          ),
          syncStatus: SyncStatus.draft,
          createdAt: DateTime.utc(2026, 12, 11, 12, 0),
          updatedAt: DateTime.utc(2026, 12, 11, 12, 0),
        ),
      );
      await followupLocal.insert(
        Followup(
          followupId: 'fu-queued-keep',
          serverReportId: 'srv-del-1',
          userId: TestFixtures.userAId,
          content: const FollowupContent(
            roadCondition: RoadCondition.sedangDiperbaiki,
            note: 'Antrean lokal jangan hilang',
          ),
          syncStatus: SyncStatus.menungguSinyal,
          createdAt: DateTime.utc(2026, 12, 11, 12, 5),
          updatedAt: DateTime.utc(2026, 12, 11, 12, 5),
        ),
      );

      Map<String, Object?> reportJson(List<Map<String, Object?>> followups) => {
        'server_report_id': 'srv-del-1',
        'user_id': TestFixtures.userBId,
        'display_name': 'Daffa',
        'category': 'Lubang',
        'severity': 'Parah',
        'region_name': 'Padang',
        'latitude': -0.94,
        'longitude': 100.35,
        'road_condition': 'SEDANG_DIPERBAIKI',
        'followup_count': followups.length,
        'created_at': '2026-12-11T08:00:00Z',
        'followups': followups,
      };

      final fuKeep = {
        'followup_id': 'fu-srv-keep',
        'server_report_id': 'srv-del-1',
        'server_followup_id': 'sf-keep',
        'user_id': TestFixtures.userBId,
        'display_name': 'Daffa',
        'road_condition': 'MASIH_RUSAK',
        'note': 'Tetap ada',
        'created_at': '2026-12-11T09:00:00Z',
        'synced_at': '2026-12-11T09:01:00Z',
      };
      final fuDeletedOnServer = {
        'followup_id': 'fu-srv-gone',
        'server_report_id': 'srv-del-1',
        'server_followup_id': 'sf-gone',
        'user_id': TestFixtures.userBId,
        'display_name': 'Daffa',
        'road_condition': 'SEDANG_DIPERBAIKI',
        'note': 'Akan dihapus di server',
        'created_at': '2026-12-11T09:30:00Z',
        'synced_at': '2026-12-11T09:31:00Z',
      };

      // Refresh 1: kedua followup server masuk cache.
      api.handler = (_, _, _) async => ApiResponse(
        statusCode: 200,
        data: reportJson([fuKeep, fuDeletedOnServer]),
      );
      final first = (await timelineRepo.fetchReportDetail('srv-del-1'))!;
      expect(first.followups.map((f) => f.followupId), [
        'fu-srv-keep',
        'fu-srv-gone',
        'fu-draft-keep',
        'fu-queued-keep',
      ]);

      // Refresh 2: sf-gone dihapus di server -> harus ikut terhapus dari cache.
      api.handler = (_, _, _) async =>
          ApiResponse(statusCode: 200, data: reportJson([fuKeep]));
      final second = (await timelineRepo.fetchReportDetail('srv-del-1'))!;
      expect(second.followups.map((f) => f.followupId), [
        'fu-srv-keep',
        'fu-draft-keep',
        'fu-queued-keep',
      ]);

      // Refresh 3: server mengembalikan list kosong -> semua cache server bersih, draft/antrean lokal tetap utuh.
      api.handler = (_, _, _) async =>
          ApiResponse(statusCode: 200, data: reportJson([]));
      final third = (await timelineRepo.fetchReportDetail('srv-del-1'))!;
      expect(third.followups.map((f) => f.followupId), [
        'fu-draft-keep',
        'fu-queued-keep',
      ]);

      // Offline sesudahnya juga tidak memunculkan ghost followup lagi.
      api.handler = (_, _, _) async => throw TestFixtures.offlineError;
      final offlineAfter = (await timelineRepo.fetchReportDetail('srv-del-1'))!;
      expect(offlineAfter.followups.map((f) => f.followupId), [
        'fu-draft-keep',
        'fu-queued-keep',
      ]);
    });
  });

  group(
    'FollowupUpdateChecker (M4-E watermark, dedup, overlap, permission)',
    () {
      test('first check stores watermark without old notifications; subsequent check notifies once for other user, skips self, refreshes cache', () async {
        final notifier = FakeNotificationPort();
        final checker = FollowupUpdateChecker(
          api: api,
          feed: feedLocal,
          notifier: notifier,
          watermarks: watermarkStore,
          now: clock.now,
        );

        // Seed cache laporan milik Akun A yang kondisinya masih MASIH_RUSAK.
        await feedLocal.upsertPosts(TestFixtures.userAId, [
          FeedPost(
            serverReportId: 'srv-own-1',
            userId: TestFixtures.userAId,
            displayName: 'Hasyfi',
            category: 'Lubang',
            severity: 'Parah',
            latitude: -0.94,
            longitude: 100.35,
            roadCondition: RoadCondition.masihRusak,
            createdAt: clock.now(),
            cachedAt: clock.now(),
          ),
        ]);

        // Pemeriksaan pertama: event lama tidak memicu notifikasi, tapi watermark tersimpan.
        api.handler = (method, reqPath, query) async {
          expect(method, 'GET');
          expect(reqPath, '/me/followup-updates');
          expect(query?['cursor'], isNull);
          return const ApiResponse(
            statusCode: 200,
            data: {
              'items': [
                {
                  'event_id': 'evt-old-1',
                  'report_owner_user_id': TestFixtures.userAId,
                  'actor_user_id': TestFixtures.userBId,
                  'server_report_id': 'srv-own-1',
                  'server_followup_id': 'sf-old-1',
                  'road_condition': 'MASIH_RUSAK',
                  'created_at': '2026-12-11T08:00:00Z',
                },
              ],
              'next_cursor': 'evt-old-1',
            },
          );
        };

        expect(await checker.checkUpdates(TestFixtures.userAId), 0);
        expect(notifier.sent, isEmpty);

        // Pemeriksaan kedua: 1 event akun sendiri (abaikan), 1 event Akun B + duplikatnya (notif 1x + refresh cache).
        api.handler = (method, reqPath, query) async {
          expect(query?['cursor'], 'evt-old-1');
          return const ApiResponse(
            statusCode: 200,
            data: {
              'items': [
                {
                  'event_id': 'evt-self-2',
                  'report_owner_user_id': TestFixtures.userAId,
                  'actor_user_id': TestFixtures.userAId,
                  'server_report_id': 'srv-own-1',
                  'server_followup_id': 'sf-self-2',
                  'road_condition': 'SEDANG_DIPERBAIKI',
                  'created_at': '2026-12-11T10:10:00Z',
                },
                {
                  'event_id': 'evt-other-3',
                  'report_owner_user_id': TestFixtures.userAId,
                  'actor_user_id': TestFixtures.userBId,
                  'display_name': 'Daffa',
                  'followup_id': 'fu-client-b-3',
                  'server_report_id': 'srv-own-1',
                  'server_followup_id': 'sf-other-3',
                  'road_condition': 'SUDAH_DIPERBAIKI',
                  'note': 'Sudah diaspal mulus',
                  'created_at': '2026-12-11T10:20:00Z',
                },
                {
                  'event_id': 'evt-other-3',
                  'report_owner_user_id': TestFixtures.userAId,
                  'actor_user_id': TestFixtures.userBId,
                  'server_report_id': 'srv-own-1',
                  'server_followup_id': 'sf-other-3',
                  'road_condition': 'SUDAH_DIPERBAIKI',
                  'created_at': '2026-12-11T10:20:00Z',
                },
              ],
              'next_cursor': 'evt-other-3',
            },
          );
        };

        expect(await checker.checkUpdates(TestFixtures.userAId), 1);
        expect(notifier.sent.single.$1, 'evt-other-3');
        expect(notifier.sent.single.$2['server_report_id'], 'srv-own-1');

        final updatedPost = (await feedLocal.getPostByServerId(
          TestFixtures.userAId,
          'srv-own-1',
        ))!;
        expect(updatedPost.roadCondition, RoadCondition.sudahDiperbaiki);

        final cachedFollowups = await feedLocal.listPublicFollowups(
          TestFixtures.userAId,
          'srv-own-1',
        );
        expect(cachedFollowups.single.followupId, 'fu-client-b-3');

        // Logout membersihkan watermark akun A tanpa menyentuh akun B, last_sync_at (Hasyfi), atau device_id.
        final db = await store.database;
        await db.update(
          'account_state',
          {'last_sync_at': '2026-12-11T09:00:00.000Z'},
          where: 'user_id = ?',
          whereArgs: [TestFixtures.userAId],
        );
        await watermarkStore.saveFollowupCursor(
          TestFixtures.userBId,
          cursor: 'evt-b-1',
          checkedAt: clock.now(),
        );
        final module = TimelineModule(
          database: store,
          api: api,
          session: session,
          quota: FakeStorageQuotaPort(),
          sync: FakeSyncPort(),
          notifier: notifier,
          reportHistory: FakeHistoryPort(SyncKind.report),
          now: clock.now,
        );
        expect(module.combinedHistory, isNotNull);
        await module.accountDataAdapter.clearAccount(TestFixtures.userAId);
        expect(
          await watermarkStore.isFollowupInitialized(TestFixtures.userAId),
          isFalse,
        );
        expect(
          await watermarkStore.getFollowupCursor(TestFixtures.userBId),
          'evt-b-1',
        );
        final accountRowA = (await db.query(
          'account_state',
          where: 'user_id = ?',
          whereArgs: [TestFixtures.userAId],
        )).single;
        expect(accountRowA['last_sync_at'], '2026-12-11T09:00:00.000Z');
        expect((await db.query('app_state')).single['device_id'], isNotNull);
      });

      test('handles overlapping calls single-flight, keeps cursor on error, and survives denied notification permission', () async {
        final deniedNotifier = _DeniedNotificationPort();
        final checker = FollowupUpdateChecker(
          api: api,
          feed: feedLocal,
          notifier: deniedNotifier,
          watermarks: watermarkStore,
          now: clock.now,
        );

        await watermarkStore.saveFollowupCursor(
          TestFixtures.userAId,
          cursor: 'evt-1',
          checkedAt: clock.now(),
        );

        // Error API tidak memajukan cursor.
        api.handler = (_, _, _) async =>
            throw TestFixtures.serverUnavailable503;
        await expectLater(
          checker.checkUpdates(TestFixtures.userAId),
          throwsA(isA<ApiFailure>()),
        );
        expect(
          await watermarkStore.getFollowupCursor(TestFixtures.userAId),
          'evt-1',
        );

        // Dua pemanggilan bersamaan (overlap) hanya memicu 1 request & aman meski izin notifikasi ditolak.
        api.calls.clear();
        final gate = Completer<ApiResponse>();
        api.handler = (_, _, _) => gate.future;

        final f1 = checker.checkUpdates(TestFixtures.userAId);
        final f2 = checker.checkUpdates(TestFixtures.userAId);
        gate.complete(
          const ApiResponse(
            statusCode: 200,
            data: {
              'items': [
                {
                  'event_id': 'evt-2',
                  'report_owner_user_id': TestFixtures.userAId,
                  'actor_user_id': TestFixtures.userBId,
                  'server_report_id': 'srv-own-1',
                  'server_followup_id': 'sf-2',
                  'road_condition': 'SEDANG_DIPERBAIKI',
                  'created_at': '2026-12-11T10:30:00Z',
                },
              ],
              'next_cursor': 'evt-2',
            },
          ),
        );

        final results = await Future.wait([f1, f2]);
        expect(api.calls.length, 1);
        expect(results, [0, 0]);
        expect(deniedNotifier.attemptedIds, ['evt-2']);
        expect(
          await watermarkStore.getFollowupCursor(TestFixtures.userAId),
          'evt-2',
        );
      });
    },
  );
}
